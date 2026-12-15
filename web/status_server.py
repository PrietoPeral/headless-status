#!/usr/bin/python3
"""Dependency-free, read-only status page for a headless Linux machine."""

from __future__ import annotations

import argparse
import json
import os
import re
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
PROC = Path("/proc")
SYSFS = Path("/sys")
SAMPLE_SECONDS = 2

# hwmon driver name -> labels of the whole-CPU sensor, most preferred first.
CPU_SENSORS = {
    "coretemp": ("Package id 0",),
    "k10temp": ("Tctl", "Tdie"),
    "zenpower": ("Tdie", "Tctl"),
}

UNIT_NAME = re.compile(r"^[A-Za-z0-9:_.@-]+$")


def cpu_times(proc: Path = PROC) -> tuple[int, int]:
    """Return (total, idle) jiffies from the aggregate line of /proc/stat."""
    fields = [int(v) for v in (proc / "stat").read_text().splitlines()[0].split()[1:9]]
    fields += [0] * (8 - len(fields))
    return sum(fields), fields[3] + fields[4]


def memory(proc: Path = PROC) -> tuple[int, int, int]:
    """Return (used bytes, total bytes, percent used) from /proc/meminfo."""
    values = {}
    for line in (proc / "meminfo").read_text().splitlines():
        key, value, *_ = line.replace(":", "").split()
        if key in {"MemTotal", "MemAvailable"}:
            values[key] = int(value) * 1024
    total = values.get("MemTotal", 0)
    used = max(0, total - values.get("MemAvailable", total))
    return used, total, round(used * 100 / total) if total else 0


def cpu_temperature(sysfs: Path = SYSFS) -> int | None:
    """Return the whole-CPU temperature in °C, or None if no known sensor exists."""
    for hwmon in sorted((sysfs / "class/hwmon").glob("hwmon*")):
        try:
            labels = CPU_SENSORS.get((hwmon / "name").read_text().strip())
            if not labels:
                continue
            found = {
                f.read_text().strip(): f.with_name(f.name.replace("_label", "_input"))
                for f in hwmon.glob("temp*_label")
            }
            for label in labels:
                if label in found:
                    return round(int(found[label].read_text()) / 1000)
        except (OSError, ValueError):
            continue
    return None


def default_interface(proc: Path = PROC, sysfs: Path = SYSFS) -> str | None:
    """Return the interface holding the IPv4 default route, else any non-loopback one."""
    try:
        for line in (proc / "net/route").read_text().splitlines()[1:]:
            fields = line.split()
            # Destination 0.0.0.0 with the RTF_UP flag set.
            if len(fields) > 3 and fields[1] == "00000000" and int(fields[3], 16) & 1:
                return fields[0]
    except (OSError, ValueError):
        pass
    for path in sorted((sysfs / "class/net").glob("*")):
        if path.name != "lo":
            return path.name
    return None


def net_bytes(interface: str | None, sysfs: Path = SYSFS) -> tuple[int, int]:
    """Return (rx, tx) byte counters, or zeros if the interface is gone."""
    if not interface:
        return 0, 0
    try:
        base = sysfs / "class/net" / interface / "statistics"
        return int((base / "rx_bytes").read_text()), int((base / "tx_bytes").read_text())
    except (OSError, ValueError):
        return 0, 0


def disk(path: str = "/") -> tuple[int, int, int]:
    """Return (used bytes, total bytes, percent used) of the filesystem holding path."""
    stat = os.statvfs(path)
    total = stat.f_blocks * stat.f_frsize
    used = (stat.f_blocks - stat.f_bavail) * stat.f_frsize
    return used, total, round(used * 100 / total) if total else 0


def unit_active(unit: str, sysfs: Path = SYSFS) -> bool:
    """True if a system unit has a live process, read from its cgroup (no D-Bus, no root)."""
    system_slice = sysfs / "fs/cgroup/system.slice"
    # Template instances live one level down, e.g. system-getty.slice/getty@tty2.service.
    for cgroup in (system_slice / unit, *system_slice.glob(f"*.slice/{unit}")):
        try:
            if (cgroup / "cgroup.procs").read_text().strip():
                return True
        except OSError:
            continue
    return False


def parse_units(text: str) -> list[str]:
    """Split a space- or comma-separated unit list; bare names get '.service'."""
    units = []
    for name in re.split(r"[\s,]+", text.strip()):
        if not name:
            continue
        if not UNIT_NAME.match(name):
            raise ValueError(f"not a systemd unit name: {name!r}")
        units.append(name if "." in name else f"{name}.service")
    return units


class Sampler:
    """Samples the machine every SAMPLE_SECONDS; rates need two readings."""

    def __init__(self, title: str, units: list[str]) -> None:
        self.title = title
        self.units = units
        self.lock = threading.Lock()
        self.data: dict[str, object] = {}
        self.interface = default_interface()
        self.previous_cpu = cpu_times()
        self.previous_net = net_bytes(self.interface)
        self.previous_time = time.monotonic()

    def run(self) -> None:
        while True:
            try:
                self.sample()
            except Exception as error:  # keep serving, but make the failure visible
                with self.lock:
                    self.data = {"error": type(error).__name__, "updated": int(time.time())}
            time.sleep(SAMPLE_SECONDS)

    def sample(self) -> None:
        now = time.monotonic()
        current_cpu = cpu_times()
        current_net = net_bytes(self.interface)
        elapsed = max(now - self.previous_time, 0.001)

        total_delta = current_cpu[0] - self.previous_cpu[0]
        idle_delta = current_cpu[1] - self.previous_cpu[1]
        cpu = round(max(0, total_delta - idle_delta) * 100 / total_delta) if total_delta > 0 else 0
        mem_used, mem_total, mem_percent = memory()
        disk_used, disk_total, disk_percent = disk()

        snapshot = {
            "title": self.title,
            "cpu_percent": cpu,
            "memory_used": mem_used,
            "memory_total": mem_total,
            "memory_percent": mem_percent,
            "disk_used": disk_used,
            "disk_total": disk_total,
            "disk_percent": disk_percent,
            "temperature": cpu_temperature(),
            "uptime": int(float((PROC / "uptime").read_text().split()[0])),
            "interface": self.interface,
            "rx_rate": max(0, round((current_net[0] - self.previous_net[0]) / elapsed)),
            "tx_rate": max(0, round((current_net[1] - self.previous_net[1]) / elapsed)),
            "services": [{"unit": u, "active": unit_active(u)} for u in self.units],
            "updated": int(time.time()),
        }
        with self.lock:
            self.data = snapshot
        self.previous_cpu = current_cpu
        self.previous_net = current_net
        self.previous_time = now

    def snapshot(self) -> bytes:
        with self.lock:
            return json.dumps(self.data, separators=(",", ":")).encode()


class StatusServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, address: tuple[str, int], sampler: Sampler, index: bytes) -> None:
        if ":" in address[0]:
            self.address_family = socket.AF_INET6
        self.sampler = sampler
        self.index = index
        super().__init__(address, Handler)


class Handler(BaseHTTPRequestHandler):
    server: StatusServer
    server_version = "headless-status"
    sys_version = ""

    def send(self, status: int, body: bytes, content_type: str) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; "
            "connect-src 'self'; frame-ancestors 'none'",
        )
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        path = self.path.split("?", 1)[0]
        if path == "/":
            self.send(200, self.server.index, "text/html; charset=utf-8")
        elif path == "/api/status":
            self.send(200, self.server.sampler.snapshot(), "application/json")
        elif path == "/healthz":
            self.send(200, b"ok\n", "text/plain; charset=utf-8")
        else:
            self.send(404, b"not found\n", "text/plain; charset=utf-8")

    def log_message(self, fmt: str, *args: object) -> None:
        print(f"{self.client_address[0]} {fmt % args}", flush=True)


def main(argv: list[str] | None = None) -> None:
    env = os.environ.get
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bind", default=env("WEB_BIND") or "0.0.0.0")
    parser.add_argument("--port", type=int, default=int(env("WEB_PORT") or 8080))
    parser.add_argument(
        "--units",
        default=env("WATCH_UNITS", ""),
        help="systemd units to show, space- or comma-separated",
    )
    parser.add_argument("--title", default=env("TITLE") or socket.gethostname())
    args = parser.parse_args(argv)

    try:
        units = parse_units(args.units)
    except ValueError as error:
        sys.exit(f"headless-status: {error}")

    sampler = Sampler(args.title, units)
    sampler.sample()
    threading.Thread(target=sampler.run, daemon=True).start()
    server = StatusServer((args.bind, args.port), sampler, (HERE / "index.html").read_bytes())
    print(f"headless-status web listening on {args.bind}:{args.port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
