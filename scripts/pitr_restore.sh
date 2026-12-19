#!/bin/bash
# PITR：全备 + （可选）增量链 + binlog 回放到指定时间点，并在隔离实例（127.0.0.1:3406）校验数据
# 用法: pitr_restore.sh "<stop_datetime YYYY-MM-DD HH:MM:SS>" [预期 items 行数] [--no-incr]
# 说明：
#   - 不覆盖生产库；备份目录保持原样可重复使用（准备动作全部在拷贝出来的工作目录上进行）
#   - 回放起点 = 最近一次被应用的备份（增量）的 binlog 位点；无增量时用全备的位点
#   - PITR_KEEP=1 可保留隔离实例用于人工核对/导出
source /opt/ha-web/scripts/ha_settings.sh
TARGET="$1"; EXPECT_CNT="$2"; NO_INCR=0
[ "$EXPECT_CNT" = "--no-incr" ] && { NO_INCR=1; EXPECT_CNT=""; }
[ "$3" = "--no-incr" ] && NO_INCR=1
[ -z "$TARGET" ] && { echo 'usage: pitr_restore.sh "2026-12-19 15:00:00" [expected_rows] [--no-incr]'; exit 1; }
BK_ROOT=/data/ha/backup
RESTORE_ROOT=/data/ha/restore
# shellcheck disable=SC1091
source "$BK_ROOT/full_latest.env"
PITR_NAME=ha-mysql-pitr
PITR_PORT=3406
STAMP=$(date +%Y%m%d_%H%M%S)
WORK="$RESTORE_ROOT/work_$STAMP"
T0=$(date +%s)

echo "[1/6] copy full + prepare work dir -> $WORK"
mkdir -p "$RESTORE_ROOT"
cp -a "$FULL_DIR" "$WORK" || exit 1
START_FILE="$FULL_BINLOG_FILE"; START_POS="$FULL_BINLOG_POS"
# 1) 先在拷贝上对全备做 --apply-log-only（xtrabackup 要求：应用增量前基准备份必须以此方式 prepare）
xtrabackup --defaults-file=$HA_DIR/mysql/xtrabackup.cnf --prepare --apply-log-only --target-dir="$WORK" >> "$LOG_DIR/pitr.log" 2>&1 || { echo "base prepare failed"; exit 1; }
# 2) 逐个增量：先把增量目录拷贝出来（--incremental-dir 会消费/改写该目录，原始备份必须保持可复用），再 apply-log-only 合并
if [ "$NO_INCR" != "1" ]; then
  for d in $(ls -d "$BK_ROOT"/incr_* 2>/dev/null | sort); do
    IC="$RESTORE_ROOT/incrcopy_${STAMP}_$(basename "$d")"
    cp -a "$d" "$IC" || { echo "copy incr $d failed"; exit 1; }
    xtrabackup --defaults-file=$HA_DIR/mysql/xtrabackup.cnf --prepare --apply-log-only --target-dir="$WORK" --incremental-dir="$IC" >> "$LOG_DIR/pitr.log" 2>&1 || { echo "apply incr $d failed"; rm -rf "$IC"; exit 1; }
    rm -rf "$IC"
    START_FILE=$(awk '{print $1}' "$d/xtrabackup_binlog_info")
    START_POS=$(awk '{print $2}' "$d/xtrabackup_binlog_info")
    echo "      applied incremental $(basename "$d") (binlog pos -> $START_FILE:$START_POS)"
  done
fi
# 3) 最终 prepare：回滚未提交事务，得到一致可启动的数据目录
xtrabackup --defaults-file=$HA_DIR/mysql/xtrabackup.cnf --prepare --target-dir="$WORK" >> "$LOG_DIR/pitr.log" 2>&1 || { echo "final prepare failed"; exit 1; }
chown -R 999:999 "$WORK"
echo "      binlog replay start: $START_FILE:$START_POS"

echo "[2/6] start isolated restore instance $PITR_NAME on 127.0.0.1:$PITR_PORT"
docker rm -f "$PITR_NAME" >/dev/null 2>&1 || true
docker run -d --name "$PITR_NAME" --memory 420m \
  -p 127.0.0.1:$PITR_PORT:3306 \
  -v "$WORK":/data/ha/mysql \
  -e TZ=Asia/Shanghai \
  mysql:8.0.35 \
  --datadir=/data/ha/mysql --server-id=999 --port=3306 \
  --gtid-mode=ON --enforce-gtid-consistency=ON --log-bin=mysql-bin \
  --read-only=OFF --super-read-only=OFF --skip-replica-start \
  --performance-schema=OFF --innodb-buffer-pool-size=64M --skip-name-resolve \
  --plugin-load-add=semisync_master.so --plugin-load-add=semisync_slave.so \
  >/dev/null 2>&1 || { echo "start restore container failed"; exit 1; }
for i in $(seq 1 90); do
  docker exec -e MYSQL_PWD="$MYSQL_ROOT_PASS" "$PITR_NAME" mysqladmin -uroot --connect-timeout=1 ping >/dev/null 2>&1 && break
  sleep 1
done
docker exec -e MYSQL_PWD="$MYSQL_ROOT_PASS" "$PITR_NAME" mysqladmin -uroot ping >/dev/null 2>&1 || { echo "restore instance not ready"; docker logs --tail 15 "$PITR_NAME"; exit 1; }

echo "[3/6] replay binlog from $START_FILE:$START_POS until '$TARGET'"
CMDFILE=/tmp/pitr_replay_$$.sh
: > "$CMDFILE"
# PITR_STOP_POS 非空时用精确位点截止（同一秒内既有业务写入又有误操作时使用）；否则按时间点截止
if [ -n "${PITR_STOP_POS:-}" ]; then
  STOP_OPT="--stop-position=$PITR_STOP_POS"
  echo "      stop mode: position $PITR_STOP_POS"
else
  STOP_OPT="--stop-datetime='$TARGET'"
fi
for f in $(ls /data/ha/mysql/mysql-bin.[0-9]* 2>/dev/null | sort); do
  base=${f##*/}
  if [[ "$base" < "$START_FILE" ]]; then continue; fi
  if [ "$base" = "$START_FILE" ]; then
    echo "/usr/bin/mysqlbinlog --start-position=$START_POS $STOP_OPT /data/ha/mysql/$base 2>/dev/null" >> "$CMDFILE"
  else
    echo "/usr/bin/mysqlbinlog $STOP_OPT /data/ha/mysql/$base 2>/dev/null" >> "$CMDFILE"
  fi
done
echo "      replay plan: $(grep -c mysqlbinlog "$CMDFILE") binlog file(s)"
bash "$CMDFILE" | docker exec -i -e MYSQL_PWD="$MYSQL_ROOT_PASS" "$PITR_NAME" mysql -uroot --binary-mode 2>> "$LOG_DIR/pitr.log" >/dev/null
RC=${PIPESTATUS[0]}
rm -f "$CMDFILE"
if [ "$RC" -ne 0 ]; then echo "binlog replay failed rc=$RC, see /var/log/ha/pitr.log"; docker rm -f "$PITR_NAME" >/dev/null 2>&1; exit 1; fi

echo "[4/6] verify restored data on 127.0.0.1:$PITR_PORT"
Q() { docker exec -e MYSQL_PWD="$MYSQL_ROOT_PASS" "$PITR_NAME" mysql -uroot -N -B -e "$1" 2>/dev/null; }
CNT=$(Q "SELECT COUNT(*) FROM appdb.items")
MAXID=$(Q "SELECT COALESCE(MAX(id),0) FROM appdb.items")
TABLES=$(Q "SHOW TABLES FROM appdb" | tr '\n' ' ')
echo "      restored appdb tables: [$TABLES] items rows=$CNT max_id=$MAXID"
if [ -n "$EXPECT_CNT" ]; then
  if [ "$CNT" = "$EXPECT_CNT" ]; then echo "      COUNT CHECK PASS (expected=$EXPECT_CNT)"; else echo "      COUNT CHECK FAIL expected=$EXPECT_CNT got=$CNT"; docker rm -f "$PITR_NAME" >/dev/null 2>&1; exit 2; fi
fi

echo "[5/6] stop restore instance"
if [ "${PITR_KEEP:-0}" = "1" ]; then echo "      PITR_KEEP=1, container $PITR_NAME kept on 127.0.0.1:$PITR_PORT"; else docker rm -f "$PITR_NAME" >/dev/null 2>&1; fi

T1=$(date +%s)
echo "[6/6] done. target='$TARGET' rows=$CNT replay_time=$((T1-T0))s work=$WORK"
echo "$(date '+%F %T') [PITR] target='$TARGET' restored_rows=$CNT took=$((T1-T0))s start=$START_FILE:$START_POS work=$WORK" >> "$LOG_DIR/pitr.log"
