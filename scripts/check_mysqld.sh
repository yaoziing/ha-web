#!/bin/bash
# keepalived vrrp_script：进程级检查本机 mysqld 容器（容器 running + mysqladmin ping）
source /opt/ha-web/scripts/ha_settings.sh
mysql_up
