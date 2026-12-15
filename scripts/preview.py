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
        "title": "bench",
        "cpu_percent": round(4 + 30 * wave),
        "memory_used": int(0.6 * GIB),
        "memory_total": int(3.7 * GIB),
        "memory_percent": 16,
        "disk_used": int(6.1 * GIB),
        "disk_total": int(288 * GIB),
        "disk_percent": 2,
        "temperature": round(41 + 8 * wave),
        "uptime": 4 * 86400 + 7 * 3600 + 12 * 60,
        "interface": "enp1s0",
        "rx_rate": int(1800 + 90000 * wave),
        "tx_rate": int(900 + 20000 * wave),
        "services": [
            {"unit": "ssh.service", "active": True},
            {"unit": "pihole-FTL.service", "active": True},
            {"unit": "backup.service", "active": False},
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
