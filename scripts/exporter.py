#!/usr/bin/env python3
"""极简 metrics exporter：将 inspect.sh 生成的 Prometheus 文本指标通过 :9104/metrics 暴露。"""
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

METRICS_FILE = os.environ.get("METRICS_FILE", "/metrics/ha_metrics.prom")
PORT = int(os.environ.get("EXPORTER_PORT", "9104"))


class H(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def do_GET(self):
        if self.path.startswith("/metrics"):
            try:
                with open(METRICS_FILE, "rb") as f:
                    body = f.read()
            except Exception:
                body = b""
            body += b"\nha_exporter_up 1\n"
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path.startswith("/healthz"):
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"ok")
        else:
            self.send_response(404)
            self.end_headers()


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", PORT), H).serve_forever()
