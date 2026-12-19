#!/usr/bin/env python3
"""解析 nginx JSON access log：统计 [since, until) 窗口内 /api/ 请求的 5xx 率、P95 及各版本分布。
输出 key=value（供 bash eval）。
用法: log_analyze.py <access.log> <since_epoch_seconds> [until_epoch_seconds]
"""
import json
import sys

if len(sys.argv) < 3:
    print("usage: log_analyze.py <access.log> <since_epoch> [until_epoch]", file=sys.stderr)
    sys.exit(1)
log_path = sys.argv[1]
since = float(sys.argv[2])
until = float(sys.argv[3]) if len(sys.argv) > 3 and sys.argv[3] != "-" else None

total = err5xx = err4xx = 0
rts = []
ver = {}
status = {}
for line in open(log_path, errors="replace"):
    line = line.strip()
    if not line.startswith("{"):
        continue
    try:
        d = json.loads(line)
    except Exception:
        continue
    uri = d.get("uri") or ""
    if not uri.startswith("/api/"):
        continue
    try:
        m = float(d.get("msec", 0))
    except Exception:
        continue
    if m < since or (until is not None and m > until):
        continue
    total += 1
    st = int(d.get("status", 0))
    status[st] = status.get(st, 0) + 1
    rts.append(float(d.get("rt", 0)) * 1000.0)
    v = d.get("ver") or "-"
    vv = ver.setdefault(v, {"total": 0, "5xx": 0, "4xx": 0})
    vv["total"] += 1
    if st >= 500:
        err5xx += 1
        vv["5xx"] += 1
    elif st >= 400:
        err4xx += 1
        vv["4xx"] += 1

rts.sort()


def pct(p):
    if not rts:
        return 0.0
    idx = min(len(rts) - 1, int(round(p * (len(rts) - 1))))
    return round(rts[idx], 2)


err_rate = round(100.0 * err5xx / total, 2) if total else 0.0
kv = {
    "total": total,
    "err5xx": err5xx,
    "err4xx": err4xx,
    "err_rate": err_rate,
    "p95_ms": pct(0.95),
    "p99_ms": pct(0.99),
    "avg_ms": round(sum(rts) / len(rts), 2) if rts else 0.0,
    "v1_total": ver.get("v1", {}).get("total", 0),
    "v1_5xx": ver.get("v1", {}).get("5xx", 0),
    "v2_total": ver.get("v2", {}).get("total", 0),
    "v2_5xx": ver.get("v2", {}).get("5xx", 0),
}
print(" ".join("%s=%s" % (k, v) for k, v in kv.items()))
