#!/bin/bash
# 集群级灰度权重设置：apply_gray.sh <v2_weight_percent 0..100>
# 写入每台节点的 state/gray_v2_weight，并重渲染 upstream、nginx -s reload 热加载
source /opt/ha-web/scripts/ha_settings.sh
W="$1"
case "$W" in ''|*[!0-9]*) echo "usage: apply_gray.sh <0-100>"; exit 1;; esac
[ "$W" -gt 100 ] && { echo "weight must be 0..100"; exit 1; }
SELF_IP=$(cat "$STATE_DIR/node_ip" 2>/dev/null)
for ip in $ALL_NODES; do
  if [ "$ip" = "$SELF_IP" ]; then
    echo "$W" > "$STATE_DIR/gray_v2_weight"
    OUT=$(/opt/ha-web/scripts/render_nginx.sh 2>&1) || { echo "render failed on $ip: $OUT" >&2; exit 1; }
  else
    OUT=$(rssh "$ip" "echo $W > $STATE_DIR/gray_v2_weight && /opt/ha-web/scripts/render_nginx.sh" 2>&1) || { echo "render failed on $ip: $OUT" >&2; exit 1; }
  fi
done
echo "gray weight v2=${W}% applied on all nodes"
