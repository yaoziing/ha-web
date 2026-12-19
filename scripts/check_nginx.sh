#!/bin/bash
# keepalived vrrp_script：检查本机 nginx 网关存活（/healthz 200）
curl -sf -m 1 http://127.0.0.1:8080/healthz >/dev/null 2>&1
