#!/usr/bin/env python3
"""轮询 Prometheus 告警 API，新触发的 firing 告警写入钉钉通知日志（有 DINGTALK_WEBHOOK 时真实推送）。"""
import json
import os
import time
import urllib.request

PROM = os.environ.get("PROM_URL", "http://127.0.0.1:9090")
STATE = os.environ.get("ALERT_STATE", "/state/alert_state.json")
LOG = os.environ.get("DINGTALK_LOG", "/var/log/ha/dingtalk.log")
WEBHOOK = os.environ.get("DINGTALK_WEBHOOK", "")


def load_state():
    try:
        with open(STATE) as f:
            return json.load(f)
    except Exception:
        return {}


def save_state(st):
    try:
        with open(STATE, "w") as f:
            json.dump(st, f)
    except Exception:
        pass


def notify(title, text):
    ts = time.strftime("%F %T")
    line = "%s [DINGTALK%s] [Prometheus] [%s] %s\n" % (ts, "(webhook)" if WEBHOOK else "", title, text)
    try:
        with open(LOG, "a") as f:
            f.write(line)
    except Exception:
        pass
    print(line, end="", flush=True)
    if WEBHOOK:
        payload = json.dumps({"msgtype": "markdown", "markdown": {
            "title": title, "text": "### %s\n\n- 时间: %s\n- 内容: %s" % (title, ts, text)}}).encode()
        try:
            urllib.request.urlopen(urllib.request.Request(
                WEBHOOK, data=payload, headers={"Content-Type": "application/json"}), timeout=3).read()
        except Exception:
            pass


def main():
    prev = load_state()
    while True:
        cur = {}
        try:
            with urllib.request.urlopen(PROM + "/api/v1/alerts", timeout=4) as r:
                data = json.loads(r.read().decode())
            for al in data.get("data", {}).get("alerts", []):
                if al.get("state") != "firing":
                    continue
                key = "%s|%s" % (al.get("labels", {}).get("alertname"), al.get("labels", {}).get("instance", ""))
                cur[key] = True
                if key not in prev:
                    labels = al.get("labels", {})
                    ann = al.get("annotations", {})
                    notify(labels.get("alertname", "alert"),
                           "%s | instance=%s | %s" % (ann.get("summary", ""), labels.get("instance", "-"), ann.get("description", "")))
        except Exception:
            pass
        prev = cur
        save_state(prev)
        time.sleep(10)


if __name__ == "__main__":
    main()
