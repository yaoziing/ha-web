#!/bin/bash
# 集群状态总览（任一节点执行，ssh 采集三节点）
source /opt/ha-web/scripts/ha_settings.sh
SELF_IP=$(cat "$STATE_DIR/node_ip" 2>/dev/null)
#line="NODE        IP               VIP  ROLE    MYSQL SUPER_RO  SEMI_MST  SEMI_SLV  CLIENTS  SOURCE           IO   SQL  LAG  SRC_STATE"
printf "%-11s %-15s %-4s %-7s %-5s %-8s %-8s %-9s %-7s %-15s %-4s %-4s %-4s %s\n" NODE IP VIP ROLE MYSQL SUPER_RO SEMI_MST SEMI_SLV CLIENTS SOURCE IO SQL LAG REPL_STATE
for ip in $ALL_NODES; do
  Q() { rssh "$ip" "docker exec -e MYSQL_PWD='$MYSQL_ROOT_PASS' $MYSQL_CONT mysql -uroot $1 2>/dev/null" 2>/dev/null; }
  VIPN=$(rssh "$ip" "ip -o addr show $VIP_IF 2>/dev/null | grep -c ' $VIP/'" 2>/dev/null)
  TOPO=$(rssh "$ip" "grep '^MASTER_IP=' $STATE_DIR/topology.env 2>/dev/null | cut -d= -f2" 2>/dev/null)
  UP=$(rssh "$ip" "[ \"\$(docker inspect -f '{{.State.Running}}' $MYSQL_CONT 2>/dev/null)\" = true ] && docker exec -e MYSQL_PWD='$MYSQL_ROOT_PASS' $MYSQL_CONT mysqladmin -uroot --connect-timeout=2 ping >/dev/null 2>&1 && echo 1 || echo 0" 2>/dev/null)
  ROLE="REPLICA"; [ "$TOPO" = "$ip" ] && ROLE="MASTER"
  [ "$VIPN" = "1" ] && VIPN="YES" || VIPN="no"
  if [ "$UP" = "1" ]; then
    RO=$(Q "-N -B -e 'SELECT @@super_read_only'")
    SM=$(Q "-N -B -e \"SHOW GLOBAL STATUS LIKE 'Rpl_semi_sync_master_status'\"" | awk '{print $2}')
    SS=$(Q "-N -B -e \"SHOW GLOBAL STATUS LIKE 'Rpl_semi_sync_slave_status'\"" | awk '{print $2}')
    CL=$(Q "-N -B -e \"SHOW GLOBAL STATUS LIKE 'Rpl_semi_sync_master_clients'\"" | awk '{print $2}')
    ST=$(Q "-e 'SHOW REPLICA STATUS\G'")
    IO=$(echo "$ST" | awk -F': ' '/Replica_IO_Running:/{print $2}' | head -1)
    SQL=$(echo "$ST" | awk -F': ' '/Replica_SQL_Running:/{print $2}' | head -1)
    LAG=$(echo "$ST" | awk -F': ' '/Seconds_Behind_Source:/{print $2}' | head -1)
    SRC=$(echo "$ST" | awk -F': ' '/Source_Host:/{print $2}' | head -1)
    RS=$(echo "$ST" | awk -F': ' '/Replica_SQL_Running_State:/{print $2}' | head -1 | cut -c1-46)
    printf "%-11s %-15s %-4s %-7s %-5s %-8s %-8s %-9s %-7s %-15s %-4s %-4s %-4s %s\n" "node-${ip##*.}" "$ip" "$VIPN" "$ROLE" "$UP" "${RO:-?}" "${SM:-?}" "${SS:-?}" "${CL:-0}" "${SRC:--}" "${IO:--}" "${SQL:--}" "${LAG:--}" "${RS:--}"
  else
    printf "%-11s %-15s %-4s %-7s %-5s %-8s %-8s %-9s %-7s %-15s %-4s %-4s %-4s %s\n" "node-${ip##*.}" "$ip" "$VIPN" "$ROLE" "0" "-" "-" "-" "-" "-" "-" "-" "-" "mysqld down/unreachable"
  fi
done
