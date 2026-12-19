#!/bin/bash
# 将本节点配置为 <master_ip> 的从库（只读 + GTID 自动定位 + 半同步）
source /opt/ha-web/scripts/ha_settings.sh
M="$1"
[ -z "$M" ] && { echo "usage: reconfigure_replica.sh <master_ip>"; exit 1; }
SELF_IP=$(cat "$STATE_DIR/node_ip" 2>/dev/null)
mysql_up || { echo "mysqld not up on $SELF_IP"; exit 1; }

mysql_q "STOP REPLICA;" >/dev/null 2>&1 || true
mysql_q "SET PERSIST super_read_only=ON;" || exit 1
mysql_q "SET PERSIST read_only=ON;" || exit 1

CUR=$(mysql_q "SELECT HOST FROM performance_schema.replication_connection_configuration LIMIT 1")
if [ "$CUR" != "$M" ]; then
  mysql_q "STOP REPLICA; CHANGE REPLICATION SOURCE TO SOURCE_HOST='$M', SOURCE_PORT=3306, SOURCE_USER='$REPL_USER', SOURCE_PASSWORD='$REPL_PASS', SOURCE_AUTO_POSITION=1, SOURCE_CONNECT_RETRY=2, SOURCE_RETRY_COUNT=5, SOURCE_SSL=0, GET_SOURCE_PUBLIC_KEY=1;" || {
    echo "CHANGE REPLICATION SOURCE failed on $SELF_IP"; exit 1; }
fi
mysql_q "START REPLICA;" || { echo "START REPLICA failed on $SELF_IP"; exit 1; }
echo "replica on $SELF_IP -> master $M configured, io=$(mysql_v 'SHOW REPLICA STATUS\G' | awk -F': ' '/Replica_IO_Running:/{print $2}') sql=$(mysql_v 'SHOW REPLICA STATUS\G' | awk -F': ' '/Replica_SQL_Running:/{print $2}')"
