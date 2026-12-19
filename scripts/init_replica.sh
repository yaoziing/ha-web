#!/bin/bash
# 在从库节点执行：接入主库，GTID 自动定位 + 半同步 + 只读
source /opt/ha-web/scripts/ha_settings.sh
M="$1"
[ -z "$M" ] && { echo "usage: init_replica.sh <master_ip>"; exit 1; }
SELF_IP=$(cat "$STATE_DIR/node_ip" 2>/dev/null)
mysql_up || { echo "mysqld not up on $SELF_IP"; exit 1; }
/opt/ha-web/scripts/enable_semisync.sh
/opt/ha-web/scripts/reconfigure_replica.sh "$M" || exit 1
sleep 2
ST=$(mysql_v "SHOW REPLICA STATUS\G")
echo "---- $SELF_IP replica status ----"
echo "$ST" | grep -E "Source_Host:|Replica_IO_Running:|Replica_SQL_Running:|Seconds_Behind_Source:|Last_IO_Error:|Last_SQL_Error:" | sed 's/^ *//'
echo "super_read_only=$(mysql_q 'SELECT @@super_read_only') semi_sync_slave=$(mysql_q "SHOW GLOBAL STATUS LIKE 'Rpl_semi_sync_slave_status'" | awk '{print $2}')"
