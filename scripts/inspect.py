#!/usr/bin/env python3
"""巡检脚本（含 Prometheus 指标导出）。
  inspect.sh --metrics-only  仅刷新 /opt/ha-web/metrics/ha_metrics.prom（由 ha-inspect.service 每 10s 调用）
  inspect.sh --loop          常驻循环执行 --metrics-only
  inspect.sh --local         输出本节点巡检报告（人类可读）并刷新指标
  inspect.sh --all           通过 ssh 汇总三节点巡检报告
"""
import json
import os
import subprocess
import time
import urllib.request

HA_DIR = "/opt/ha-web"
# 口令来自 /opt/ha-web/.env（已 gitignore，不入库），仓库只保留占位符
try:
    with open(HA_DIR + "/.env") as _f:
        for _line in _f:
            _line = _line.strip()
            if _line and not _line.startswith("#") and "=" in _line:
                _k, _v = _line.split("=", 1)
                os.environ.setdefault(_k.strip(), _v.strip())
except Exception:
    pass
MYSQL_ROOT_PASS = os.environ.get("MYSQL_ROOT_PASSWORD", "CHANGE_ME_MYSQL_ROOT_PASSWORD")
STATE_DIR = HA_DIR + "/state"
METRICS_DIR = HA_DIR + "/metrics"
LOG_DIR = "/var/log/ha"
VIP = "192.168.146.200"
VIP_IF = "ens33"
ALL_NODES = ["192.168.146.129", "192.168.146.133", "192.168.146.134"]
MYSQL_CONT = "ha-mysql"
NGINX_CONT = "ha-nginx"
SSH_OPTS = ["-i", "/root/.ssh/id_rsa_ha", "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null", "-o", "ConnectTimeout=3",
            "-o", "BatchMode=yes", "-o", "LogLevel=ERROR"]


def run(cmd, timeout=5):
    try:
        p = subprocess.run(cmd, shell=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=timeout)
        return p.returncode, p.stdout.strip()
    except Exception:
        return 1, ""


def read_file(path, default=""):
    try:
        with open(path) as f:
            return f.read().strip()
    except Exception:
        return default


def docker_running(name):
    rc, out = run("docker inspect -f '{{.State.Running}}' %s 2>/dev/null" % name)
    return rc == 0 and out == "true"


def mysql_up():
    if not docker_running(MYSQL_CONT):
        return False
    rc, _ = run("docker exec -e MYSQL_PWD=%s %s mysqladmin -uroot --connect-timeout=2 ping >/dev/null 2>&1" % (MYSQL_ROOT_PASS, MYSQL_CONT))
    return rc == 0


def mysql_q(sql):
    rc, out = run("docker exec -i -e MYSQL_PWD=%s %s mysql -uroot -N -B --connect-timeout=3 -e \"%s\" 2>/dev/null"
                  % (MYSQL_ROOT_PASS, MYSQL_CONT, sql.replace('"', '\\"')), timeout=6)
    return out if rc == 0 else ""


def mysql_v(sql):
    rc, out = run("docker exec -i -e MYSQL_PWD=%s %s mysql -uroot --connect-timeout=3 -e \"%s\" 2>/dev/null"
                  % (MYSQL_ROOT_PASS, MYSQL_CONT, sql.replace('"', '\\"')), timeout=6)
    return out if rc == 0 else ""


def http_ok(url):
    try:
        with urllib.request.urlopen(url, timeout=1) as r:
            return r.status == 200
    except Exception:
        return False


def collect():
    self_ip = read_file(STATE_DIR + "/node_ip")
    topo = {}
    for line in read_file(STATE_DIR + "/topology.env").splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            topo[k] = v.strip().strip("'\"")
    master_ip = topo.get("MASTER_IP", "")
    disk_pct = 0
    rc, out = run("df -P / | awk 'NR==2{gsub(\"%\",\"\",$5); print $5}'")
    if rc == 0 and out.isdigit():
        disk_pct = int(out)
    load1 = float(read_file("/proc/loadavg", "0 0").split()[0])
    mem_avail = 0
    for line in read_file("/proc/meminfo").splitlines():
        if line.startswith("MemAvailable:"):
            mem_avail = int(int(line.split()[1]) / 1024)
    vip_on = 1 if run("ip -o addr show %s | grep -q ' %s/'" % (VIP_IF, VIP))[0] == 0 else 0
    nginx_up = 1 if (docker_running(NGINX_CONT) and http_ok("http://127.0.0.1:8080/healthz")) else 0
    app1_up = 1 if http_ok("http://127.0.0.1:8001/healthz") else 0
    app2_up = 1 if http_ok("http://127.0.0.1:8002/healthz") else 0
    is_master = 1 if (self_ip and master_ip == self_ip) else 0

    m = {
        "up": 0, "read_only": -1, "threads": 0, "semi_m": 0, "semi_s": 0, "semi_clients": 0,
        "lag": -1, "io": 0, "sql": 0, "src_host": "", "sql_state": "", "gtid": "", "err": "",
    }
    if mysql_up():
        m["up"] = 1
        ro = mysql_q("SELECT @@read_only")
        m["read_only"] = int(ro) if ro.isdigit() else -1
        out = mysql_q("SHOW GLOBAL STATUS LIKE 'Threads_connected'")
        m["threads"] = int(out.split()[-1]) if out else 0
        out = mysql_q("SHOW GLOBAL STATUS LIKE 'Rpl_semi_sync_master_status'")
        m["semi_m"] = 1 if out.endswith("ON") else 0
        out = mysql_q("SHOW GLOBAL STATUS LIKE 'Rpl_semi_sync_slave_status'")
        m["semi_s"] = 1 if out.endswith("ON") else 0
        out = mysql_q("SHOW GLOBAL STATUS LIKE 'Rpl_semi_sync_master_clients'")
        m["semi_clients"] = int(out.split()[-1]) if out else 0
        st = mysql_v("SHOW REPLICA STATUS\\G")
        for line in st.splitlines():
            line = line.strip()
            if line.startswith("Replica_IO_Running:"):
                m["io"] = 1 if line.split(":", 1)[1].strip() == "Yes" else 0
            elif line.startswith("Replica_SQL_Running:"):
                m["sql"] = 1 if line.split(":", 1)[1].strip() == "Yes" else 0
            elif line.startswith("Seconds_Behind_Source:"):
                v = line.split(":", 1)[1].strip()
                m["lag"] = int(v) if v.isdigit() else -1
            elif line.startswith("Source_Host:"):
                m["src_host"] = line.split(":", 1)[1].strip()
            elif line.startswith("Replica_SQL_Running_State:"):
                m["sql_state"] = line.split(":", 1)[1].strip()
            elif line.startswith("Last_IO_Error:"):
                m["err"] = line.split(":", 1)[1].strip()
        m["gtid"] = mysql_q("SELECT @@gtid_executed")[:90]

    metrics = {
        "ha_mysql_up": m["up"],
        "ha_mysql_read_only": m["read_only"],
        "ha_is_master": is_master,
        "ha_vip_on_node": vip_on,
        "ha_nginx_up": nginx_up,
        "ha_app_v1_up": app1_up,
        "ha_app_v2_up": app2_up,
        "ha_threads_connected": m["threads"],
        "ha_replication_io_running": m["io"],
        "ha_replication_sql_running": m["sql"],
        "ha_replication_lag_seconds": m["lag"],
        "ha_semi_sync_master_status": m["semi_m"],
        "ha_semi_sync_slave_status": m["semi_s"],
        "ha_semi_sync_master_clients": m["semi_clients"],
        "ha_disk_used_percent": disk_pct,
        "ha_load1": load1,
        "ha_mem_available_mb": mem_avail,
        "ha_collect_timestamp_seconds": int(time.time()),
    }
    os.makedirs(METRICS_DIR, exist_ok=True)
    tmp = METRICS_DIR + "/ha_metrics.prom.tmp"
    with open(tmp, "w") as f:
        for k, v in metrics.items():
            f.write("%s %s\n" % (k, v))
    os.replace(tmp, METRICS_DIR + "/ha_metrics.prom")
    return self_ip, master_ip, topo, m, metrics


def local_report():
    self_ip, master_ip, topo, m, mt = collect()
    role = "MASTER" if self_ip == master_ip else "REPLICA"
    alerts = []
    if mt["ha_mysql_up"] == 0:
        alerts.append("mysqld 不可用")
    else:
        if role == "MASTER":
            if mt["ha_semi_sync_master_status"] == 0:
                alerts.append("半同步复制退化为异步 (Rpl_semi_sync_master_status=OFF)")
            if mt["ha_semi_sync_master_clients"] < 2:
                alerts.append("半同步从库数 %d < 2" % mt["ha_semi_sync_master_clients"])
            if mt["ha_mysql_read_only"] == 1:
                alerts.append("主库 read_only=1")
        else:
            if mt["ha_replication_io_running"] == 0 or mt["ha_replication_sql_running"] == 0:
                alerts.append("复制线程异常 io=%d sql=%d" % (mt["ha_replication_io_running"], mt["ha_replication_sql_running"]))
            if mt["ha_replication_lag_seconds"] > 10:
                alerts.append("主从延迟 %ss" % mt["ha_replication_lag_seconds"])
            if m["src_host"] and m["src_host"] != master_ip:
                alerts.append("复制源 %s != 当前主库 %s" % (m["src_host"], master_ip))
    if mt["ha_disk_used_percent"] > 85:
        alerts.append("磁盘使用率 %d%% > 85%%" % mt["ha_disk_used_percent"])
    if mt["ha_nginx_up"] == 0:
        alerts.append("nginx 网关不可用")
    if mt["ha_app_v1_up"] == 0 or mt["ha_app_v2_up"] == 0:
        alerts.append("应用进程异常 v1=%d v2=%d" % (mt["ha_app_v1_up"], mt["ha_app_v2_up"]))

    lines = []
    lines.append("========== [%s] %s 巡检报告 %s ==========" % (self_ip, role, time.strftime("%F %T")))
    lines.append("拓扑: master=%s (updated %s)  VIP=%s on_this_node=%s" % (master_ip, topo.get("UPDATED_AT", "-"), VIP, "YES" if mt["ha_vip_on_node"] else "no"))
    lines.append("MySQL: up=%d read_only=%d threads_connected=%d" % (mt["ha_mysql_up"], mt["ha_mysql_read_only"], mt["ha_threads_connected"]))
    lines.append("半同步: master_status=%s clients=%d slave_status=%s" % ("ON" if mt["ha_semi_sync_master_status"] else "OFF", mt["ha_semi_sync_master_clients"], "ON" if mt["ha_semi_sync_slave_status"] else "OFF"))
    lines.append("复制: io=%s sql=%s lag=%ss source=%s state=%s" % ("Yes" if mt["ha_replication_io_running"] else "No", "Yes" if mt["ha_replication_sql_running"] else "No", mt["ha_replication_lag_seconds"], m["src_host"] or "-", m["sql_state"][:60] or "-"))
    lines.append("资源: disk=%d%% load1=%.2f mem_available=%dMB nginx=%d app_v1=%d app_v2=%d" % (mt["ha_disk_used_percent"], mt["ha_load1"], mt["ha_mem_available_mb"], mt["ha_nginx_up"], mt["ha_app_v1_up"], mt["ha_app_v2_up"]))
    if m["err"]:
        lines.append("last_err: %s" % m["err"])
    if alerts:
        lines.append("ALERTS: " + "; ".join(alerts))
        with open(LOG_DIR + "/inspect_alerts.log", "a") as f:
            f.write("%s [%s] %s\n" % (time.strftime("%F %T"), self_ip, "; ".join(alerts)))
    else:
        lines.append("ALERTS: none")
    text = "\n".join(lines)
    print(text)
    try:
        with open(LOG_DIR + "/inspect.log", "a") as f:
            f.write(text + "\n")
    except Exception:
        pass


def main():
    import sys
    arg = sys.argv[1] if len(sys.argv) > 1 else "--local"
    if arg == "--metrics-only":
        collect()
    elif arg == "--loop":
        while True:
            try:
                collect()
            except Exception:
                pass
            time.sleep(10)
    elif arg == "--all":
        for ip in ALL_NODES:
            try:
                p = subprocess.run(["ssh"] + SSH_OPTS + ["root@" + ip, "/opt/ha-web/scripts/inspect.py --local"],
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=15)
                print(p.stdout.strip() or ("[%s] unreachable: %s" % (ip, p.stderr.strip())))
            except Exception as e:
                print("[%s] unreachable: %s" % (ip, e))
            print()
    else:
        local_report()


if __name__ == "__main__":
    main()
