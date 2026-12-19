#!/bin/bash
# 集群一键部署（在 129 上执行；前提：仓库已解压到三台节点 /opt/ha-web 且镜像已 pull）
# 用法: deploy_all.sh [step]
#   step: all(默认) | keys | setup | mysql | apps | keepalived | verify
set -u
source /opt/ha-web/scripts/ha_settings.sh
SELF_IP=$(cat "$STATE_DIR/node_ip" 2>/dev/null || echo "$INIT_MASTER")
STEP="${1:-all}"
M="mysql -uroot"

wait_mysql() {
  local ip="$1" i
  for i in $(seq 1 90); do
    if rssh "$ip" "docker inspect -f '{{.State.Health.Status}}' ha-mysql 2>/dev/null | grep -q healthy"; then echo "mysql on $ip healthy (${i}x2s)"; return 0; fi
    sleep 2
  done
  echo "mysql on $ip NOT healthy in 180s"; rssh "$ip" "docker logs --tail 20 ha-mysql 2>&1"; return 1
}

if [ "$STEP" = "all" ] || [ "$STEP" = "keys" ]; then
  echo "== [keys] build ssh trust mesh among $ALL_NODES =="
  for ip in $ALL_NODES; do
    rssh "$ip" "[ -f $SSH_KEY ] || ssh-keygen -t rsa -b 2048 -N '' -f $SSH_KEY -q; echo ok" >/dev/null || { echo "keygen failed on $ip"; exit 1; }
  done
  rm -f /tmp/ha_pubkeys
  for ip in $ALL_NODES; do rssh "$ip" "cat $SSH_KEY.pub" >> /tmp/ha_pubkeys; done
  # 逐台写入全部公钥（去重）
  for ip in $ALL_NODES; do
    while read -r k; do
      [ -z "$k" ] && continue
      rssh "$ip" "grep -qF '$k' /root/.ssh/authorized_keys || echo '$k' >> /root/.ssh/authorized_keys"
    done < /tmp/ha_pubkeys
  done
  for ip in $ALL_NODES; do rssh "$ip" "echo \$((1+1)) >/dev/null && echo mesh_ok_$ip"; done
fi

if [ "$STEP" = "all" ] || [ "$STEP" = "setup" ]; then
  echo "== [setup] node setup =="
  rssh 192.168.146.129 "/opt/ha-web/scripts/node_setup.sh 192.168.146.129 1" || exit 1
  rssh 192.168.146.133 "/opt/ha-web/scripts/node_setup.sh 192.168.146.133 2" || exit 1
  rssh 192.168.146.134 "/opt/ha-web/scripts/node_setup.sh 192.168.146.134 3" || exit 1
fi

if [ "$STEP" = "all" ] || [ "$STEP" = "mysql" ]; then
  echo "== [mysql] start mysql containers =="
  for ip in $ALL_NODES; do
    rssh "$ip" "cd /opt/ha-web && docker compose up -d mysql" || exit 1
  done
  wait_mysql 192.168.146.129 || exit 1
  /opt/ha-web/scripts/init_master.sh || exit 1
  wait_mysql 192.168.146.133 || exit 1
  wait_mysql 192.168.146.134 || exit 1
  rssh 192.168.146.133 "/opt/ha-web/scripts/init_replica.sh 192.168.146.129" || exit 1
  rssh 192.168.146.134 "/opt/ha-web/scripts/init_replica.sh 192.168.146.129" || exit 1
fi

if [ "$STEP" = "all" ] || [ "$STEP" = "apps" ]; then
  echo "== [apps] build & start app/nginx/exporter =="
  for ip in $ALL_NODES; do
    rssh "$ip" "cd /opt/ha-web && docker compose up -d --build app-v1 app-v2 nginx exporter" 2>&1 | tail -4 || exit 1
  done
  sleep 3
  for ip in $ALL_NODES; do rssh "$ip" "/opt/ha-web/scripts/render_nginx.sh"; done
  for ip in $ALL_NODES; do rssh "$ip" "systemctl restart ha-watchdog ha-inspect 2>/dev/null; docker ps --format '{{.Names}}={{.Status}}' | tr '\n' ' '; echo"; done
fi

if [ "$STEP" = "all" ] || [ "$STEP" = "keepalived" ]; then
  echo "== [keepalived] start keepalived (129 first) =="
  rssh 192.168.146.129 "systemctl restart keepalived; sleep 1; systemctl is-active keepalived"
  sleep 2
  rssh 192.168.146.133 "systemctl restart keepalived; systemctl is-active keepalived"
  rssh 192.168.146.134 "systemctl restart keepalived; systemctl is-active keepalived"
  sleep 3
  for ip in $ALL_NODES; do echo "$ip vip=$(rssh $ip "ip -o addr show ens33 | grep -c 192.168.146.200/") prio=$(rssh $ip "grep -E 'priority [0-9]+' /etc/keepalived/keepalived.conf | head -1")"; done
fi

if [ "$STEP" = "all" ] || [ "$STEP" = "verify" ]; then
  echo "== [verify] cluster summary =="
  /usr/bin/python3 /opt/ha-web/scripts/inspect.py --all
  echo "-- VIP write 3307 / read 3308 test --"
  curl -s -m 5 "http://$VIP:8080/api/read"; echo
  curl -s -m 5 "http://$VIP:8080/api/write?name=deploy_check"; echo
fi
