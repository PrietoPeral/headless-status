#!/bin/bash
# Install, update or remove headless-status. Idempotent; pauses before changing
# anything unless -y is given, and ends by reading back what it changed.
#
#   sudo ./install.sh [-y] [web|console|all]   install or update (default: all)
#   sudo ./install.sh [-y] --uninstall         remove both views
set -euo pipefail

SRC=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
CONF=/etc/headless-status.conf
LIB=/usr/local/lib/headless-status
CONSOLE_BIN=/usr/local/bin/headless-status-console
UNIT_DIR=/etc/systemd/system
WEB_UNIT=headless-status-web.service
CONSOLE_UNIT=headless-status-console.service

# conf_get KEY: value of KEY in $CONF, quotes stripped; empty if unset.
conf_get() { sed -n "s/^$1=[\"']\{0,1\}\([^\"']*\)[\"']\{0,1\}[[:space:]]*\$/\1/p" "$CONF" | tail -1; }
die() { printf 'install.sh: %s\n' "$*" >&2; exit 1; }

yes=0; action=install; what=all
for arg in "$@"; do
    case $arg in
        -y|--yes) yes=1 ;;
        --uninstall) action=uninstall ;;
        web|console|all) what=$arg ;;
        -h|--help) sed -n '2,7s/^# \{0,1\}//p' "$0"; exit 0 ;;
        *) die "unknown argument: $arg (try --help)" ;;
    esac
done

(( EUID == 0 )) || die "run with sudo"
[[ -d /run/systemd/system ]] || die "systemd is not running here"

confirm() {
    printf '\n%s\n' "$1"
    (( yes )) && return 0
    local answer
    read -r -p 'Continue? [y/N] ' answer
    [[ $answer == [yY] ]] || { printf 'Cancelled.\n'; exit 0; }
}

if [[ $action == uninstall ]]; then
    confirm "Remove headless-status:
  - stop and disable $WEB_UNIT and $CONSOLE_UNIT
  - delete $LIB, $CONSOLE_BIN and both unit files
  - re-enable the tty1 login (getty@tty1)
  - keep $CONF (delete it yourself if unwanted)"
    systemctl disable --now "$WEB_UNIT" "$CONSOLE_UNIT" 2>/dev/null || true
    rm -rf "${LIB:?}" "${CONSOLE_BIN:?}" "${UNIT_DIR:?}/$WEB_UNIT" "${UNIT_DIR:?}/$CONSOLE_UNIT"
    systemctl daemon-reload
    systemctl enable --now getty@tty1.service
    printf '\nVerification\n------------\n'
    for unit in "$WEB_UNIT" "$CONSOLE_UNIT"; do
        state=$(systemctl is-enabled "$unit" 2>&1 || true)
        printf '%-32s %s\n' "$unit" "${state:-not-found}"
    done
    printf '%-32s %s\n' "getty@tty1.service" "$(systemctl is-active getty@tty1.service || true)"
    exit 0
fi

want_web=0; want_console=0
[[ $what == web || $what == all ]] && want_web=1
[[ $what == console || $what == all ]] && want_console=1

# Fail before changing anything if a prerequisite is missing.
for f in web/status_server.py web/index.html console/dashboard.sh \
         "systemd/$WEB_UNIT" "systemd/$CONSOLE_UNIT" headless-status.conf.example; do
    [[ -r $SRC/$f ]] || die "missing source file: $f"
done
if (( want_web )); then
    [[ -x /usr/bin/python3 ]] || die "the web view needs /usr/bin/python3"
    /usr/bin/python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))' \
        || die "the web view needs Python 3.10 or newer"
fi
if (( want_console )); then
    (( BASH_VERSINFO[0] >= 5 )) || die "the console view needs bash 5"
fi

plan="headless-status will:"
[[ -e $CONF ]] || plan+=$'\n'"  - create $CONF from the example (edit it afterwards)"
(( want_web )) && plan+=$'\n'"  - install the web view to $LIB and enable $WEB_UNIT"
(( want_console )) && plan+=$'\n'"  - install the console view to $CONSOLE_BIN and enable $CONSOLE_UNIT"
(( want_console )) && plan+=$'\n'"  - disable the login prompt on tty1 (tty2-tty6 keep theirs)"
plan+=$'\n'"It changes no firewall rules; see the README for restricting the web port."
confirm "$plan"

[[ -e $CONF ]] || install -m 0644 "$SRC/headless-status.conf.example" "$CONF"

if (( want_web )); then
    install -d -m 0755 "$LIB"
    install -m 0755 "$SRC/web/status_server.py" "$LIB/status_server.py"
    install -m 0644 "$SRC/web/index.html" "$LIB/index.html"
    install -m 0644 "$SRC/systemd/$WEB_UNIT" "$UNIT_DIR/$WEB_UNIT"
fi
if (( want_console )); then
    install -m 0755 "$SRC/console/dashboard.sh" "$CONSOLE_BIN"
    install -m 0644 "$SRC/systemd/$CONSOLE_UNIT" "$UNIT_DIR/$CONSOLE_UNIT"
fi

systemctl daemon-reload
if (( want_console )); then
    systemctl disable --now getty@tty1.service 2>/dev/null || true
    systemctl enable "$CONSOLE_UNIT"
    systemctl restart "$CONSOLE_UNIT"
fi
if (( want_web )); then
    systemctl enable "$WEB_UNIT"
    systemctl restart "$WEB_UNIT"
fi

printf '\nVerification\n------------\n'
failed=0
check_active() {
    local unit=$1 state=""
    for _ in {1..10}; do
        state=$(systemctl is-active "$unit" || true)
        [[ $state == active ]] && break
        sleep 1
    done
    printf '%-32s %s\n' "$unit" "$state"
    [[ $state == active ]] || { failed=1; journalctl -u "$unit" -n 15 --no-pager >&2 || true; }
}
(( want_console )) && check_active "$CONSOLE_UNIT"
if (( want_web )); then
    check_active "$WEB_UNIT"
    port=$(conf_get WEB_PORT); port=${port:-8080}
    bind=$(conf_get WEB_BIND)
    case $bind in
        ""|0.0.0.0|::) host=127.0.0.1 ;;
        *:*)           host="[$bind]" ;;
        *)             host=$bind ;;
    esac
    healthy=0
    for _ in {1..10}; do
        if /usr/bin/python3 -c 'import sys, urllib.request; urllib.request.urlopen(sys.argv[1], timeout=2)' \
                "http://$host:$port/healthz" 2>/dev/null; then
            healthy=1; break
        fi
        sleep 1
    done
    if (( healthy )); then
        printf '%-32s %s\n' "web /healthz on port $port" ok
    else
        printf '%-32s %s\n' "web /healthz on port $port" "no answer"; failed=1
    fi
    ip4=$(ip -o -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')
    [[ -n $ip4 ]] && printf '\nOpen http://%s:%s/ from another device on the LAN.\n' "$ip4" "$port"
fi
printf 'Settings: %s (restart the units after editing)\n' "$CONF"
exit "$failed"
