#!/bin/bash
# keepalived notify：记录时间线；升级为 MASTER 时后台触发 on_master.sh（主库提升+拓扑刷新）
STATE="$1"
SELF_IP=$(cat /opt/ha-web/state/node_ip 2>/dev/null)
LOG=/var/log/ha/keepalived_notify.log
mkdir -p /var/log/ha
echo "$(date '+%F %T.%3N') [$SELF_IP] keepalived notify: $STATE vip=$(ip -o addr show ens33 2>/dev/null | grep -c '192.168.146.200/')" >> "$LOG"
if [ "$STATE" = "MASTER" ]; then
  date +%s.%N > /var/log/ha/vip_acquired.ts
  nohup /opt/ha-web/scripts/on_master.sh >> /var/log/ha/on_master.log 2>&1 < /dev/null &
fi
exit 0
