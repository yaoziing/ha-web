#!/bin/bash
# 故障切换核心脚本：由 keepalived notify_master 触发（也可手动执行）
# 流程：确认持有 VIP -> 等待本机 mysqld 可用 -> 校验 relay log 已追平（SQL 线程已读完 relay log）
#       -> 防脑裂围栏：先让其余节点只读并改指向本机（本机此时仍只读，全局无同时可写窗口）
#       -> 提升新主（停止复制/清空复制元数据/关闭只读/确认半同步）
#       -> 刷新本机拓扑与 nginx stream -> 校验从库 -> 钉钉通知 -> 记录 RTO
source /opt/ha-web/scripts/ha_settings.sh
SELF_IP=$(cat "$STATE_DIR/node_ip" 2>/dev/null)
LOG="$LOG_DIR/failover.log"
log() { ha_log FAILOVER "$1" failover; }

exec 9>/var/lock/ha_failover.lock
flock -n 9 || { echo "another failover in progress, skip"; exit 0; }

# 1. 确认 VIP 真在本机
if ! ip -o addr show "$VIP_IF" | grep -q " ${VIP}/"; then
  log "VIP ${VIP} not on ${SELF_IP}, not master - abort"
  exit 1
fi

# shellcheck disable=SC1091
source "$STATE_DIR/topology.env"
if [ "$MASTER_IP" = "$SELF_IP" ]; then
  log "notify MASTER on $SELF_IP, already current master (topology unchanged), ensure config"
  /opt/ha-web/scripts/render_nginx.sh >> "$LOG" 2>&1
  exit 0
fi

OLD_MASTER="$MASTER_IP"
NOW=$(date +%s.%N)
VIP_TS=$(cat /var/log/ha/vip_acquired.ts 2>/dev/null || echo "$NOW")
VIP_DRIFT=$(awk -v a="$VIP_TS" -v b="$NOW" 'BEGIN{printf "%.2f", b-a}')
log "MASTER transition: old_master=$OLD_MASTER -> new_master=$SELF_IP, notify_delay=${VIP_DRIFT}s"

# 2. 等待本机 mysqld 可用（最多 15s）
for _ in $(seq 1 30); do mysql_up && break; sleep 0.5; done
if ! mysql_up; then
  log "ERROR local mysqld not available on $SELF_IP, cannot promote"
  notify_dingtalk "MySQL 切换失败" "节点 $SELF_IP 持有 VIP 但 mysqld 不可用，需人工介入"
  exit 1
fi

# 3. 校验 relay log 追平：SQL 线程运行中且已读完 relay log（Seconds_Behind_Source=0）
#    若暂时没有复制通道（例如旧主刚恢复、watchdog 尚在 rejoin），等待其变成从库后再校验，绝不提升游离节点
CAUGHT=0
for _ in $(seq 1 40); do
  ST=$(mysql_v "SHOW REPLICA STATUS\G")
  SQLRUN=$(echo "$ST" | awk -F': ' '/Replica_SQL_Running:/{print $2}' | head -1)
  STATE=$(echo "$ST" | awk -F': ' '/Replica_SQL_Running_State:/{print $2}' | head -1)
  SRC=$(echo "$ST" | awk -F': ' '/Source_Host:/{print $2}' | head -1)
  if [ -z "$SQLRUN" ]; then
    sleep 0.5
    continue
  fi
  if [ "$SQLRUN" = "Yes" ] && echo "$STATE" | grep -qi "read all relay log"; then
    CAUGHT=1
    log "relay log caught up on $SELF_IP (source=$SRC, state='$STATE')"
    break
  fi
  sleep 0.5
done
if [ "$CAUGHT" != "1" ]; then
  log "ERROR relay log not caught up / not a replica on $SELF_IP (sqlrun=${SQLRUN:-none} state='${STATE:-none}'), refuse to promote to avoid data loss"
  notify_dingtalk "MySQL 切换中止" "节点 $SELF_IP 非从库或 relay log 未追平（state=${STATE:-none}），拒绝提升"
  exit 2
fi

# 4. 防脑裂围栏：先让其余节点关闭只读并改指向本机（此时本机仍为只读，不会出现双写窗口）
for ip in $ALL_NODES; do
  [ "$ip" = "$SELF_IP" ] && continue
  OUT=$(rssh "$ip" "/opt/ha-web/scripts/apply_topology.sh $SELF_IP" 2>&1) && RC=0 || RC=$?
  log "apply_topology($ip) rc=$RC: $OUT"
done

# 5. 提升新主：停止复制、清空复制元数据、关闭只读、确保半同步
mysql_q "STOP REPLICA;" || true
mysql_q "RESET REPLICA ALL;" || { log "ERROR RESET REPLICA ALL failed"; exit 3; }
mysql_q "SET PERSIST super_read_only=OFF;" || { log "ERROR disable super_read_only failed"; exit 3; }
mysql_q "SET PERSIST read_only=OFF;" || { log "ERROR disable read_only failed"; exit 3; }
/opt/ha-web/scripts/enable_semisync.sh >> "$LOG" 2>&1 || true
RO=$(mysql_q "SELECT @@read_only, @@super_read_only" | tr '\t' '/')
log "PROMOTED $SELF_IP to master (read_only/super_read_only=$RO, gtid_executed=$(mysql_q 'SELECT @@gtid_executed' | cut -c1-80))"

# 5b. 刷新本机拓扑与 nginx（stream 3307 -> 新主，3308 -> 其余从库）+ 兜底自检
OUT=$(/opt/ha-web/scripts/apply_topology.sh "$SELF_IP" 2>&1)
log "apply_topology(self): $OUT"
mysql_q "STOP REPLICA; RESET REPLICA ALL;" >/dev/null 2>&1 || true
mysql_q "SET PERSIST super_read_only=OFF;" >/dev/null 2>&1 || true
mysql_q "SET PERSIST read_only=OFF;" >/dev/null 2>&1 || true

# 6. 校验其余从库复制状态
sleep 3
for ip in $ALL_NODES; do
  [ "$ip" = "$SELF_IP" ] && continue
  S=$(rssh "$ip" "docker exec -e MYSQL_PWD='$MYSQL_ROOT_PASS' $MYSQL_CONT mysql -uroot -e 'SHOW REPLICA STATUS\G' 2>/dev/null | grep -E 'Source_Host:|Replica_IO_Running:|Replica_SQL_Running:' | tr '\n' ' '" 2>/dev/null)
  log "replica $ip: $S"
done

# 7. 记录耗时 & 通知
END=$(date +%s.%N)
RTO=$(awk -v a="$VIP_TS" -v b="$END" 'BEGIN{printf "%.2f", b-a}')
log "RESULT old_master=$OLD_MASTER new_master=$SELF_IP vip_to_done=${RTO}s"
notify_dingtalk "MySQL 主从切换完成" "旧主 $OLD_MASTER → 新主 $SELF_IP 已提升；VIP 到达后 ${RTO}s 完成切换并刷新拓扑"
