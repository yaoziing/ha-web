#!/bin/bash
# 主库 kill -9 故障演练：
#   1) 持续压测（限速 15rps 读写混合，便于统计失败请求与恢复时间）
#   2) kill -9 当前主库 mysqld 容器（docker kill -s KILL 等价 kill -9）
#   3) 观察 keepalived vrrp_script 降权 -> VIP 漂移 -> on_master.sh 自动提升新主 -> 从库改指向 -> 写入恢复
#   4) 拉起旧主，验证 watchdog 自动将其 rejoin 为新主从库（只读 + GTID 自动定位 + 半同步）
# 用法: failover_drill.sh   （建议在 129 上执行；严禁生产环境使用）
source /opt/ha-web/scripts/ha_settings.sh
# shellcheck disable=SC1091
source "$STATE_DIR/topology.env"
OLD_MASTER="$MASTER_IP"
SELF_IP=$(cat "$STATE_DIR/node_ip")
log() { ha_log DRILL "$1" drill; }
OUT="$LOG_DIR/failover_drill_result.txt"

# 依据 keepalived 优先级（129:150 > 133:120 > 134:100）选出新主候选
CAND=""
for ip in $ALL_NODES; do
  [ "$ip" = "$OLD_MASTER" ] && continue
  if [ -z "$CAND" ]; then CAND="$ip"; continue; fi
  case "$ip" in 133) [ "$CAND" = "134" ] && CAND="$ip";; 129) CAND="$ip";; esac
done
log "drill start: old_master=$OLD_MASTER expected_new_master=$CAND vip=$VIP"

# 1. 后台压测
docker run --rm --network host -v /opt/ha-web/scripts:/scripts:ro python:3.12-alpine \
  python3 /scripts/loadgen.py --url "http://$VIP:8080" --mode mixed --threads 6 --rate 15 --duration 75 \
  > "$LOG_DIR/loadgen_failover.log" 2>&1 &
LG_PID=$!
sleep 4

# 2. 在新主候选节点上启动 VIP 到达监视器（50ms 轮询，记录 VIP 出现时刻）
rssh "$CAND" "rm -f /tmp/vip_seen.ts; nohup setsid bash -c 'while ! ip -o addr show $VIP_IF | grep -q \" $VIP/\"; do sleep 0.05; done; date +%s.%N > /tmp/vip_seen.ts' </dev/null >/dev/null 2>&1 &"
sleep 0.5

# 3. kill -9 主库 mysqld（临时关闭自动重启，便于观察；恢复阶段再拉回）
T_KILL=$(date +%s.%N)
rssh "$OLD_MASTER" "docker update --restart=no $MYSQL_CONT >/dev/null; docker kill -s KILL $MYSQL_CONT >/dev/null"
log "killed mysqld on $OLD_MASTER (KILL) at T_KILL=$T_KILL"

# 4. 等 VIP 漂移到候选节点
T_VIP=""
for _ in $(seq 1 300); do
  TS=$(rssh "$CAND" "cat /tmp/vip_seen.ts 2>/dev/null" 2>/dev/null)
  if [ -n "$TS" ]; then T_VIP="$TS"; break; fi
  sleep 0.2
done
log "VIP arrived on $CAND at T_VIP=${T_VIP:-TIMEOUT}"

# 5. 探测业务恢复：持续写 VIP:8080/api/write 直到成功（同时验证读写）
T_REC=""
for _ in $(seq 1 600); do
  RESP=$(curl -s -m 1 "http://$VIP:8080/api/write?name=recover_probe_$(date +%s%N)" 2>/dev/null)
  if echo "$RESP" | grep -q '"op": "write"'; then T_REC=$(date +%s.%N); echo "$RESP" > /tmp/recover_probe_resp.json; break; fi
  sleep 0.1
done
log "write via VIP succeeded at T_REC=${T_REC:-TIMEOUT} resp=$(cat /tmp/recover_probe_resp.json 2>/dev/null)"

# 6. 等待 failover.log 的 RESULT 行（提升+拓扑刷新完成）
RESULT_LINE=""
for _ in $(seq 1 100); do
  RESULT_LINE=$(rssh "$CAND" "grep RESULT /var/log/ha/failover.log 2>/dev/null | tail -1")
  [ -n "$RESULT_LINE" ] && break
  sleep 0.3
done

# 7. 拉起旧主 mysqld，验证 watchdog 自动 rejoin 为新主从库
rssh "$OLD_MASTER" "docker start $MYSQL_CONT >/dev/null; docker update --restart=unless-stopped $MYSQL_CONT >/dev/null"
T_START=$(date +%s.%N)
REJOIN="no"
for _ in $(seq 1 300); do
  if rssh "$OLD_MASTER" "docker exec -e MYSQL_PWD='$MYSQL_ROOT_PASS' $MYSQL_CONT mysql -uroot -N -B -e \"SELECT @@super_read_only\" 2>/dev/null | grep -q '^1$'"; then
    ST=$(rssh "$OLD_MASTER" "docker exec -e MYSQL_PWD='$MYSQL_ROOT_PASS' $MYSQL_CONT mysql -uroot -e 'SHOW REPLICA STATUS\G' 2>/dev/null | grep -E 'Source_Host:|Replica_IO_Running:|Replica_SQL_Running:' | tr '\n' ' '")
    if echo "$ST" | grep -q "Source_Host: $CAND" && echo "$ST" | grep -q "Replica_IO_Running: Yes" && echo "$ST" | grep -q "Replica_SQL_Running: Yes"; then
      REJOIN="yes"; T_REJ=$(date +%s.%N); break
    fi
  fi
  sleep 0.5
done

# 7b. 观察旧主恢复后的自动回切（failback）：优先级恢复 150 > 新主 120，若立即抢占 MVIP 则由 on_master.sh 校验 relay 追平后提升为 MASTER
FAILBACK="no"; T_FB=""
for _ in $(seq 1 60); do
  if rssh "$OLD_MASTER" "ip -o addr show $VIP_IF | grep -q ' $VIP/'" 2>/dev/null && \
     rssh "$OLD_MASTER" "grep -q '^MASTER_IP=$OLD_MASTER' $STATE_DIR/topology.env" 2>/dev/null; then
    FAILBACK="yes"; T_FB=$(date +%s.%N); break
  fi
  sleep 0.5
done

# 8. 汇总
wait $LG_PID 2>/dev/null
{
  echo "================ failover drill result ================"
  echo "time            : $(date '+%F %T')"
  echo "old_master      : $OLD_MASTER"
  echo "new_master      : $CAND"
  echo "vip_drift_s     : $(awk -v a="$T_KILL" -v b="${T_VIP:-0}" 'BEGIN{printf "%.2f", b-a}')"
  echo "service_rto_s   : $(awk -v a="$T_KILL" -v b="${T_REC:-0}" 'BEGIN{printf "%.2f", b-a}')"
  echo "old_master_rejoin: $REJOIN  (took $(awk -v a="$T_START" -v b="${T_REJ:-0}" 'BEGIN{printf "%.2f", (b>0)?b-a:0}')s after docker start)"
  echo "auto_failback   : $FAILBACK  (VIP/topology back to $OLD_MASTER $(awk -v a="$T_START" -v b="${T_FB:-0}" 'BEGIN{printf "%.2f", (b>0)?b-a:0}')s after old master restart)"
  echo "failover.log    : $RESULT_LINE"
  echo "recover_resp    : $(cat /tmp/recover_probe_resp.json 2>/dev/null)"
  echo "loadgen         : $(tail -1 "$LOG_DIR/loadgen_failover.log")"
  echo "-------------------------------------------------------"
} | tee "$OUT" | tee -a "$LOG_DIR/failover.log"
