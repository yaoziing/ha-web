#!/bin/bash
# 在每个节点本机执行：写入新拓扑 -> 重渲染 nginx 并 reload -> 从库重指向新主
# 用法: apply_topology.sh <new_master_ip>
source /opt/ha-web/scripts/ha_settings.sh
NEW_MASTER="$1"
[ -z "$NEW_MASTER" ] && { echo "usage: apply_topology.sh <new_master_ip>"; exit 1; }
SELF_IP=$(cat "$STATE_DIR/node_ip" 2>/dev/null)

cat > "$STATE_DIR/topology.env" <<EOF
MASTER_IP=$NEW_MASTER
UPDATED_AT="$(date '+%F %T')"
UPDATED_BY=$SELF_IP
EOF

/opt/ha-web/scripts/render_nginx.sh >> "$LOG_DIR/topology.log" 2>&1

if [ "$SELF_IP" = "$NEW_MASTER" ]; then
  if mysql_up; then
    mysql_q "SET PERSIST super_read_only=OFF;" >/dev/null
    mysql_q "SET PERSIST read_only=OFF;" >/dev/null
  fi
  echo "[$SELF_IP] topology applied: I am MASTER"
else
  if mysql_up; then
    /opt/ha-web/scripts/reconfigure_replica.sh "$NEW_MASTER" >> "$LOG_DIR/topology.log" 2>&1
    echo "[$SELF_IP] topology applied: replica -> $NEW_MASTER"
  else
    echo "[$SELF_IP] topology applied: mysqld down, watchdog will rejoin as replica -> $NEW_MASTER"
  fi
fi
echo "[$SELF_IP] $(date '+%F %T') apply_topology master=$NEW_MASTER" >> "$LOG_DIR/topology.log"
