#!/usr/bin/env python3
"""HA Web demo app (stdlib http.server + PyMySQL).

Env:
  APP_VERSION  v1 / v2
  VIP          192.168.146.200   (应用只连 VIP)
  WRITE_PORT   3307 (nginx stream -> master)
  READ_PORT    3308 (nginx stream -> replicas)
  BUG_FILE     /tmp/bug_rate     (v2 故障注入：文件内为 0~1 的失败概率)
"""
import json
import os
import random
import socket
import sys
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pymysql

VERSION = os.environ.get("APP_VERSION", "v1")
VIP = os.environ.get("VIP", "192.168.146.200")
WRITE_PORT = int(os.environ.get("WRITE_PORT", "3307"))
READ_PORT = int(os.environ.get("READ_PORT", "3308"))
DB_USER = os.environ.get("DB_USER", "app")
DB_PASS = os.environ.get("DB_PASS", "CHANGE_ME_APP_PASSWORD")
DB_NAME = os.environ.get("DB_NAME", "appdb")
NODE = os.environ.get("NODE_NAME", socket.gethostname())
BUG_FILE = os.environ.get("BUG_FILE", "/tmp/bug_rate")
PORT = int(sys.argv[1]) if len(sys.argv) > 1 else int(os.environ.get("APP_PORT", "8001"))


def connect(port):
    return pymysql.connect(
        host=VIP, port=port, user=DB_USER, password=DB_PASS, database=DB_NAME,
        charset="utf8mb4", connect_timeout=2, read_timeout=4, write_timeout=4,
        autocommit=True, cursorclass=pymysql.cursors.DictCursor,
    )


def query(port, sql, args=None):
    conn = connect(port)
    try:
        with conn.cursor() as cur:
            cur.execute(sql, args)
            return cur.fetchall()
    finally:
        conn.close()


def insert(port, sql, args):
    conn = connect(port)
    try:
        with conn.cursor() as cur:
            cur.execute(sql, args)
            last_id = cur.lastrowid
            cur.execute("SELECT @@server_id AS server_id, @@hostname AS host, @@read_only AS read_only")
            meta = cur.fetchone()
            meta["insert_id"] = last_id
            return meta
    finally:
        conn.close()


def bug_rate():
    try:
        with open(BUG_FILE) as f:
            return float(f.read().strip() or 0)
    except Exception:
        return 0.0


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "ha-app/" + VERSION
    sys_version = ""

    def log_message(self, fmt, *args):
        print("%s %s %s" % (time.strftime("%Y-%m-%dT%H:%M:%S"), NODE, fmt % args), flush=True)

    def _send(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-App-Version", VERSION)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)
        try:
            if path == "/healthz":
                return self._send(200, {"status": "ok", "version": VERSION})
            if path == "/":
                return self._send(200, {"app": "ha-web-demo", "version": VERSION, "node": NODE, "vip": VIP})
            rate = bug_rate()
            if rate > 0 and random.random() < rate:
                return self._send(500, {"error": "simulated bug in %s" % VERSION, "version": VERSION, "node": NODE})
            if path == "/api/read":
                conn = connect(READ_PORT)  # 单连接内完成两次查询，确保读负载均衡可观测
                try:
                    with conn.cursor() as cur:
                        cur.execute("SELECT COUNT(*) AS cnt, COALESCE(MAX(id),0) AS max_id FROM items")
                        data = cur.fetchone()
                        cur.execute("SELECT @@server_id AS server_id, @@hostname AS host, @@read_only AS read_only")
                        meta = cur.fetchone()
                finally:
                    conn.close()
                return self._send(200, {"version": VERSION, "app_node": NODE, "op": "read",
                                        "db": meta, "data": data, "via_port": READ_PORT})
            if path == "/api/items":
                rows = query(READ_PORT, "SELECT id, name, version, node, created_at FROM items ORDER BY id DESC LIMIT 20")
                for r in rows:
                    r["created_at"] = str(r["created_at"])
                return self._send(200, {"version": VERSION, "app_node": NODE, "op": "items", "rows": rows})
            if path == "/api/write":
                name = (qs.get("name") or ["item"])[0][:48]
                meta = insert(WRITE_PORT, "INSERT INTO items(name, version, node) VALUES(%s,%s,%s)", (name, VERSION, NODE))
                return self._send(200, {"version": VERSION, "app_node": NODE, "op": "write", "db": meta})
            return self._send(404, {"error": "not found", "path": path})
        except pymysql.MySQLError as e:
            return self._send(503, {"error": "db error: %s" % str(e)[:160], "version": VERSION})
        except Exception as e:  # noqa
            return self._send(500, {"error": str(e)[:160], "version": VERSION})

    def do_POST(self):
        return self.do_GET()


if __name__ == "__main__":
    srv = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print("ha-app %s listening on :%d (vip=%s write=%d read=%d)" % (VERSION, PORT, VIP, WRITE_PORT, READ_PORT), flush=True)
    srv.serve_forever()
