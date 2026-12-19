#!/bin/bash
# 全量备份（XtraBackup，热备不锁业务），仅需在 129（已装 percona-xtrabackup 8.0.35）执行
# 输出: /data/ha/backup/full_<ts>/  以及 /data/ha/backup/full_latest.env 记录 binlog 位点
source /opt/ha-web/scripts/ha_settings.sh
SELF_IP=$(cat "$STATE_DIR/node_ip" 2>/dev/null)
# shellcheck disable=SC1091
source "$STATE_DIR/topology.env"
[ "$MASTER_IP" != "$SELF_IP" ] && { echo "backup_full.sh 需在当前主库节点($MASTER_IP)执行"; exit 1; }
[ -x /usr/bin/xtrabackup ] || { echo "xtrabackup not found"; exit 1; }
BK_ROOT=/data/ha/backup
TS=$(date +%Y%m%d_%H%M%S)
DST="$BK_ROOT/full_$TS"
mkdir -p "$DST"
T0=$(date +%s)
xtrabackup --defaults-file=$HA_DIR/mysql/xtrabackup.cnf --backup \
  --target-dir="$DST" \
  --host=127.0.0.1 --port=3306 --user="$BACKUP_USER" --password="$BACKUP_PASS" \
  > "$LOG_DIR/backup_full_$TS.log" 2>&1 || { echo "xtrabackup backup FAILED, see /var/log/ha/backup_full_$TS.log"; tail -5 "$LOG_DIR/backup_full_$TS.log"; exit 1; }
# 注意：备份目录保持"未 prepare"状态（可重复用于恢复/增量链的 base），
# 恢复时由 pitr_restore.sh 在拷贝出来的工作目录上执行 --prepare/--incremental-dir
BINLOG_FILE=$(awk '{print $1}' "$DST/xtrabackup_binlog_info")
BINLOG_POS=$(awk '{print $2}' "$DST/xtrabackup_binlog_info")
GTID=$(awk '{print $3}' "$DST/xtrabackup_binlog_info")
T1=$(date +%s)
SIZE=$(du -sh "$DST" | awk '{print $1}')
echo "full backup OK: dir=$DST size=$SIZE binlog=$BINLOG_FILE:$BINLOG_POS took=$((T1-T0))s"
echo "$(date '+%F %T') [BACKUP] full dir=$DST size=$SIZE binlog=$BINLOG_FILE:$BINLOG_POS took=$((T1-T0))s" >> "$LOG_DIR/backup.log"
rm -rf "$BK_ROOT/incr_"* 2>/dev/null || true
cat > "$BK_ROOT/full_latest.env" <<EOF
FULL_DIR=$DST
FULL_TS=$TS
FULL_BINLOG_FILE=$BINLOG_FILE
FULL_BINLOG_POS=$BINLOG_POS
BINLOG_FILE=$BINLOG_FILE
BINLOG_POS=$BINLOG_POS
BACKUP_GTID=$GTID
EOF
