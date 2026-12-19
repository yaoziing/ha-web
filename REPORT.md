# 项目跑通验收报告（实测数据）

测试时间：2026-12-19 14:17 ~ 15:05（Asia/Shanghai）
环境：VMware 虚拟机 3 台 CentOS 7.9（1 vCPU；129 内存 4G 且原有 Dify 栈未动，133/134 内存 1G）

## 1. 最终集群状态（`bash /opt/ha-web/scripts/status.sh`）

```
NODE        IP              VIP  ROLE    MYSQL SUPER_RO SEMI_MST SEMI_SLV  CLIENTS SOURCE          IO   SQL  LAG  REPL_STATE
node-129    192.168.146.129 YES  MASTER  1     0        ON       OFF       2       -               -    -    -    -
node-133    192.168.146.133 no   REPLICA 1     1        OFF      ON        0       192.168.146.129 Yes  Yes  0    Replica has read all relay log; waiting for mo
node-134    192.168.146.134 no   REPLICA 1     1        OFF      ON        0       192.168.146.129 Yes  Yes  0    Replica has read all relay log; waiting for mo
```

- 读写分离：`/api/write` 经 VIP:3307 落到 server_id=1（129，read_only=0）；`/api/read` 经 VIP:3308 在 server_id=2/3（133/134，read_only=1）之间轮询返回 `2 3 2 3 2 3`；直接在 3308 写入被 `super_read_only` 拒绝（ERROR 1290）。
- 半同步：主库 `Rpl_semi_sync_master_status=ON`、`Rpl_semi_sync_master_clients=2`，从库 `rpl_semi_sync_slave_enabled=ON`。

## 2. 灰度发布（健康版本 v2）

命令：`gray_release.sh --window 6 --rate 100 --threads 12`（每阶段 6s、限速 100rps、读写 8:2）

| 阶段 | 采样总数 | 5xx | 5xx率 | P95 | v1 请求 | v2 请求 | 结果 |
|---|---|---|---|---|---|---|---|
| v2=5% | 389 | 0 | 0.0% | 408ms | 369 | 20 | PASS |
| v2=20% | 368 | 0 | 0.0% | 388ms | 295 | 73 | PASS |
| v2=50% | 376 | 0 | 0.0% | 439ms | 189 | 187 | PASS |
| v2=100% | 156（首轮实测） | 0 | 0.0% | 409ms | 0 | 156 | PASS |

压测器汇总（首轮完整放量）：total=2213，status 200=2213，version v1=1516 / v2=697，rps≈58（1C 虚拟机 CPU 上限），avg=206ms、P95=402ms。
权重下发全部通过 `nginx -s reload` 热加载（三节点）。

## 3. 灰度异常自动回滚

注入 v2 故障：三节点 `docker exec ha-app-v2 sh -c 'echo 0.15 > /tmp/bug_rate'`（v2 以 15% 概率返回 500）

```
stage v2=5%  total=509 5xx=1  (rate=0.2%)  v1: n=484 5xx=0 | v2: n=25  5xx=1  -> PASS
stage v2=20% total=512 5xx=23 (rate=4.49%) v1: n=408 5xx=0 | v2: n=104 5xx=23 -> ALERT 超阈值(2.0%)
ROLLBACK -> v1 100% took 870ms；rollback_total=0.89s
```
- 影响面：仅 v2 灰度流量（20% 阶段），回切后流量 100% 回到 v1；`gray_v2_weight=0`；钉钉日志记录回滚原因。
- 手动回滚 `rollback.sh` 实测 749ms。

## 4. 限流（limit_req）

写接口洪水（30 线程、不限速、6s，单 IP）：
```
{"total": 13810, "status": {"200": 140, "429": 13670}, "rps": 2284.7}
```
放行数 = 20r/s × 6s + burst 20 = 140，其余全部 429；读接口不受影响（读请求 key 为空不计入限流）。

## 5. 主库故障切换（kill -9 mysqld）+ 自动恢复

命令：`failover_drill.sh`（后台 15rps 读写混合压测 → `docker kill -s KILL ha-mysql` → 观察 → 拉起旧主）
最终一次结果（`/var/log/ha/failover_drill_result.txt`）：

```
old_master      : 192.168.146.129
new_master      : 192.168.146.133
vip_drift_s     : 7.66
service_rto_s   : 11.97
old_master_rejoin: yes  (took 4.71s after docker start)
auto_failback   : yes  (VIP/topology back to 192.168.146.129 13.42s after old master restart)
recover_resp    : {"version":"v1","op":"write","db":{"server_id":2,"read_only":0,...}}   # 写入落到新主 133
loadgen         : total=1125, status {"200":1040,"503":76,"0":9}, ops {"read":881,"write":244}, P95=161ms, P99=3000ms
```

过程时间线（新主 133 日志）：
- T+0 kill -9 129 mysqld
- T+~3.3s keepalived `chk_mysqld` 连续 3 次失败 → 129 有效优先级 150→1
- T+7.7s 133 抢占成为 MASTER 并配置 VIP（`vip_drift_s=7.66`）
- T+~8.5s `on_master.sh`：校验 relay log 追平（`Replica has read all relay log`）→ 围栏 129/134（只读+改指向 133）→ 提升 133（read_only=0）→ 全集群刷新 nginx stream（3307→133，3308→129/134）
- T+11.97s 经 VIP 的写入成功返回 server_id=2（`service_rto_s=11.97`）
- 拉起 129 mysqld → watchdog 4.71s 内将其 rejoin 为 133 的从库（只读 + GTID 自动定位 + 半同步）
- 129 优先级恢复 150 → 自动抢占回切：`on_master.sh` 校验追平后围栏 133/134 → 提升 129 → 拓扑/复制恢复（13.42s）

压测视角：故障窗口内**读请求基本不受影响**（经 3308 走存活从库），失败集中在写路径（503=应用层 DB 错误；9 个 `0`=VIP 切换瞬间连接失败），故障期间无可避免的写入失败窗口约 12s。

## 6. 备份恢复（XtraBackup 8.0.35 + binlog PITR）

- 全备：`backup_full.sh` → 98M，耗时 5s（`full_20261219_143247` / 复测 `full_20261219_143810`）
- 增量：`backup_incr.sh` → 2.5M，耗时 3~4s（`incr_20261219_143814`，binlog 位点 mysql-bin.000007:197）
- 误删表演练：写入至 1124 行 → 记录目标时间 `2026-12-19 14:38:26` → `DROP TABLE appdb.items` → PITR

```
[1/6] copy full + prepare work dir -> /data/ha/restore/work_20261219_143847
      applied incremental incr_20261219_143814 (binlog pos -> mysql-bin.000007:197)
[2/6] start isolated restore instance ha-mysql-pitr on 127.0.0.1:3406
[3/6] replay binlog from mysql-bin.000007:197 until '2026-12-19 14:38:26'   (replay plan: 1 binlog file(s))
[4/6] restored appdb tables: [items ] items rows=1124 max_id=1124
      COUNT CHECK PASS (expected=1124)
[6/6] done. rows=1124 replay_time=11s
```
- 恢复实例（隔离端口 3406，不覆盖生产）数据与误删前一致（1124 行）；随后导出回灌主库，主库与两从库均 `1099/1124` 行一致（两次演练均校验通过；首轮仅全备+binlog 恢复 1099 行=预期，耗时 6s）。
- 说明：`--stop-datetime` 为半开区间（排除 >= 该秒的事件），若写入与误删发生在同一秒，用 `PITR_STOP_POS=<DROP 事件的 binlog 位点>` 精确截止（首轮已实测：`PITR_STOP_POS=5470` 恢复 1099 行 PASS）。

## 7. 监控与告警

- Prometheus targets：`192.168.146.{129,133,134}:9104` 全部 up；11 条告警规则加载成功（HaNodeDown / MysqlDown / SemiSyncDegraded / SemiSyncClientsLow / ReplicationLagHigh / ReplicationBroken / VipCountAbnormal / MasterCountAbnormal / NginxGatewayDown / DiskUsageHigh / ThreadsConnectedHigh）
- Grafana 10.4.1：数据源 `Prometheus(uid=prom)`、看板 `ha-web-overview`（11 个面板：VIP 持有节点、当前主库、半同步客户端/状态、复制 IO/SQL 线程、存活、主从延迟、连接数、磁盘、负载/内存、VIP/主库归属）
- `alert-watch` 轮询 firing 告警写入 `/var/log/ha/dingtalk.log`（无 webhook 时模拟）；演练期间规则实际触发过告警（如 MysqlDown / SemiSyncDegraded / ReplicationBroken），恢复后当前 firing 为空。
- 巡检：`inspect.py --all` 三节点均 `ALERTS: none`；`ha-inspect.service` 每 10s 刷新指标文件，`ha-exporter` 暴露 `/metrics`。

## 8. 对三台虚拟机所做的环境变更

| 节点 | 变更 |
|---|---|
| 129 | 安装 keepalived；**停止并禁用**原生 mysqld（释放 ~400MB 与 3306 端口，数据目录未删）；部署 /opt/ha-web 栈；复用本机原生 percona-xtrabackup 8.0.35 与 mysqlbinlog 做备份恢复；Dify 栈保持原样运行 |
| 133 | 安装 keepalived、python3；停止并禁用原生 mysqld、httpd |
| 134 | 新增 docker-ce 26.1.4（aliyun 源）+ 配置加速镜像；安装 keepalived、python3；停止并禁用原生 mysqld、php74-php-fpm |
| 三节点 | root SSH 免密（/root/.ssh/id_rsa_ha）；`/opt/ha-web`（root 所有，脚本 755）；`/data/ha/{mysql,backup,prometheus,grafana,restore}`；systemd 单元 `ha-watchdog`、`ha-inspect`、`keepalived` 均 enable |

## 9. 已知限制 / 说明

- 1C 虚拟机 + 129 上同时跑 Dify 栈：应用单请求 ~60ms，压测下 P95 约 400ms；133/134 剩余可用内存约 230MB，已通过 `mem_limit` + MySQL 精简参数控制。
- 自动回切（failback）是本方案的设计选择（无 nopreempt + on_master 校验 relay 追平 + 先围栏后提升），演练已证实安全无重复键；若生产希望“旧主恢复后不自动回切”，可将原主 keepalived 优先级降为最低或加 nopreempt 并手工执行切换。
- 无真实钉钉 webhook：配置 `DINGTALK_WEBHOOK` 环境变量即可切换为真实推送；当前通知内容记录在 `/var/log/ha/dingtalk.log`。
- 备份脚本假定在 129 执行（xtrabackup 安装位置）；若主库切换后需备份，可在新主部署同版本 xtrabackup 或临时切回。
- 原有 Dify（129 的 docker-* 容器）与 lab 遗留容器/数据未做清理；仅停用了与 3306/资源冲突的原生服务。

## 10. 关键日志文件位置（129）

`/var/log/ha/`：`gray.log`（灰度阶段统计与回滚耗时）、`failover.log`、`failover_drill_result.txt`、`on_master.log`、`keepalived_notify.log`、`watchdog.log`、`topology.log`、`dingtalk.log`、`backup.log`、`pitr.log`、`inspect.log`、`inspect_alerts.log`、`loadgen_gray.log`、`loadgen_failover.log`；nginx JSON access log：`/opt/ha-web/logs/nginx/access.log`。
