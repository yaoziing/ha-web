# HA Web：基于 Docker Compose + Nginx 的高可用 Web 服务架构

> MySQL 一主两从（GTID + 半同步）+ Keepalived VIP + Nginx stream 读写分离 + Nginx upstream 灰度发布/自动回滚 + XtraBackup 全备/增量/PITR + Prometheus/Grafana 监控告警

## 1. 集群拓扑（3 台 CentOS 7 虚拟机）

| 节点 | IP | 初始角色 | Keepalived 优先级 | 说明 |
|---|---|---|---|---|
| node1 | 192.168.146.129 | MySQL 主库 + VIP + 网关 + 应用 | 150 | 主虚拟机；本机另装有 percona-xtrabackup 8.0.35 |
| node2 | 192.168.146.133 | MySQL 从库 + 网关 + 应用（故障时接任主库） | 120 | |
| node3 | 192.168.146.134 | MySQL 从库 + 网关 + 应用 | 100 | |

- **VIP**：`192.168.146.200/24`（ens33:0，keepalived VRRP 单播，vrid 51）
- 三台节点运行**同一套** Compose 栈（`/opt/ha-web/docker-compose.yml`），角色差异由 `topology.env` 与切换脚本驱动：
  - `ha-mysql`：mysql:8.0.35，host 端口 3306，datadir `/data/ha/mysql`（宿主机路径与容器内一致，便于 xtrabackup 热备）
  - `ha-app-v1` / `ha-app-v2`：python:3.12-alpine + pymysql，监听 `127.0.0.1:8001` / `127.0.0.1:8002`；**应用只连 VIP**（写 3307 / 读 3308）
  - `ha-nginx`：nginx:latest，`network_mode: host`
    - stream `3307` → 当前主库 3306；stream `3308` → 其余两个从库（读写分离）
    - http `8080` → `upstream app_backend`（v1/v2 按权重灰度）+ `limit_req` 写接口限流（20r/s，burst 20，超限 429）
  - `ha-exporter`：`0.0.0.0:9104/metrics`，暴露 `inspect` 采集的指标
- Keepalived（宿主机 systemd）：
  - `vrrp_script chk_mysqld`：每 2s 检查 `ha-mysql` 容器 running + `mysqladmin ping`，`fall 3`，`weight -160`（有效优先级降到 1，触发其他节点抢占）
  - `vrrp_script chk_nginx`：每 2s 检查 `http://127.0.0.1:8080/healthz`，`weight -20`
  - 所有节点 `state BACKUP` + 优先级选举；`notify_master` 后台执行 `on_master.sh`
- 监控（仅 129）：`/opt/ha-web/monitor/docker-compose.yml` → `ha-prometheus`(9090)、`ha-grafana`(3000)、`ha-alert-watch`（轮询 Prometheus 告警 API → 钉钉/日志）

## 2. 账号与访问入口（口令不入库，全部通过 `.env` 配置）

> 本仓库不含任何真实口令，代码/配置中统一使用 `CHANGE_ME_*` 占位符。部署前请在 `/opt/ha-web/.env`（由 `node/env.template` 生成，已 `.gitignore`）中把占位符替换为强口令；`scripts/ha_settings.sh` 与 `scripts/inspect.py` 会自动加载 `.env`。

| 项 | 配置项（`.env` 环境变量） | 说明 |
|---|---|---|
| MySQL root | `MYSQL_ROOT_PASSWORD` | `root@'%'` |
| 应用账号 `app` | `APP_PASSWORD` | `appdb.*` 读写，应用容器通过 `DB_PASS` 注入 |
| 复制账号 `repl` | `REPL_PASSWORD` | `REPLICATION SLAVE, REPLICATION CLIENT` |
| 备份账号 `bkp` | `BACKUP_PASSWORD` | `BACKUP_ADMIN, PROCESS, RELOAD, LOCK TABLES...` |
| 监控账号 `monitor` | `MONITOR_PASSWORD` | `PROCESS, REPLICATION CLIENT, SELECT` |
| Grafana `admin` | `GRAFANA_ADMIN_PASSWORD` | 启动监控栈时通过环境变量传入（默认占位符） |
| 钉钉机器人 | `DINGTALK_WEBHOOK` | 不设置则写入 `/var/log/ha/dingtalk.log`（模拟） |

| 访问入口 | 地址 |
|---|---|
| Grafana | http://192.168.146.129:3000 ，看板 `HA Web 高可用架构总览` |
| Prometheus | http://192.168.146.129:9090 |
| 应用灰度入口 | http://192.168.146.200:8080 （`/api/read`、`/api/write?name=x`、`/api/items`、`/healthz`） |
| MySQL 写入口 | VIP:3307（nginx stream → 主库） |
| MySQL 读入口 | VIP:3308（nginx stream → 两个从库轮询） |

## 3. 仓库结构

```
ha-web/
├── node/
│   ├── docker-compose.yml        # 每节点同一套栈：mysql/app-v1/app-v2/nginx/exporter
│   ├── env.template              # HA_DIR / NODE_IP / SERVER_ID / VIP + 口令占位符 CHANGE_ME_*
│   ├── app/                      # app.py（stdlib HTTP + PyMySQL，v1/v2 由 APP_VERSION 区分）+ Dockerfile
│   ├── mysql/conf.d/my.cnf       # GTID、ROW binlog、半同步插件加载、内存精简参数
│   ├── mysql/xtrabackup.cnf
│   ├── nginx/nginx.conf          # stream 3307/3308、http 8080、JSON access log、limit_req zone
│   ├── nginx/conf.d/app-gateway.conf
│   ├── nginx/stream.d/           # 由 render_nginx.sh 按 topology.env 生成
│   ├── nginx/upstream.d/         # 由 render_nginx.sh 按 gray_v2_weight 生成
│   └── monitor/                  # Prometheus 配置/告警规则 + Grafana provisioning + 看板 JSON
├── keepalived/keepalived-{129,133,134}.conf
├── systemd/                      # ha-watchdog.service / ha-inspect.service
└── scripts/
    ├── ha_settings.sh            # 公共变量/日志/mysql_q/notify_dingtalk/rssh
    ├── render_nginx.sh           # 渲染 stream 读写上游 + 灰度权重并 nginx -s reload 热加载
    ├── check_mysqld.sh / check_nginx.sh   # keepalived vrrp_script
    ├── keepalived_notify.sh      # notify 入口：记录 vip_acquired.ts，MASTER 时后台触发 on_master.sh
    ├── on_master.sh              # 切换核心：校验 relay 追平 → 围栏旧主(只读+改指向) → 提升新主 → 全集群刷新拓扑
    ├── apply_topology.sh         # 节点侧：写 topology.env → 重渲染 nginx → 从库重指向/主库可写
    ├── reconfigure_replica.sh    # 配置为指定主库的从库（只读 + GTID auto-position + 半同步）
    ├── watchdog.sh               # 常驻看门狗：非主节点自动 rejoin 为从库；主节点保障可写；持 VIP 时跳过防竞态
    ├── enable_semisync.sh        # SET PERSIST 开启半同步（避免 --initialize 阶段 unknown variable）
    ├── init_master.sh / init_replica.sh   # 初始化业务库/账号/表 + 接入主库
    ├── deploy_all.sh             # 集群部署编排（keys/setup/mysql/apps/keepalived/verify）
    ├── node_setup.sh             # 单节点初始化（.env、目录、keepalived、systemd）
    ├── gray_release.sh           # 灰度发布：5→20→50→100，统计 5xx/P95，超阈值自动回滚
    ├── apply_gray.sh / rollback.sh        # 全集群权重设置 / 一键回切 v1
    ├── loadgen.py                # 限速压测器（read/write/mixed，按 rps 匀速，统计 p95/p99/版本分布）
    ├── log_analyze.py            # 解析 nginx JSON access log：5xx 率、P50/P95/P99、v1/v2 分布
    ├── failover_drill.sh         # kill -9 主库演练：VIP 漂移/RTO/rejoin/自动回切 全自动测量
    ├── inspect.py                # 巡检脚本（--local/--all/--metrics-only/--loop），写 Prometheus 文本指标
    ├── exporter.py               # :9104 暴露 ha_metrics.prom
    ├── alert_watch.py            # Prometheus firing 告警 → 钉钉/日志
    ├── status.sh                 # 集群状态总览表
    ├── backup_full.sh / backup_incr.sh    # XtraBackup 全备 / 增量（binlog 位点写入 full_latest.env）
    └── pitr_restore.sh           # 全备+增量+binlog 回放到指定时间点，隔离实例 3406 校验
```

## 4. 部署与初始化（已在 192.168.146.{129,133,134} 上完成）

```bash
# 前置（每节点）：安装 docker-ce、keepalived、python3(3.6+)；准备镜像 mysql:8.0.35 nginx:latest python:3.12-alpine
# 0) 配置口令（必需）：把 node/env.template 里的全部 CHANGE_ME_* 替换为强口令（各节点一致），
#    或在 setup 完成后直接编辑各节点 /opt/ha-web/.env 中 CHANGE_ME_* 再执行后续步骤
# 1) 仓库解压到三节点 /opt/ha-web（chown -R root:root /opt/ha-web，脚本 755）
# 2) 由 129 执行：
bash /opt/ha-web/scripts/deploy_all.sh keys    # 建立 root 免密（id_rsa_ha）
bash /opt/ha-web/scripts/deploy_all.sh setup   # .env / 目录 / keepalived.conf / systemd 单元 / 软链
bash /opt/ha-web/scripts/deploy_all.sh mysql   # 启动 mysql、初始化主库与从库复制
bash /opt/ha-web/scripts/deploy_all.sh apps    # 构建并启动 app-v1/app-v2/nginx/exporter，渲染 nginx
bash /opt/ha-web/scripts/deploy_all.sh keepalived
# 3) 129 上启动监控栈（Grafana 口令从 .env 或环境变量读取，未设置则用占位符）：
cd /opt/ha-web/monitor && GRAFANA_ADMIN_PASSWORD='<你的Grafana口令>' docker compose up -d
```

注意：`keepalived.conf` 的 `unicast_peer` 每台不同（129: {133,134}；133: {129,134}；134: {129,133}），脚本 `check_*` 必须 root 所有且 755，否则 keepalived 1.3 `enable_script_security` 会禁用脚本。

## 5. 日常运维 / 演练命令

```bash
# 集群状态总览 & 巡检
bash /opt/ha-web/scripts/status.sh
python3 /opt/ha-web/scripts/inspect.py --all
python3 /opt/ha-web/scripts/inspect.py --local

# 灰度发布（在 VIP/主库节点执行；v2 故障注入用于验证自动回滚）
bash /opt/ha-web/scripts/gray_release.sh --window 8 --rate 120 --threads 12
#   注入 v2 故障：各节点 docker exec ha-app-v2 sh -c 'echo 0.15 > /tmp/bug_rate'；恢复：rm -f /tmp/bug_rate
#   手动权重：apply_gray.sh 20 ；一键回滚：rollback.sh "reason"

# 限流验证（写接口 20r/s burst 20）
docker run --rm --network host -v /opt/ha-web/scripts:/scripts:ro python:3.12-alpine \
  python3 /scripts/loadgen.py --url http://192.168.146.200:8080 --mode write --threads 30 --rate 0 --duration 6

# 主库 kill -9 切换演练（含 RTO/VIP 漂移/自动回切测量，结果写入 /var/log/ha/failover_drill_result.txt）
bash /opt/ha-web/scripts/failover_drill.sh

# 备份与 PITR（129 执行）
bash /opt/ha-web/scripts/backup_full.sh
bash /opt/ha-web/scripts/backup_incr.sh
bash /opt/ha-web/scripts/pitr_restore.sh "2026-12-19 14:38:26" 1124          # 按时间点
#   同秒内既有写入又有误操作时用精确位点：PITR_STOP_POS=<binlog event pos> ...
#   保留隔离实例导出核对：PITR_KEEP=1 ...
```

PITR 回灌生产（不覆盖原库的方案）：恢复校验通过后，用 `PITR_KEEP=1` 保留的 `ha-mysql-pitr`（127.0.0.1:3406）导出表，再导入主库：
`docker exec ha-mysql-pitr sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysqldump -uroot --set-gtid-purged=OFF --single-transaction appdb items' | docker exec -i -e MYSQL_PWD="$MYSQL_ROOT_PASSWORD" ha-mysql mysql -uroot appdb`（在已加载 `.env` 的 shell 中执行）

## 6. 设计要点与踩坑记录

1. **半同步插件加载**：`rpl_semi_sync_*` 不能写在 my.cnf（`mysqld --initialize` 阶段插件未加载会报 unknown variable 导致初始化失败）；用 `plugin-load-add` 加载 `semisync_master.so/semisync_slave.so`，实例起来后 `enable_semisync.sh` 通过 `SET PERSIST` 写入 `mysqld-auto.cnf`（重启仍生效，三节点都加载双插件，提升后无需重启即可当半同步主库）。
2. **复制状态解析**：`mysql -N -B -e "SHOW REPLICA STATUS\G"` 在 batch 模式会丢字段名，脚本统一用垂直格式函数 `mysql_v`。
3. **Keepalived**：`nopreempt` 会让降权后的 MASTER 不主动让位、或 BACKUP 不抢占（视版本），本方案所有节点不加 `nopreempt`：故障节点降权后其他节点立即抢占；旧主恢复后优先级回到 150 自动抢占回切（on_master 校验 relay 追平后才提升，安全）。
4. **防止切换脑裂/双写**：`on_master.sh` 先对除本机外的节点执行 `apply_topology.sh`（先 `super_read_only=ON` 只读围栏 + nginx 写上游指向新主），再提升本机；`watchdog.sh` 检测到本机持有 VIP 时不做“改回从库”的动作，避免与提升流程竞态产生双向复制。
5. **增量备份目录会被消费**：`--prepare --incremental-dir` 会改写增量目录，`pitr_restore.sh` 先把增量目录拷贝再 prepare；且已 prepare 的 base 才允许 `--incremental-dir`，最终再 `--prepare` 一次。
6. **mysql:8.0.35 (Oracle Linux) 镜像不含 mysqlbinlog**：PITR 回放使用宿主机 `/usr/bin/mysqlbinlog`（8.0.16 客户端）读取 `/data/ha/mysql/mysql-bin.*`，管道灌入隔离实例（`gtid_mode=ON`）。
7. **`limit_req` 只限写接口**：`map $uri $write_limit_key` 使 `/api/write` 按客户端 IP 限速 20r/s（burst 20），读请求 key 为空不限制，避免影响读扩展。

## 7. 实测结果

见 [REPORT.md](REPORT.md)。最终运行状态：129 为 MySQL 主库 + VIP 持有者，133/134 为从库，GTID 半同步正常（clients=2），灰度权重已回切 v1 100%，Prometheus/Grafana 正常。
