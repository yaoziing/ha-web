#!/bin/bash
# 灰度发布编排（在当前 VIP/主库节点执行）
# 放量 v2 权重：5% -> 20% -> 50% -> 100%，每阶段结束用 nginx access log 统计总 5xx 率与 P95，
# 超过阈值立即 rollback.sh 回切 v1 100% 并退出码 2。
# 用法: gray_release.sh [--steps "5 20 50 100"] [--window 8] [--err 2.0] [--p95 500] [--rate 120] [--threads 12]
source /opt/ha-web/scripts/ha_settings.sh
STEPS="5 20 50 100"; WINDOW=8; ERR_TH=2.0; P95_TH=500; RATE=120; THREADS=12
while [ $# -gt 0 ]; do
  case "$1" in
    --steps) STEPS="$2"; shift 2;;
    --window) WINDOW="$2"; shift 2;;
    --err) ERR_TH="$2"; shift 2;;
    --p95) P95_TH="$2"; shift 2;;
    --rate) RATE="$2"; shift 2;;
    --threads) THREADS="$2"; shift 2;;
    *) echo "unknown arg $1"; exit 1;;
  esac
done
SELF_IP=$(cat "$STATE_DIR/node_ip" 2>/dev/null)
# shellcheck disable=SC1091
source "$STATE_DIR/topology.env"
if [ "$MASTER_IP" != "$SELF_IP" ]; then
  echo "请在当前 VIP/主库节点 $MASTER_IP 上执行本脚本"; exit 1
fi
LOG="$HA_DIR/logs/nginx/access.log"
log() { ha_log GRAY "$1" gray; }

NSTEPS=$(echo $STEPS | wc -w)
TOTAL_DUR=$(( WINDOW * NSTEPS + 6 ))
log "==== gray release start steps=[$STEPS] window=${WINDOW}s err_th=${ERR_TH}% p95_th=${P95_TH}ms load=${RATE}rps/${THREADS}threads ===="

# 后台限速压测，覆盖整个发布窗口
docker run --rm --network host -v /opt/ha-web/scripts:/scripts:ro python:3.12-alpine \
  python3 /scripts/loadgen.py --url "http://$VIP:8080" --mode mixed --threads "$THREADS" \
  --rate "$RATE" --duration "$TOTAL_DUR" > "$LOG_DIR/loadgen_gray.log" 2>&1 &
LG_PID=$!
sleep 2

RC=0
for p in $STEPS; do
  if ! /opt/ha-web/scripts/apply_gray.sh "$p" >/dev/null; then log "apply gray ${p}% failed"; RC=1; break; fi
  sleep 0.5
  T0=$(date +%s.%N)
  sleep "$WINDOW"
  STATS=$(docker run --rm -v "$HA_DIR/logs/nginx:/logs:ro" -v /opt/ha-web/scripts:/scripts:ro python:3.12-alpine \
          python3 /scripts/log_analyze.py /logs/access.log "$T0")
  eval "$STATS"
  log "stage v2=${p}% total=$total 5xx=$err5xx (rate=${err_rate}%, 4xx=$err4xx) p95=${p95_ms}ms p99=${p99_ms}ms | v1: n=$v1_total 5xx=$v1_5xx | v2: n=$v2_total 5xx=$v2_5xx"
  BAD=$(awk -v e="$err_rate" -v p95="$p95_ms" -v eth="$ERR_TH" -v pth="$P95_TH" 'BEGIN{print (e>eth || p95>pth) ? 1 : 0}')
  if [ "$BAD" = "1" ]; then
    log "ALERT stage v2=${p}% breach: 5xx_rate=${err_rate}% (th ${ERR_TH}%) p95=${p95_ms}ms (th ${P95_TH}ms) -> auto rollback"
    RB0=$(date +%s.%N)
    /opt/ha-web/scripts/rollback.sh "stage=v2 ${p}% err_rate=${err_rate}% p95=${p95_ms}ms" >/dev/null
    RB1=$(date +%s.%N)
    log "rollback_total=$(awk -v a="$RB0" -v b="$RB1" 'BEGIN{printf "%.2f", b-a}')s (auto rollback to v1 100%)"
    RC=2; break
  fi
  log "stage v2=${p}% PASS"
done
wait $LG_PID 2>/dev/null
log "loadgen summary: $(tail -1 "$LOG_DIR/loadgen_gray.log")"
exit $RC
