#!/bin/bash
# 在单台节点上执行的初始化（由 deploy_all.sh 通过 ssh 调用）
# 用法: node_setup.sh <node_ip> <server_id>
set -e
source /opt/ha-web/scripts/ha_settings.sh
NODE_IP="$1"; SERVER_ID="$2"
[ -z "$NODE_IP" ] || [ -z "$SERVER_ID" ] && { echo "usage: node_setup.sh <node_ip> <server_id>"; exit 1; }
NODE_ID=${NODE_IP##*.}
echo "== node_setup on $NODE_IP (server_id=$SERVER_ID) =="

chmod +x "$HA_DIR"/scripts/*.sh "$HA_DIR"/scripts/*.py

# ---- .env ----
sed -e "s/__NODE_IP__/$NODE_IP/" -e "s/__SERVER_ID__/$SERVER_ID/" "$HA_DIR"/node/env.template > "$HA_DIR"/.env

# ---- top-level symlinks so `docker compose` works in /opt/ha-web ----
ln -sfn "$HA_DIR/node/docker-compose.yml" "$HA_DIR/docker-compose.yml"
ln -sfn "$HA_DIR/node/app" "$HA_DIR/app"
ln -sfn "$HA_DIR/node/nginx" "$HA_DIR/nginx"
ln -sfn "$HA_DIR/node/mysql" "$HA_DIR/mysql"
ln -sfn "$HA_DIR/node/monitor" "$HA_DIR/monitor"

# ---- directories ----
mkdir -p "$HA_DIR"/logs/nginx "$HA_DIR"/logs/mysql "$HA_DIR"/metrics "$STATE_DIR" "$LOG_DIR"
mkdir -p /data/ha/mysql /data/ha/backup /data/ha/prometheus /data/ha/grafana /data/ha/restore
chown -R 999:999 /data/ha/mysql "$HA_DIR"/logs/mysql
chown -R 472:472 /data/ha/grafana
chmod 755 /data/ha /data/ha/backup /data/ha/restore

# ---- state ----
echo "$NODE_IP" > "$STATE_DIR/node_ip"
if [ ! -f "$STATE_DIR/topology.env" ]; then
  cat > "$STATE_DIR/topology.env" <<EOF
MASTER_IP=$INIT_MASTER
UPDATED_AT="$(date '+%F %T')"
UPDATED_BY=deploy
EOF
fi
[ -f "$STATE_DIR/gray_v2_weight" ] || echo 0 > "$STATE_DIR/gray_v2_weight"

# ---- keepalived ----
mkdir -p /etc/keepalived
cp "$HA_DIR"/keepalived/keepalived-$NODE_ID.conf /etc/keepalived/keepalived.conf
chmod 644 /etc/keepalived/keepalived.conf
systemctl enable keepalived >/dev/null 2>&1 || true

# ---- systemd units ----
cp "$HA_DIR"/systemd/ha-watchdog.service "$HA_DIR"/systemd/ha-inspect.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable ha-watchdog ha-inspect >/dev/null 2>&1 || true

# ---- ssh key (mesh done by deploy_all) ----
mkdir -p /root/.ssh && chmod 700 /root/.ssh
if [ ! -f "$HA_DIR/state/ssh_key_ready" ]; then
  [ -f "$SSH_KEY" ] || ssh-keygen -t rsa -b 2048 -N "" -f "$SSH_KEY" -q
  touch "$HA_DIR/state/ssh_key_ready"
fi
echo "node_setup done on $NODE_IP"
