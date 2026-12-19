#!/usr/bin/env python3
"""HTTP 压测/流量发生器（标准库）。--rate 为总 RPS 限速，0 表示不限速。"""
import argparse
import json
import random
import threading
import time
import urllib.error
import urllib.request
from collections import Counter

ap = argparse.ArgumentParser()
ap.add_argument("--url", default="http://192.168.146.200:8080")
ap.add_argument("--mode", choices=["read", "write", "mixed"], default="read")
ap.add_argument("--threads", type=int, default=10)
ap.add_argument("--rate", type=float, default=0, help="total requests per second, 0 = unlimited")
ap.add_argument("--duration", type=float, default=10)
ap.add_argument("--timeout", type=float, default=3)
a = ap.parse_args()

lock = threading.Lock()
lat_all, status_all, ver_all, ops_all = [], Counter(), Counter(), Counter()
start = time.time()
end = start + a.duration
seq = [0]
opener = urllib.request.build_opener()


def next_slot():
    if a.rate <= 0:
        return 0.0
    with lock:
        t = start + seq[0] / a.rate
        seq[0] += 1
    return t


def worker():
    lat, st, ver, ops = [], Counter(), Counter(), Counter()
    while time.time() < end:
        t = next_slot()
        if t:
            d = t - time.time()
            if d > 0:
                time.sleep(d)
            if time.time() >= end:
                break
        r = random.random()
        if a.mode == "read" or (a.mode == "mixed" and r < 0.8):
            path, op = "/api/read", "read"
        else:
            path, op = "/api/write?name=lg_%d" % random.randint(1, 100000), "write"
        t0 = time.time()
        try:
            req = urllib.request.Request(a.url + path, headers={"User-Agent": "ha-loadgen"})
            with opener.open(req, timeout=a.timeout) as resp:
                resp.read()
                code = resp.status
                v = resp.headers.get("X-App-Version", "-")
        except urllib.error.HTTPError as e:
            code = e.code
            v = e.headers.get("X-App-Version", "-") if e.headers else "-"
            try:
                e.read()
            except Exception:
                pass
        except Exception:
            code, v = 0, "-"
        lat.append((time.time() - t0) * 1000)
        st[code] += 1
        ver[v] += 1
        ops[op] += 1
    with lock:
        lat_all.extend(lat)
        status_all.update(st)
        ver_all.update(ver)
        ops_all.update(ops)


ts = [threading.Thread(target=worker, daemon=True) for _ in range(a.threads)]
for t in ts:
    t.start()
for t in ts:
    t.join()
elapsed = max(time.time() - start, 0.001)
lat_all.sort()


def pct(p):
    if not lat_all:
        return 0.0
    return round(lat_all[min(len(lat_all) - 1, int(round(p * (len(lat_all) - 1))))], 2)


result = {
    "total": len(lat_all),
    "rps": round(len(lat_all) / elapsed, 1),
    "status": {str(k): v for k, v in sorted(status_all.items())},
    "version": dict(ver_all),
    "ops": dict(ops_all),
    "avg_ms": round(sum(lat_all) / len(lat_all), 2) if lat_all else 0,
    "p50_ms": pct(0.50),
    "p95_ms": pct(0.95),
    "p99_ms": pct(0.99),
}
print(json.dumps(result, ensure_ascii=False))
