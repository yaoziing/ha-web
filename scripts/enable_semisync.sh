#!/bin/bash
# 开启半同步（双插件在所有节点均已加载，提升后无需重启即可作为半同步主库）
# 通过 SET PERSIST 写入 mysqld-auto.cnf，重启后仍生效
source /opt/ha-web/scripts/ha_settings.sh
mysql_up || { echo "mysqld not up"; exit 1; }
mysql_q "SET PERSIST rpl_semi_sync_master_enabled=ON;" || exit 1
mysql_q "SET PERSIST rpl_semi_sync_slave_enabled=ON;" || exit 1
mysql_q "SET PERSIST rpl_semi_sync_master_timeout=3000;" || exit 1
mysql_q "SET PERSIST rpl_semi_sync_master_wait_for_slave_count=1;" || exit 1
mysql_q "SET PERSIST rpl_semi_sync_master_wait_point='AFTER_SYNC';" || exit 1
mysql_q "SET GLOBAL rpl_semi_sync_master_enabled=ON; SET GLOBAL rpl_semi_sync_slave_enabled=ON;" || exit 1
echo "semi-sync enabled on $(cat $STATE_DIR/node_ip): master=$(mysql_q "SHOW GLOBAL STATUS LIKE 'Rpl_semi_sync_master_status'" | awk '{print $2}') slave_plugin=$(mysql_q "SHOW GLOBAL VARIABLES LIKE 'rpl_semi_sync_slave_enabled'" | awk '{print $2}') timeout=$(mysql_q "SHOW GLOBAL VARIABLES LIKE 'rpl_semi_sync_master_timeout'" | awk '{print $2}')"
