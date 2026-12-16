# headless-status

[![CI](https://github.com/PrietoPeral/headless-status/actions/workflows/ci.yml/badge.svg)](https://github.com/PrietoPeral/headless-status/actions/workflows/ci.yml)

Status at a glance for a headless Linux machine without installing a monitoring stack:

- **Console view:** a live dashboard on the machine's own screen (tty1) in place
  of a login prompt: temperatures, memory, disk, failed units, chosen services,
  CPU power with a sparkline, network, and who is logged in over SSH.
- **Web view:** a small read-only page for your phone on the home network: a
  one-line verdict ("All good", "Needs a look · media-sync stopped"), then the same
  rows as the console, with the last 96 seconds of history drawn in the console's
  four steps.

<img src="docs/web-light.jpg" alt="The web view on a phone in light mode (sample data)" width="280">&nbsp;&nbsp;<img src="docs/web-dark.jpg" alt="The web view on a phone in dark mode (sample data)" width="280">

*The web view on a phone in light and dark mode, following the phone's setting; rendered with sample data by `scripts/preview.py`.*

The console view, as drawn by CI on a GitHub runner (a virtual machine, so no
temperature sensors or power counters; on real hardware those rows fill in and
the power row gains a sparkline):

```
ci  up 0h 0m
2026-12-15 17:35:28
────────────────────────────────────────────────────────────────────────────────
HEALTH
THERMAL cpu —   hottest core —
MEM     ██░░░░░░░░░░░░░░░░░░  11%  932.9M / 7.7G   swap 0B
DISK    /dev/nvme0n1p1 58G/72G (81%)
UNITS   FAIL · 1 failed  (systemctl --failed)
SERVICE ACTIVE    ssh
        INACTIVE  no-such-unit

ACTIVITY
POWER   N/A · RAPL unreadable (not root, or no Intel/AMD RAPL)
CPU     ░░░░░░░░░░░░░░░░░░░░   3%  load 0.96 0.26 0.09  2 thr
NET     eth0 10.1.0.85  100 Gb/s   ↓1K/s ↑8K/s

SESSION
SSH     none

read-only console · admin over SSH
```

## Why this one

- **Nothing to install or patch.** The console view is bash; the web view is a
  single Python file using only the standard library. No packages, no
  JavaScript libraries, no database, no accounts.
- **Read-only by construction.** It reads `/proc` and `/sys`; nothing it serves
  can change the machine. The web view runs as a throwaway systemd user
  (`DynamicUser`) with a read-only filesystem and a syscall filter.
- **Built for the console it runs on.** The Linux console's Terminus fonts lack
  the eighth-height blocks most sparklines use, so the power graph uses the four
  levels those fonts do have. The frame redraws in place without flicker and
  adapts to the font's column count.
- **One look on two screens.** The web view reuses the console's row labels,
  segmented bars and stepped history, follows the phone's dark or light mode,
  and uses only fonts the phone already has.
- **No lock screen to time out.** The console view replaces the tty1 login
  rather than auto-logging anyone in, so there is no session to lock and nothing
  to type into. tty2–tty6 keep their logins.

## Requirements

A systemd-based distribution (developed on Debian 13). Console view: bash 5.
Web view: Python 3.10 or newer at `/usr/bin/python3`. CPU power needs Intel or
AMD RAPL counters; temperatures need the `coretemp`, `k10temp` or `zenpower`
driver. Missing sensors show as `—` rather than as a healthy zero.

## Install

```bash
git clone https://github.com/PrietoPeral/headless-status.git
cd headless-status
sudo ./install.sh            # both views; or: sudo ./install.sh web | console
```

The installer shows what it will change and waits for confirmation (`-y` skips
that), creates `/etc/headless-status.conf` on first run, enables the units and
ends by checking that they are running. Re-run it after `git pull` to update.

Remove everything with `sudo ./install.sh --uninstall`, which also gives tty1
its login prompt back.

## Configure

Edit `/etc/headless-status.conf`, then restart the units:

```bash
WATCH_UNITS="nginx docker"     # services to show in both views
TITLE="homelab"                # heading; empty means the hostname
WEB_BIND="0.0.0.0"             # or one address, e.g. "192.168.1.10"
WEB_PORT="8080"
INTERVAL="5"                   # console: seconds between frames
CONSOLE_FONT="Uni2-TerminusBold32x16"   # console font; empty leaves it alone
```

```bash
sudo systemctl restart headless-status-web headless-status-console
```

## Keep the web view on your LAN

The page has no login: anyone who can reach the port can read your machine's
load, memory, disk use and service names. Do not forward it through your router,
and restrict the port to your home network in the host firewall. With nftables,
inside your `input` chain:

```
ip saddr 192.168.1.0/24 tcp dport 8080 accept
```

Use your own subnet. A rule without `ip saddr` in a `table inet` also opens the
port on any globally routable IPv6 address the machine has.

## How it works

| | Console view | Web view |
|---|---|---|
| Source | `console/dashboard.sh` | `web/status_server.py`, `web/index.html` |
| Installed to | `/usr/local/bin/headless-status-console` | `/usr/local/lib/headless-status/` |
| Unit | `headless-status-console.service` (on tty1) | `headless-status-web.service` |
| Runs as | root, only to read RAPL `energy_uj` (mode 0400) | a dynamic, unprivileged user |
| Service state from | `systemctl is-active` | the unit's cgroup (no D-Bus, no root) |
| Endpoints | — | `/`, `/api/status` (JSON), `/healthz` |

`headless-status-console --once` prints a single frame and exits; piped, it is
plain text.

## Development

```bash
uv sync                          # dev tools: pytest, ruff, pre-commit
uv run pre-commit install
uv run pytest
uv run scripts/preview.py        # the web page with sample data, no Linux needed
```

CI runs the linters, shellcheck and tests, starts the web view and draws a
console frame on a real Linux runner, and scans the full history for secrets.

Written with AI coding agents (Claude Code and Codex). It started as the
dashboards of a home-server learning project and was made general for release.

## License

[MIT](LICENSE)
