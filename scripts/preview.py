"""Serve web/index.html with moving sample data, to work on the page without Linux.

uv run scripts/preview.py      then open http://127.0.0.1:8765/
"""

import json
import math
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

INDEX = (Path(__file__).resolve().parent.parent / "web/index.html").read_bytes()
GIB = 1024**3


def sample() -> dict:
    t = time.time()
    wave = (math.sin(t / 7) + 1) / 2
    return {
        "title": "homelab",
        "cpu_percent": round(4 + 30 * wave),
        "memory_used": int(2.4 * GIB),
        "memory_total": int(8 * GIB),
        "memory_percent": 30,
        "disk_used": int(186 * GIB),
        "disk_total": int(512 * GIB),
        "disk_percent": 36,
        "temperature": round(41 + 8 * wave),
        "uptime": 12 * 86400 + 3 * 3600 + 40 * 60,
        "interface": "eth0",
        "rx_rate": int(1800 + 90000 * wave),
        "tx_rate": int(900 + 20000 * wave),
        "services": [
            {"unit": "nginx.service", "active": True},
            {"unit": "docker.service", "active": True},
            {"unit": "media-sync.service", "active": False},
        ],
        "updated": int(t),
    }


class Handler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        if self.path.startswith("/api/status"):
            body, kind = json.dumps(sample()).encode(), "application/json"
        else:
            body, kind = INDEX, "text/html; charset=utf-8"
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args: object) -> None:
        pass


if __name__ == "__main__":
    print("sample data at http://127.0.0.1:8765/")
    HTTPServer(("127.0.0.1", 8765), Handler).serve_forever()
