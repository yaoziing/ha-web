#!/bin/bash
# 看门狗（systemd 常驻）：
#   - 若本节点不是当前主库：确保 mysqld 作为从库连向 MASTER_IP（只读、复制线程运行）——用于故障节点恢复后自动 rejoin
#   - 若本节点是当前主库：确保 read_only=0（防止状态残留）
#   - 拓扑文件刚变更 6s 内不动作，避免与切换流程竞争
source /opt/ha-web/scripts/ha_settings.sh
while true; do
  SELF_IP=$(cat "$STATE_DIR/node_ip" 2>/dev/null)
  if [ -n "$SELF_IP" ] && mysql_up && [ -f "$STATE_DIR/topology.env" ]; then
    # shellcheck disable=SC1091
    source "$STATE_DIR/topology.env"
    if [ "$MASTER_IP" != "$SELF_IP" ]; then
      # 本机持有 VIP 说明 keepalived 已选主、on_master.sh 正在/已经完成提升，拓扑文件可能尚未刷新，
      # 此时绝不能把本机按旧拓扑改回从库（避免与提升流程竞态产生双向复制）
      if ip -o addr show "$VIP_IF" 2>/dev/null | grep -q " ${VIP}/"; then sleep 1; continue; fi
      CUR=$(mysql_q "SELECT HOST FROM performance_schema.replication_connection_configuration LIMIT 1")
      ST=$(mysql_v "SHOW REPLICA STATUS\G")
      IO=$(echo "$ST" | awk -F': ' '/Replica_IO_Running:/{print $2}' | head -1)
      SQL=$(echo "$ST" | awk -F': ' '/Replica_SQL_Running:/{print $2}' | head -1)
      RO=$(mysql_q "SELECT @@super_read_only")
      if [ "$CUR" != "$MASTER_IP" ] || [ "$IO" != "Yes" ] || [ "$SQL" != "Yes" ] || [ "$RO" != "1" ]; then
        NOW=$(date +%s); MT=$(stat -c %Y "$STATE_DIR/topology.env" 2>/dev/null || echo 0)
        if [ $((NOW - MT)) -ge 6 ]; then
          ha_log WATCHDOG "node=$SELF_IP role=replica drift(source=${CUR:-none} io=${IO:-none} sql=${SQL:-none} super_ro=${RO}) -> reconfigure to master=$MASTER_IP" watchdog
          /opt/ha-web/scripts/reconfigure_replica.sh "$MASTER_IP" >> "$LOG_DIR/watchdog.log" 2>&1
          sleep 3
        fi
      fi
    else
      RO=$(mysql_q "SELECT @@read_only")
      if [ "$RO" = "1" ]; then
        ha_log WATCHDOG "node=$SELF_IP role=master but read_only=1 -> fix" watchdog
        mysql_q "SET PERSIST super_read_only=OFF; SET PERSIST read_only=OFF;" >/dev/null 2>&1
      fi
    fi
  fi
  sleep 3
done
