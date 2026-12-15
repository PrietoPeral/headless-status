#!/bin/bash
# ---------------------------------------------------------------------------
# headless-status console dashboard: a read-only status frame for tty1 of a
# headless machine, run by headless-status-console.service in place of a login.
#
# Runs as root for one reason: RAPL's energy_uj (CPU power) is mode 0400.
# Everything else would work unprivileged, and without root the power rows
# simply read N/A.
#
# No dependencies beyond bash 5, coreutils, iproute2, util-linux and procps:
# this has to keep working when other things on the machine do not.
#
# Glyphs are limited to what the Linux console's Terminus fonts contain:
# U+2588 full block, U+2591/2592 shades, U+2500 box drawing, U+00B7 middle dot.
# The eighth-height blocks U+2581-2587 that sparklines usually use are missing,
# hence four levels rather than eight. Check a font with:
#   zcat /usr/share/consolefonts/<font>.psf.gz | psfgettable -
#
#   --once   draw a single frame after one interval and exit (plain text when
#            stdout is not a terminal)
#
# Environment (normally from /etc/headless-status.conf):
#   INTERVAL      seconds between frames (default 5)
#   WATCH_UNITS   systemd units to show, space- or comma-separated
#   TITLE         heading (default: hostname)
# ---------------------------------------------------------------------------
set -uo pipefail

ONCE=0
case ${1:-} in
    --once) ONCE=1 ;;
    "") ;;
    *) printf 'usage: %s [--once]\n' "${0##*/}" >&2; exit 2 ;;
esac

INTERVAL=${INTERVAL:-5}
SLOW_EVERY=5                 # refresh fork-heavy data every N frames
TITLE=${TITLE:-$(hostname)}

[[ "$INTERVAL" =~ ^[1-9][0-9]*$ ]] || {
    printf 'dashboard: INTERVAL must be a positive integer (got %q)\n' "$INTERVAL" >&2
    exit 1
}

UNITS=()
IFS=', ' read -ra raw_units <<< "${WATCH_UNITS:-}"
for u in "${raw_units[@]}"; do
    [[ -n $u ]] || continue
    [[ $u =~ ^[A-Za-z0-9:_.@-]+$ ]] || { printf 'dashboard: not a unit name: %q\n' "$u" >&2; exit 1; }
    [[ $u == *.* ]] || u+=.service
    UNITS+=("$u")
done

# Width decides the sparkline length. Detected rather than fixed because the
# console font sets the column count (1280 px: 20x10 -> 128 cols, 32x16 -> 80).
COLS=$(tput cols 2>/dev/null) || COLS=""
[[ "$COLS" =~ ^[0-9]+$ ]] || COLS=$(stty size 2>/dev/null | awk '{print $2}')
[[ "$COLS" =~ ^[0-9]+$ ]] || COLS=80
(( COLS < 60 )) && COLS=60

# Label column plus the "peak NN.N W · last Nm NNs" suffix, with slack: a
# wrapped line pushes the frame down and in-place redraw leaves debris.
HIST=${HIST:-$(( COLS - 36 ))}
[[ "$HIST" =~ ^[0-9]+$ ]] || {
    printf 'dashboard: HIST must be a non-negative integer (got %q)\n' "$HIST" >&2
    exit 1
}
(( HIST < 20 )) && HIST=20
(( HIST > 90 )) && HIST=90

RULE=$(printf '%*s' "$COLS" '' | sed 's/ /─/g')
SPAN=$(( HIST * INTERVAL ))
if (( SPAN >= 120 )); then
    SPANLBL="$(( SPAN / 60 ))m"
    (( SPAN % 60 > 0 )) && SPANLBL+=" $(( SPAN % 60 ))s"
else
    SPANLBL="${SPAN}s"
fi

# --- colours and terminal codes -------------------------------------------
# Colour marks structure and thresholds only. Off when stdout is not a
# terminal, so `--once | cat` gives plain text.
if [[ -t 1 ]]; then
    C_LBL=$'\e[38;5;244m'; C_HDR=$'\e[1;37m'; C_VAL=$'\e[0;37m'
    C_OK=$'\e[0;32m'; C_WARN=$'\e[0;33m'; C_CRIT=$'\e[1;31m'
    C_DIM=$'\e[38;5;240m'; C_ACC=$'\e[1;36m'; NC=$'\e[0m'
    HOME_=$'\e[H'; EL=$'\e[K'; ED=$'\e[J'
else
    C_LBL=; C_HDR=; C_VAL=; C_OK=; C_WARN=; C_CRIT=; C_DIM=; C_ACC=; NC=
    HOME_=; EL=; ED=
fi
(( ONCE )) && { HOME_=; ED=; }

# --- discovery ------------------------------------------------------------
# By name, not index: hwmon numbering is not stable across reboots.
HWMON=""; PKG_LABELS=""
for h in /sys/class/hwmon/hwmon*; do
    [[ -r "$h/name" ]] || continue
    case "$(<"$h/name")" in
        coretemp)          HWMON=$h; PKG_LABELS='Package id 0' ;;
        k10temp|zenpower)  HWMON=$h; PKG_LABELS='Tctl Tdie' ;;
        *) continue ;;
    esac
    break
done

# An interface can be absent while booting; render that, never abort.
IFACE=$(ip -o -4 route show default 2>/dev/null | awk '{print $5; exit}')
if [[ -z "$IFACE" ]]; then
    for n in /sys/class/net/*; do
        [[ ${n##*/} == lo ]] && continue
        IFACE=${n##*/}
        break
    done
fi

RAPL_PKG=""; RAPL_CORE=""; RAPL_UNCORE=""
for z in /sys/class/powercap/intel-rapl:*; do
    [[ -r "$z/name" ]] || continue
    if [[ "$(<"$z/name")" == "package-0" ]]; then RAPL_PKG=$z; break; fi
done
if [[ -n $RAPL_PKG ]]; then
    for z in "$RAPL_PKG"/intel-rapl:*; do
        [[ -r "$z/name" && -r "$z/energy_uj" ]] || continue
        case "$(<"$z/name")" in
            core)   RAPL_CORE=$z ;;
            uncore) RAPL_UNCORE=$z ;;
        esac
    done
fi
RAPL_MAX=0
[[ -r "$RAPL_PKG/max_energy_range_uj" ]] && RAPL_MAX=$(<"$RAPL_PKG/max_energy_range_uj")
HAVE_RAPL=0
[[ -r "$RAPL_PKG/energy_uj" ]] && HAVE_RAPL=1

ROOTDEV=$(findmnt -no SOURCE / 2>/dev/null)
CPUS=$(nproc)

# --- helpers --------------------------------------------------------------

# EPOCHREALTIME's separator is locale-dependent (dot or comma).
now_us() { local t=${EPOCHREALTIME//[.,]/}; printf '%s' "${t:-0}"; }

# RAPL counters wrap at max_energy_range_uj; a wrap shows as a negative delta.
energy_delta() {
    # Two statements on purpose: bash expands every word before assigning, so
    # `local prev=$1 cur=$2 d=$(( cur - prev ))` reads unset names and, under
    # set -u, silently returns nothing - which displays as 0 W.
    local prev=$1 cur=$2
    local d=$(( cur - prev ))
    (( d < 0 )) && d=$(( d + RAPL_MAX ))
    printf '%s' "$d"
}

# Microjoules / microseconds = watts; scaled by 10 for one decimal in integers.
deciwatts() {
    local uj=$1 us=$2
    (( us <= 0 )) && { printf '0'; return; }
    printf '%s' $(( uj * 10 / us ))
}

fmt_dw() { printf '%d.%d' $(( $1 / 10 )) $(( $1 % 10 )); }

# Scaled to the visible peak with a 5 W floor, so idle does not look like load.
sparkline() {
    local -n arr=$1
    local peak=$2 out="" v lvl
    local -a L=(' ' '·' '░' '▒' '█')
    (( peak < 50 )) && peak=50
    for v in "${arr[@]}"; do
        lvl=$(( v * 4 / peak ))
        (( lvl > 4 )) && lvl=4
        (( lvl < 0 )) && lvl=0
        out+="${L[$lvl]}"
    done
    printf '%s' "$out"
}

bar() {
    local pct=$1 width=$2 filled i out=""
    (( pct > 100 )) && pct=100
    (( pct < 0 )) && pct=0
    filled=$(( pct * width / 100 ))
    for (( i = 0; i < width; i++ )); do
        (( i < filled )) && out+='█' || out+='░'
    done
    printf '%s' "$out"
}

thr() {   # colour for value v against warn/crit thresholds
    local v=$1 warn=$2 crit=$3
    if   (( v >= crit )); then printf '%s' "$C_CRIT"
    elif (( v >= warn )); then printf '%s' "$C_WARN"
    else printf '%s' "$C_OK"; fi
}

human() {   # bytes, integer maths only
    local b=$1
    if   (( b > 1073741824 )); then printf '%d.%dG' $(( b / 1073741824 )) $(( (b % 1073741824) * 10 / 1073741824 ))
    elif (( b > 1048576 ));    then printf '%d.%dM' $(( b / 1048576 ))    $(( (b % 1048576) * 10 / 1048576 ))
    elif (( b > 1024 ));       then printf '%dK' $(( b / 1024 ))
    else printf '%dB' "$b"; fi
}

row() { printf '%s%-8s%s%s%s\n' "$C_LBL" "$1" "$NC" "$2" "$EL"; }

# --- terminal setup -------------------------------------------------------
INTERACTIVE=0
(( ! ONCE )) && [[ -t 1 ]] && INTERACTIVE=1
STTY_SAVED=""
cleanup() {
    [[ -n $STTY_SAVED ]] && stty "$STTY_SAVED" 2>/dev/null
    (( INTERACTIVE )) && printf '\e[?25h\e[0m\n'
}
# A trap that only returns does not end the loop, and `systemctl stop` then
# waits for its timeout. Signal traps must exit; only EXIT may just tidy up.
trap cleanup EXIT
trap 'cleanup; exit 0' INT TERM HUP

if (( INTERACTIVE )); then
    # Keystrokes on the console neither echo into the frame nor send signals.
    if [[ -t 0 ]]; then
        STTY_SAVED=$(stty -g 2>/dev/null)
        stty -echo -icanon -isig 2>/dev/null
    fi
    printf '\e[?25l\e[2J'   # hide cursor, clear once; frames then redraw in place
fi

# --- state ----------------------------------------------------------------
declare -a PWR_HIST=()
for (( i = 0; i < HIST; i++ )); do PWR_HIST+=(0); done
PEAK_DW=0
frame=0

# Prime the delta-based counters so the first frame is not nonsense.
prev_t=$(now_us)
if (( HAVE_RAPL )); then
    prev_pkg=$(<"$RAPL_PKG/energy_uj")
    [[ -n $RAPL_CORE ]] && prev_core=$(<"$RAPL_CORE/energy_uj")
    [[ -n $RAPL_UNCORE ]] && prev_unc=$(<"$RAPL_UNCORE/energy_uj")
fi
read -r _ u n s idl iow irq sirq steal _ < /proc/stat
iow=${iow:-0}; irq=${irq:-0}; sirq=${sirq:-0}; steal=${steal:-0}
prev_idle=$(( idl + iow )); prev_tot=$(( u + n + s + idl + iow + irq + sirq + steal ))
prev_rx=0; prev_tx=0
if [[ -n $IFACE && -r "/sys/class/net/$IFACE/statistics/rx_bytes" ]]; then
    prev_rx=$(<"/sys/class/net/$IFACE/statistics/rx_bytes")
    prev_tx=$(<"/sys/class/net/$IFACE/statistics/tx_bytes")
fi

DISK=""; FAILED=""; SESS=""; ip4="—"; link="?"
declare -a UNIT_STATE=()

# --- main loop ------------------------------------------------------------
while :; do
    sleep "$INTERVAL"
    cur_t=$(now_us); dt=$(( cur_t - prev_t )); prev_t=$cur_t

    # power ----------------------------------------------------------------
    pkg_dw=0; core_dw=0; unc_dw=0
    if (( HAVE_RAPL )); then
        c_pkg=$(<"$RAPL_PKG/energy_uj")
        pkg_dw=$(deciwatts "$(energy_delta "$prev_pkg" "$c_pkg")" "$dt")
        prev_pkg=$c_pkg
        if [[ -n $RAPL_CORE ]]; then
            c_core=$(<"$RAPL_CORE/energy_uj")
            core_dw=$(deciwatts "$(energy_delta "$prev_core" "$c_core")" "$dt")
            prev_core=$c_core
        fi
        if [[ -n $RAPL_UNCORE ]]; then
            c_unc=$(<"$RAPL_UNCORE/energy_uj")
            unc_dw=$(deciwatts "$(energy_delta "$prev_unc" "$c_unc")" "$dt")
            prev_unc=$c_unc
        fi
    fi
    PWR_HIST=("${PWR_HIST[@]:1}" "$pkg_dw")
    PEAK_DW=0
    for p in "${PWR_HIST[@]}"; do (( p > PEAK_DW )) && PEAK_DW=$p; done

    # cpu ------------------------------------------------------------------
    read -r _ u n s idl iow irq sirq steal _ < /proc/stat
    iow=${iow:-0}; irq=${irq:-0}; sirq=${sirq:-0}; steal=${steal:-0}
    idle_all=$(( idl + iow ))
    tot=$(( u + n + s + idl + iow + irq + sirq + steal ))
    dtot=$(( tot - prev_tot )); didle=$(( idle_all - prev_idle ))
    cpu_pct=0; (( dtot > 0 )) && cpu_pct=$(( (dtot - didle) * 100 / dtot ))
    prev_tot=$tot; prev_idle=$idle_all

    freq_khz=0; freq_count=0
    for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq; do
        if [[ -r $f ]]; then
            freq_khz=$(( freq_khz + $(<"$f") ))
            (( freq_count++ ))
        fi
    done
    (( freq_count > 0 )) && freq_khz=$(( freq_khz / freq_count ))

    read -r l1 l5 l15 _ < /proc/loadavg

    # memory ---------------------------------------------------------------
    mt=0; ma=0; st=0; sf=0
    while read -r k v _; do
        case $k in
            MemTotal:)     mt=$v ;;
            MemAvailable:) ma=$v ;;
            SwapTotal:)    st=$v ;;
            SwapFree:)     sf=$v ;;
        esac
    done < /proc/meminfo
    mused=$(( mt - ma )); mpct=0; (( mt > 0 )) && mpct=$(( mused * 100 / mt ))
    sused=$(( st - sf ))

    # temperature ----------------------------------------------------------
    t_pkg=""; t_core=""
    if [[ -n $HWMON ]]; then
        for lf in "$HWMON"/temp*_label; do
            [[ -r $lf ]] || continue
            vf=${lf%_label}_input; [[ -r $vf ]] || continue
            label=$(<"$lf"); t=$(( $(<"$vf") / 1000 ))
            if [[ " $PKG_LABELS " == *" $label "* ]]; then
                [[ -n $t_pkg ]] || t_pkg=$t
            elif [[ $label == "Core "* ]]; then
                if [[ -z $t_core ]] || (( t > t_core )); then t_core=$t; fi
            fi
        done
    fi
    if [[ -z $t_pkg && -r /sys/class/thermal/thermal_zone0/temp ]]; then
        t_pkg=$(( $(</sys/class/thermal/thermal_zone0/temp) / 1000 ))
    fi

    # network --------------------------------------------------------------
    rx_rate=0; tx_rate=0
    if [[ -n $IFACE && -r "/sys/class/net/$IFACE/statistics/rx_bytes" ]]; then
        rx=$(<"/sys/class/net/$IFACE/statistics/rx_bytes")
        tx=$(<"/sys/class/net/$IFACE/statistics/tx_bytes")
        if (( dt > 0 )); then
            rx_rate=$(( (rx - prev_rx) * 1000000 / dt ))
            tx_rate=$(( (tx - prev_tx) * 1000000 / dt ))
        fi
        prev_rx=$rx; prev_tx=$tx
    fi

    # Slow data: avoid forking df/systemctl/who every frame. Byte counters
    # above stay fast so the rates remain current.
    if (( frame % SLOW_EVERY == 0 )); then
        DISK=$(df -h --output=used,size,pcent / | tail -1 | awk '{print $1"/"$2" ("$3")"}')
        FAILED=$(systemctl --failed --no-legend --no-pager 2>/dev/null | wc -l)
        UNIT_STATE=()
        for unit in "${UNITS[@]}"; do
            UNIT_STATE+=("$(systemctl is-active "$unit" 2>/dev/null)")
        done
        # Newer `who` adds a service column ("user sshd pts/2 ... (1.2.3.4)"),
        # so take the origin from the last field rather than a fixed one.
        SESS=$(who 2>/dev/null | awk '/pts\// {ip=$NF; gsub(/[()]/,"",ip); print $1"@"ip; exit}')
        [[ -n $SESS ]] || SESS="none"
        if [[ -n $IFACE ]]; then
            ip4=$(ip -o -4 addr show "$IFACE" 2>/dev/null | awk '{print $4; exit}' | cut -d/ -f1)
            [[ -n $ip4 ]] || ip4="—"
            link=$(cat "/sys/class/net/$IFACE/speed" 2>/dev/null) || link="?"
            [[ $link =~ ^[0-9]+$ ]] || link="?"
        fi
    fi
    (( frame++ ))

    # uptime ---------------------------------------------------------------
    read -r up _ < /proc/uptime; up=${up%.*}
    updays=$(( up / 86400 )); uphrs=$(( (up % 86400) / 3600 )); upmin=$(( (up % 3600) / 60 ))
    if (( updays > 0 )); then upstr="${updays}d ${uphrs}h ${upmin}m"; else upstr="${uphrs}h ${upmin}m"; fi

    # --- draw -------------------------------------------------------------
    # Cursor home plus erase-to-end-of-line on every row instead of clearing
    # the screen, which is what makes naive dashboards flicker.
    out=$(
        printf '%s' "$HOME_"
        printf '%s%s%s  %sup %s%s%s\n' "$C_HDR" "$TITLE" "$NC" "$C_DIM" "$upstr" "$NC" "$EL"
        printf '%s%s%s%s\n' "$C_DIM" "$(date '+%Y-%m-%d %H:%M:%S')" "$NC" "$EL"
        printf '%s%s%s%s\n' "$C_DIM" "$RULE" "$NC" "$EL"

        printf '%sHEALTH%s%s\n' "$C_ACC" "$NC" "$EL"

        [[ -n $t_pkg ]] && temp_pkg="$(thr "$t_pkg" 70 85)${t_pkg}°C${NC}" || temp_pkg="${C_WARN}—${NC}"
        [[ -n $t_core ]] && temp_core="$(thr "$t_core" 75 90)${t_core}°C${NC}" || temp_core="${C_DIM}—${NC}"
        row "THERMAL" "$(printf '%scpu%s %s   %shottest core%s %s' \
            "$C_LBL" "$NC" "$temp_pkg" "$C_LBL" "$NC" "$temp_core")"

        row "MEM" "$(printf '%s%s%s %3d%%  %s / %s   %sswap%s %s' \
            "$(thr "$mpct" 75 90)" "$(bar "$mpct" 20)" "$NC" "$mpct" \
            "$(human $(( mused * 1024 )))" "$(human $(( mt * 1024 )))" \
            "$C_LBL" "$C_VAL" "$(human $(( sused * 1024 )))")"

        row "DISK" "$(printf '%s%s %s' "$C_VAL" "$ROOTDEV" "$DISK")"

        if [[ "$FAILED" == "0" ]]; then
            row "UNITS" "${C_OK}OK · 0 failed${NC}"
        else
            row "UNITS" "${C_CRIT}FAIL · ${FAILED} failed${NC}  (systemctl --failed)"
        fi

        label="SERVICE"
        for i in "${!UNITS[@]}"; do
            state=${UNIT_STATE[$i]:-unknown}
            if [[ $state == active ]]; then colour=$C_OK; else colour=$C_WARN; fi
            row "$label" "$(printf '%s%-9s%s %s' "$colour" "${state^^}" "$NC" "${UNITS[$i]%.service}")"
            label=""
        done

        printf '%s\n%sACTIVITY%s%s\n' "$EL" "$C_ACC" "$NC" "$EL"

        if (( HAVE_RAPL )); then
            [[ -n $RAPL_CORE ]] && core_text="$(fmt_dw "$core_dw") W" || core_text="—"
            [[ -n $RAPL_UNCORE ]] && unc_text="$(fmt_dw "$unc_dw") W" || unc_text="—"
            row "POWER" "$(printf '%spackage %s%5s W%s   %score%s %s   %suncore%s %s' \
                "$C_LBL" "$(thr "$pkg_dw" 100 200)$C_HDR" "$(fmt_dw "$pkg_dw")" "$NC" \
                "$C_LBL" "$C_VAL" "$core_text" "$C_LBL" "$C_VAL" "$unc_text")"
            row "" "$(printf '%s%s%s %speak %s W · last %s%s' \
                "$C_OK" "$(sparkline PWR_HIST "$PEAK_DW")" "$NC" "$C_DIM" "$(fmt_dw "$PEAK_DW")" "$SPANLBL" "$NC")"
        else
            row "POWER" "${C_WARN}N/A · RAPL unreadable (not root, or no Intel/AMD RAPL)${NC}"
        fi

        freq_text=""
        (( freq_khz > 0 )) && freq_text=" @ $(( freq_khz / 1000 )) MHz"
        row "CPU" "$(printf '%s%s%s %3d%%  %sload%s %s %s %s  %s%d thr%s%s' \
            "$(thr "$cpu_pct" 70 90)" "$(bar "$cpu_pct" 20)" "$NC" "$cpu_pct" \
            "$C_LBL" "$C_VAL" "$l1" "$l5" "$l15" "$C_DIM" "$CPUS" "$freq_text" "$NC")"

        if [[ -n $IFACE ]]; then
            case $link in
                '?')  link_text="link ?" ;;
                *000) link_text="$(( link / 1000 )) Gb/s" ;;
                *)    link_text="$link Mb/s" ;;
            esac
            row "NET" "$(printf '%s%s%s %s  %s%s%s   ↓%s/s ↑%s/s' \
                "$C_VAL" "$IFACE" "$NC" "$ip4" "$C_DIM" "$link_text" "$NC" \
                "$(human "$rx_rate")" "$(human "$tx_rate")")"
        else
            row "NET" "${C_WARN}N/A · no network interface${NC}"
        fi

        printf '%s\n%sSESSION%s%s\n' "$EL" "$C_ACC" "$NC" "$EL"
        row "SSH" "$(printf '%s%s%s' "$C_VAL" "$SESS" "$NC")"

        printf '%s\n' "$EL"
        printf '%sread-only console · admin over SSH%s%s\n' "$C_DIM" "$NC" "$EL"
        printf '%s' "$ED"
    )
    printf '%s' "$out"
    (( ONCE )) && exit 0
done
