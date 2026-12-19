#!/bin/bash
# 增量备份（基于最近一次全备 + 已有增量链），binlog 由 MySQL 持续归档在 datadir
source /opt/ha-web/scripts/ha_settings.sh
SELF_IP=$(cat "$STATE_DIR/node_ip" 2>/dev/null)
# shellcheck disable=SC1091
source "$STATE_DIR/topology.env"
[ "$MASTER_IP" != "$SELF_IP" ] && { echo "backup_incr.sh 需在当前主库节点($MASTER_IP)执行"; exit 1; }
BK_ROOT=/data/ha/backup
# shellcheck disable=SC1091
source "$BK_ROOT/full_latest.env"
LATEST_INCR=$(grep '^LATEST_INCR_DIR=' "$BK_ROOT/full_latest.env" | cut -d= -f2-)
BASE="${LATEST_INCR:-$FULL_DIR}"
TS=$(date +%Y%m%d_%H%M%S)
DST="$BK_ROOT/incr_$TS"
mkdir -p "$DST"
T0=$(date +%s)
xtrabackup --defaults-file=$HA_DIR/mysql/xtrabackup.cnf --backup \
  --target-dir="$DST" --incremental-basedir="$BASE" \
  --host=127.0.0.1 --port=3306 --user="$BACKUP_USER" --password="$BACKUP_PASS" \
  > "$LOG_DIR/backup_incr_$TS.log" 2>&1 || { echo "incremental backup FAILED"; tail -5 "$LOG_DIR/backup_incr_$TS.log"; exit 1; }
# 增量备份拥有更新的 binlog 位点，PITR 回放须从最近一次备份的位点开始（避免重复回放）
INCR_FILE=$(awk '{print $1}' "$DST/xtrabackup_binlog_info")
INCR_POS=$(awk '{print $2}' "$DST/xtrabackup_binlog_info")
INCR_GTID=$(awk '{print $3}' "$DST/xtrabackup_binlog_info")
cat >> "$BK_ROOT/full_latest.env" <<EOF
LATEST_INCR_DIR=$DST
BINLOG_FILE=$INCR_FILE
BINLOG_POS=$INCR_POS
BACKUP_GTID=$INCR_GTID
EOF
T1=$(date +%s)
SIZE=$(du -sh "$DST" | awk '{print $1}')
echo "incremental backup OK: dir=$DST base=$BASE size=$SIZE took=$((T1-T0))s"
echo "$(date '+%F %T') [BACKUP] incr dir=$DST base=$BASE size=$SIZE took=$((T1-T0))s" >> "$LOG_DIR/backup.log"
