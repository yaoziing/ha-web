#!/bin/bash
# ===== HA Web 公共配置（所有节点 /opt/ha-web/scripts/ha_settings.sh）=====
export HA_DIR="/opt/ha-web"
# 口令等敏感配置来自 /opt/ha-web/.env（模板 node/env.template，已 gitignore，不入库）
if [ -f "$HA_DIR/.env" ]; then . "$HA_DIR/.env"; fi
export STATE_DIR="$HA_DIR/state"
export LOG_DIR="/var/log/ha"
export VIP="${VIP:-192.168.146.200}"
export VIP_IF="ens33"
export ALL_NODES="192.168.146.129 192.168.146.133 192.168.146.134"
export INIT_MASTER="192.168.146.129"
export MYSQL_ROOT_PASS="${MYSQL_ROOT_PASSWORD:-CHANGE_ME_MYSQL_ROOT_PASSWORD}"
export MYSQL_CONT="ha-mysql"
export NGINX_CONT="ha-nginx"
export APP_PASS="${APP_PASSWORD:-CHANGE_ME_APP_PASSWORD}"
export REPL_USER="repl"
export REPL_PASS="${REPL_PASSWORD:-CHANGE_ME_REPL_PASSWORD}"
export BACKUP_USER="bkp"
export BACKUP_PASS="${BACKUP_PASSWORD:-CHANGE_ME_BACKUP_PASSWORD}"
export MON_PASS="${MONITOR_PASSWORD:-CHANGE_ME_MONITOR_PASSWORD}"
export DINGTALK_WEBHOOK="${DINGTALK_WEBHOOK:-}"
export SSH_KEY="/root/.ssh/id_rsa_ha"
export SSH_OPTS="-i $SSH_KEY -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 -o BatchMode=yes -o LogLevel=ERROR"

mkdir -p "$STATE_DIR" "$LOG_DIR"

# 统一日志：ha_log <topic> <message> [logfile]
ha_log() {
  local topic="$1" msg="$2" file="${3:-ha}"
  echo "$(date '+%F %T.%3N') [$topic] $msg" | tee -a "$LOG_DIR/${file}.log"
}

# 本机 mysql 容器内执行 SQL（免 shell 解析、无密码告警）
mysql_q() {
  docker exec -i -e MYSQL_PWD="$MYSQL_ROOT_PASS" "$MYSQL_CONT" \
    mysql -uroot -N -B --connect-timeout=3 -e "$1" 2>/dev/null
}

# 垂直格式查询（SHOW REPLICA STATUS\G 等，需字段名）
mysql_v() {
  docker exec -i -e MYSQL_PWD="$MYSQL_ROOT_PASS" "$MYSQL_CONT" \
    mysql -uroot --connect-timeout=3 -e "$1" 2>/dev/null
}

# 本机 mysqld 进程级健康检查：容器 running + mysqladmin ping 成功
mysql_up() {
  [ "$(docker inspect -f '{{.State.Running}}' "$MYSQL_CONT" 2>/dev/null)" = "true" ] || return 1
  docker exec -e MYSQL_PWD="$MYSQL_ROOT_PASS" "$MYSQL_CONT" \
    mysqladmin -uroot --connect-timeout=2 ping >/dev/null 2>&1
}

# 钉钉通知：配置了 DINGTALK_WEBHOOK 走真实 webhook，否则写模拟日志
# notify_dingtalk <title> <text>
notify_dingtalk() {
  local title="$1" text="$2" ts payload
  ts=$(date '+%F %T')
  if [ -n "$DINGTALK_WEBHOOK" ]; then
    payload=$(printf '{"msgtype":"markdown","markdown":{"title":"%s","text":"### %s\\n\\n- 时间: %s\\n- 内容: %s"}}' "$title" "$title" "$ts" "$text")
    curl -s -m 3 -H 'Content-Type: application/json' -d "$payload" "$DINGTALK_WEBHOOK" >/dev/null 2>&1 || true
  fi
  echo "$(date '+%F %T.%3N') [DINGTALK${DINGTALK_WEBHOOK:+(webhook)}] [$title] $text" >> "$LOG_DIR/dingtalk.log"
}

# 远端执行（root + 集群免密 key）；目标为本机时直接本地执行
LOCAL_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
rssh() {
  local ip="$1"; shift
  if [ "$ip" = "$LOCAL_IP" ]; then
    bash -c "$*"
  else
    ssh $SSH_OPTS "root@$ip" "$@"
  fi
}
