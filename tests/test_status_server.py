import json
import threading
import urllib.error
import urllib.request
from pathlib import Path

import pytest
import status_server as ss


def write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)


def test_cpu_times_sums_first_eight_fields(tmp_path):
    write(tmp_path / "stat", "cpu  10 1 5 100 4 2 3 1 0 0\ncpu0 1 1 1 1 1 1 1 1 0 0\n")
    assert ss.cpu_times(tmp_path) == (126, 104)


def test_cpu_times_pads_short_lines(tmp_path):
    write(tmp_path / "stat", "cpu  10 1 5 100\n")
    assert ss.cpu_times(tmp_path) == (116, 100)


def test_memory_uses_memavailable(tmp_path):
    write(tmp_path / "meminfo", "MemTotal: 1000 kB\nMemFree: 100 kB\nMemAvailable: 250 kB\n")
    assert ss.memory(tmp_path) == (750 * 1024, 1000 * 1024, 75)


def test_memory_without_total_is_zero(tmp_path):
    write(tmp_path / "meminfo", "MemFree: 100 kB\n")
    assert ss.memory(tmp_path) == (0, 0, 0)


def hwmon(root: Path, index: int, name: str, sensors: dict[str, int]) -> None:
    base = root / "class/hwmon" / f"hwmon{index}"
    write(base / "name", f"{name}\n")
    for i, (label, millideg) in enumerate(sensors.items(), start=1):
        write(base / f"temp{i}_label", f"{label}\n")
        write(base / f"temp{i}_input", f"{millideg}\n")


def test_temperature_intel_package(tmp_path):
    hwmon(tmp_path, 0, "acpitz", {"x": 99000})
    hwmon(tmp_path, 1, "coretemp", {"Core 0": 50000, "Package id 0": 47600})
    assert ss.cpu_temperature(tmp_path) == 48


def test_temperature_amd_prefers_tctl(tmp_path):
    hwmon(tmp_path, 0, "k10temp", {"Tdie": 40000, "Tctl": 52000})
    assert ss.cpu_temperature(tmp_path) == 52


def test_temperature_unknown_sensor_is_none(tmp_path):
    hwmon(tmp_path, 0, "nvme", {"Composite": 35000})
    assert ss.cpu_temperature(tmp_path) is None


ROUTE_HEADER = "Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\n"


def test_default_interface_from_route(tmp_path):
    write(
        tmp_path / "proc/net/route",
        ROUTE_HEADER + "eth1\t0000A8C0\t00000000\t0001\t0\t0\t0\t00FFFFFF\n"
        "eth0\t00000000\t0100A8C0\t0003\t0\t0\t0\t00000000\n",
    )
    assert ss.default_interface(tmp_path / "proc", tmp_path / "sys") == "eth0"


def test_default_interface_falls_back_to_non_loopback(tmp_path):
    write(tmp_path / "proc/net/route", ROUTE_HEADER)
    (tmp_path / "sys/class/net/lo").mkdir(parents=True)
    (tmp_path / "sys/class/net/wlan0").mkdir(parents=True)
    assert ss.default_interface(tmp_path / "proc", tmp_path / "sys") == "wlan0"


def test_net_bytes_reads_counters_and_tolerates_absence(tmp_path):
    write(tmp_path / "class/net/eth0/statistics/rx_bytes", "123\n")
    write(tmp_path / "class/net/eth0/statistics/tx_bytes", "456\n")
    assert ss.net_bytes("eth0", tmp_path) == (123, 456)
    assert ss.net_bytes("gone0", tmp_path) == (0, 0)
    assert ss.net_bytes(None, tmp_path) == (0, 0)


def test_unit_active_direct_and_template(tmp_path):
    cg = tmp_path / "fs/cgroup/system.slice"
    write(cg / "ssh.service/cgroup.procs", "812\n")
    write(cg / "stopped.service/cgroup.procs", "")
    write(cg / "system-getty.slice/getty@tty2.service/cgroup.procs", "900\n")
    assert ss.unit_active("ssh.service", tmp_path)
    assert ss.unit_active("getty@tty2.service", tmp_path)
    assert not ss.unit_active("stopped.service", tmp_path)
    assert not ss.unit_active("missing.service", tmp_path)


def test_parse_units():
    assert ss.parse_units(" ssh, pihole-FTL  getty@tty2.service ,") == [
        "ssh.service",
        "pihole-FTL.service",
        "getty@tty2.service",
    ]
    assert ss.parse_units("") == []


@pytest.mark.parametrize("bad", ["../etc", "a*b", "x;y", "[ab]"])
def test_parse_units_rejects_non_unit_names(bad):
    with pytest.raises(ValueError):
        ss.parse_units(bad)


class StubSampler:
    def snapshot(self) -> bytes:
        return b'{"title":"stub"}'


@pytest.fixture
def server():
    srv = ss.StatusServer(("127.0.0.1", 0), StubSampler(), b"<html>index</html>")
    thread = threading.Thread(target=srv.serve_forever, daemon=True)
    thread.start()
    yield f"http://127.0.0.1:{srv.server_address[1]}"
    srv.shutdown()
    srv.server_close()


def get(url: str):
    with urllib.request.urlopen(url, timeout=5) as response:
        return response.status, response.headers, response.read()


def test_http_routes(server):
    status, headers, body = get(server + "/")
    assert (status, body) == (200, b"<html>index</html>")
    assert "frame-ancestors 'none'" in headers["Content-Security-Policy"]
    assert headers["Cache-Control"] == "no-store"

    status, headers, body = get(server + "/api/status?t=1")
    assert headers["Content-Type"] == "application/json"
    assert json.loads(body) == {"title": "stub"}

    assert get(server + "/healthz")[2] == b"ok\n"

    with pytest.raises(urllib.error.HTTPError) as error:
        get(server + "/etc/passwd")
    assert error.value.code == 404


@pytest.mark.skipif(not Path("/proc/stat").exists(), reason="needs Linux /proc")
def test_sampler_on_this_machine():
    sampler = ss.Sampler("test", ["no-such-unit.service"])
    sampler.sample()
    data = json.loads(sampler.snapshot())
    assert data["title"] == "test"
    assert 0 <= data["cpu_percent"] <= 100
    assert data["memory_total"] > 0
    assert data["services"] == [{"unit": "no-such-unit.service", "active": False}]
