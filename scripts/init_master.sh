#!/bin/bash
# 在主库节点执行一次：创建业务库、应用/复制/备份账号、示例表与种子数据
source /opt/ha-web/scripts/ha_settings.sh
SELF_IP=$(cat "$STATE_DIR/node_ip" 2>/dev/null)
mysql_up || { echo "mysqld not up on $SELF_IP"; exit 1; }
/opt/ha-web/scripts/enable_semisync.sh

mysql_q "
CREATE DATABASE IF NOT EXISTS appdb DEFAULT CHARACTER SET utf8mb4;
CREATE USER IF NOT EXISTS 'app'@'%' IDENTIFIED WITH mysql_native_password BY '$APP_PASS';
GRANT SELECT,INSERT,UPDATE,DELETE ON appdb.* TO 'app'@'%';
CREATE USER IF NOT EXISTS '$REPL_USER'@'%' IDENTIFIED WITH mysql_native_password BY '$REPL_PASS';
GRANT REPLICATION SLAVE, REPLICATION CLIENT ON *.* TO '$REPL_USER'@'%';
CREATE USER IF NOT EXISTS '$BACKUP_USER'@'%' IDENTIFIED WITH mysql_native_password BY '$BACKUP_PASS';
GRANT BACKUP_ADMIN, PROCESS, RELOAD, REPLICATION CLIENT, LOCK TABLES, SELECT ON *.* TO '$BACKUP_USER'@'%';
CREATE USER IF NOT EXISTS 'monitor'@'%' IDENTIFIED WITH mysql_native_password BY '$MON_PASS';
GRANT PROCESS, REPLICATION CLIENT, SELECT ON *.* TO 'monitor'@'%';
FLUSH PRIVILEGES;
USE appdb;
CREATE TABLE IF NOT EXISTS items (
  id INT AUTO_INCREMENT PRIMARY KEY,
  name VARCHAR(64) NOT NULL,
  version VARCHAR(8) DEFAULT NULL,
  node VARCHAR(32) DEFAULT NULL,
  created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  KEY idx_created (created_at)
) ENGINE=InnoDB;
" || { echo "init schema failed"; exit 1; }

CNT=$(mysql_q "SELECT COUNT(*) FROM appdb.items")
if [ "${CNT:-0}" -eq 0 ]; then
  for i in $(seq 1 20); do
    mysql_q "INSERT INTO appdb.items(name, version, node) VALUES('seed_$i','v1','$SELF_IP')"
  done
fi
echo "master initialized on $SELF_IP: items=$(mysql_q 'SELECT COUNT(*) FROM appdb.items')"
mysql_q "SHOW GLOBAL STATUS LIKE 'Rpl_semi_sync_master_status'"
