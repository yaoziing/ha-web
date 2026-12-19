#!/bin/bash
# 一键回滚：全集群 v1=100% / v2 下线，reload 热加载，并记录耗时 + 钉钉通知
source /opt/ha-web/scripts/ha_settings.sh
REASON="${1:-manual rollback}"
T0=$(date +%s.%N)
/opt/ha-web/scripts/apply_gray.sh 0 >/dev/null || { echo "rollback failed"; exit 1; }
T1=$(date +%s.%N)
MS=$(awk -v a="$T0" -v b="$T1" 'BEGIN{printf "%.0f", (b-a)*1000}')
ha_log GRAY "ROLLBACK -> v1 100% took ${MS}ms reason: $REASON" gray
notify_dingtalk "灰度发布回滚" "已回切 v1 100%，reload 耗时 ${MS}ms；原因: $REASON"
echo "rollback done in ${MS}ms"
