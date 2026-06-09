#!/bin/sh
#
# wolnut.sh - Wake-on-LAN companion for NUT, OpenWRT / BusyBox edition.
#
# A small POSIX-sh port of the Python `wolnut` service. It watches a UPS via
# `upsc` and, after an outage clears, sends Wake-on-LAN packets to the clients
# that were online when the power died. It does NOT shut clients down - that is
# the job of NUT's own upsmon/upssched on each client.
#
# Dependencies (system tools, no extra libraries): a POSIX sh (BusyBox ash),
# `upsc` (nut-utils), a WOL tool (etherwake / ether-wake / owut / wol /
# wakeonlan), and `ping`. Everything else is BusyBox built-ins.
#
# Usage: wolnut.sh [-c /etc/wolnut.conf] [-v]

set -u

#######################################
# Defaults (overridable from the config file)
#######################################
UPS="ups@localhost"
NUT_USERNAME=""
NUT_PASSWORD=""
POLL_INTERVAL=10
RESTORE_DELAY_SEC=30
MIN_BATTERY_PERCENT=20
CLIENT_TIMEOUT_SEC=360
REATTEMPT_DELAY=30
LOG_LEVEL="INFO"
STATE_FILE="/tmp/wolnut.state"
WOL_IFACE="br-lan"
WOL_TOOL=""
CLIENTS=""

CONFIG_FILE="/etc/wolnut.conf"
FORCE_DEBUG=0

#######################################
# Runtime globals
#######################################
UPS_STATUS="OL"          # last seen ups.status string
BATTERY_PCT=100          # last seen battery.charge (rounded)
ON_BATTERY=0
RESTORATION=0
RESTORATION_START=0
WOL_BEING_SENT=0
CLIENT_COUNT=0
LAST_STATE_TEXT=""       # last text written to the state file (for change detection)
TIMEOUT_BIN=""           # path to `timeout` if available, else empty

#######################################
# Logging
#######################################
log_level_num() {
    case "$1" in
        DEBUG) echo 0 ;;
        INFO)  echo 1 ;;
        WARN)  echo 2 ;;
        ERROR) echo 3 ;;
        *)     echo 1 ;;
    esac
}

log() {
    _lvl="$1"; shift
    _want=$(log_level_num "$LOG_LEVEL")
    _have=$(log_level_num "$_lvl")
    [ "$_have" -lt "$_want" ] && return 0

    _ts=$(date '+%Y-%m-%d %H:%M:%S')
    printf '%s [%s] %s\n' "$_ts" "$_lvl" "$*"
    # Mirror important lines to syslog for `logread`.
    if [ "$_have" -ge 2 ] && command -v logger >/dev/null 2>&1; then
        logger -t wolnut -p "daemon.${_lvl}" "$*" 2>/dev/null
    fi
}

#######################################
# Config / clients
#######################################
load_config() {
    if [ ! -f "$CONFIG_FILE" ]; then
        log ERROR "Config file not found at '$CONFIG_FILE'."
        return 1
    fi
    # The config is a plain key=value shell snippet.
    # shellcheck disable=SC1090
    . "$CONFIG_FILE" || {
        log ERROR "Failed to source config file '$CONFIG_FILE'."
        return 1
    }

    [ "$FORCE_DEBUG" = "1" ] && LOG_LEVEL="DEBUG"
    LOG_LEVEL=$(echo "$LOG_LEVEL" | tr 'a-z' 'A-Z')

    if [ -z "$UPS" ]; then
        log ERROR "Required setting 'UPS' is empty."
        return 1
    fi
    if [ -z "$CLIENTS" ]; then
        log ERROR "No clients defined (CLIENTS is empty)."
        return 1
    fi
    return 0
}

# Read /proc/net/arp to resolve a host's MAC (no `arp` binary needed).
resolve_mac() {
    _host="$1"
    ping -c 1 -W 2 "$_host" >/dev/null 2>&1
    # Resolve hostname to IP if needed; /proc/net/arp is keyed by IP.
    _ip=$(_resolve_ip "$_host")
    [ -z "$_ip" ] && _ip="$_host"
    # Columns: IP HWtype Flags HWaddress Mask Device
    awk -v ip="$_ip" '$1 == ip && $4 != "00:00:00:00:00:00" { print $4; exit }' \
        /proc/net/arp 2>/dev/null
}

# Best-effort hostname -> IP using BusyBox `nslookup` if the arg is not an IP.
_resolve_ip() {
    case "$1" in
        *[!0-9.]*)
            if command -v nslookup >/dev/null 2>&1; then
                nslookup "$1" 2>/dev/null | awk '/^Address[ 0-9]*:/ && $NF ~ /^[0-9.]+$/ { ip=$NF } END { print ip }'
            fi
            ;;
        *) echo "$1" ;;
    esac
}

# Parse CLIENTS ("name|host|mac" per line) into c<i>_name / c<i>_host / c<i>_mac.
parse_clients() {
    _i=0
    # `while read` in a pipe runs in a subshell, so iterate over the variable
    # directly with IFS=newline to keep client assignments in this shell.
    OLD_IFS="$IFS"
    IFS='
'
    for _line in $CLIENTS; do
        # Trim surrounding whitespace.
        _line=$(echo "$_line" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        [ -z "$_line" ] && continue
        case "$_line" in \#*) continue ;; esac

        _name=${_line%%|*}
        _rest=${_line#*|}
        _host=${_rest%%|*}
        _mac=${_rest#*|}
        if [ "$_name" = "$_line" ] || [ "$_host" = "$_rest" ]; then
            log WARN "Skipping malformed client line: '$_line'"
            continue
        fi
        _name=$(echo "$_name" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        _host=$(echo "$_host" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        _mac=$(echo "$_mac" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')

        if [ "$_mac" = "auto" ]; then
            log INFO "Resolving MAC for $_name at $_host..."
            _resolved=$(resolve_mac "$_host")
            if [ -z "$_resolved" ]; then
                log ERROR "Could not resolve MAC for $_name ($_host); skipping."
                continue
            fi
            _mac="$_resolved"
            log INFO "MAC for $_name: $_mac"
        fi

        _i=$((_i + 1))
        eval "c${_i}_name=\$_name"
        eval "c${_i}_host=\$_host"
        eval "c${_i}_mac=\$_mac"
        eval "c${_i}_online=0"
        eval "c${_i}_was_online=0"
        eval "c${_i}_wol_sent_at=0"
        eval "c${_i}_skip=0"
        eval "c${_i}_recovered=0"
        log INFO "Client: $_name at $_host ($_mac)"
    done
    IFS="$OLD_IFS"
    CLIENT_COUNT=$_i

    if [ "$CLIENT_COUNT" -eq 0 ]; then
        log ERROR "No valid clients after parsing."
        return 1
    fi
    return 0
}

#######################################
# UPS / client probes
#######################################
ups_get_status() {
    _out=""
    if [ -n "$NUT_USERNAME" ] && [ -n "$NUT_PASSWORD" ]; then
        _out=$(USERNAME="$NUT_USERNAME" PASSWORD="$NUT_PASSWORD" \
               $TIMEOUT_BIN upsc "$UPS" 2>/dev/null)
    else
        _out=$($TIMEOUT_BIN upsc "$UPS" 2>/dev/null)
    fi

    if [ -z "$_out" ]; then
        log ERROR "upsc returned no data for '$UPS' (keeping last status)."
        return 1
    fi

    _st=$(printf '%s\n' "$_out" | awk -F': ' '$1 == "ups.status" { print $2; exit }')
    _bc=$(printf '%s\n' "$_out" | awk -F': ' '$1 == "battery.charge" { print $2; exit }')
    [ -n "$_st" ] && UPS_STATUS="$_st"
    if [ -n "$_bc" ]; then
        # round(float)
        BATTERY_PCT=$(awk -v v="$_bc" 'BEGIN { printf "%d", (v + 0.5) }')
    fi
    return 0
}

client_online() {
    ping -c 1 -W 2 "$1" >/dev/null 2>&1
}

#######################################
# Wake-on-LAN
#######################################
detect_wol_tool() {
    if [ -n "$WOL_TOOL" ]; then
        if command -v "$WOL_TOOL" >/dev/null 2>&1; then
            log INFO "Using configured WOL tool: $WOL_TOOL"
            return 0
        fi
        log ERROR "Configured WOL_TOOL '$WOL_TOOL' not found in PATH."
        return 1
    fi
    for _t in etherwake ether-wake owut wol wakeonlan; do
        if command -v "$_t" >/dev/null 2>&1; then
            WOL_TOOL="$_t"
            log INFO "Detected WOL tool: $_t"
            return 0
        fi
    done
    log ERROR "No WOL tool found (install etherwake, wol, or wakeonlan)."
    return 1
}

send_wol() {
    _mac="$1"
    case "$WOL_TOOL" in
        etherwake|ether-wake)
            "$WOL_TOOL" -i "$WOL_IFACE" "$_mac" >/dev/null 2>&1 ;;
        owut)
            # owut wol <mac> [-i iface]
            owut wol "$_mac" -i "$WOL_IFACE" >/dev/null 2>&1 ;;
        wol)
            wol "$_mac" >/dev/null 2>&1 ;;
        wakeonlan)
            wakeonlan "$_mac" >/dev/null 2>&1 ;;
        *)
            "$WOL_TOOL" "$_mac" >/dev/null 2>&1 ;;
    esac
}

#######################################
# State persistence (line-based, atomic, change-only)
#######################################
build_state_text() {
    printf 'meta ups_on_battery %s\n' "$ON_BATTERY"
    printf 'meta battery_at_shutdown %s\n' "$BATTERY_AT_SHUTDOWN"
    _i=1
    while [ "$_i" -le "$CLIENT_COUNT" ]; do
        eval "_wo=\$c${_i}_was_online"
        eval "_ws=\$c${_i}_wol_sent_at"
        printf 'client c%s was_online %s\n' "$_i" "$_wo"
        printf 'client c%s wol_sent_at %s\n' "$_i" "$_ws"
        _i=$((_i + 1))
    done
}

save_state() {
    _text=$(build_state_text)
    [ "$_text" = "$LAST_STATE_TEXT" ] && return 0   # nothing changed -> no write

    _tmp="${STATE_FILE}.tmp"
    if printf '%s\n' "$_text" > "$_tmp" 2>/dev/null; then
        if mv "$_tmp" "$STATE_FILE" 2>/dev/null; then
            LAST_STATE_TEXT="$_text"
            log DEBUG "State saved to $STATE_FILE"
        else
            log ERROR "Failed to move temp state into place: $_tmp -> $STATE_FILE"
            rm -f "$_tmp" 2>/dev/null
        fi
    else
        log ERROR "Failed to write temp state file: $_tmp"
    fi
}

# Populate runtime globals from an existing state file (resume after restart).
load_state() {
    BATTERY_AT_SHUTDOWN=100
    [ -f "$STATE_FILE" ] || return 0

    while read -r _kind _a _b _c; do
        case "$_kind" in
            meta)
                case "$_a" in
                    ups_on_battery)     ON_BATTERY="$_b" ;;
                    battery_at_shutdown) BATTERY_AT_SHUTDOWN="$_b" ;;
                esac
                ;;
            client)
                # _a = c<i>, _b = field, _c = value
                _idx=${_a#c}
                if [ "$_idx" -ge 1 ] 2>/dev/null && [ "$_idx" -le "$CLIENT_COUNT" ]; then
                    case "$_b" in
                        was_online)  eval "c${_idx}_was_online=\$_c" ;;
                        wol_sent_at) eval "c${_idx}_wol_sent_at=\$_c" ;;
                    esac
                fi
                ;;
        esac
    done < "$STATE_FILE"

    LAST_STATE_TEXT=$(build_state_text)
    log INFO "State loaded from $STATE_FILE"
}

# Clear per-client WOL/online-snapshot state and meta battery flag.
reset_state() {
    _i=1
    while [ "$_i" -le "$CLIENT_COUNT" ]; do
        eval "c${_i}_was_online=0"
        eval "c${_i}_wol_sent_at=0"
        eval "c${_i}_skip=0"
        _i=$((_i + 1))
    done
    ON_BATTERY=0
    BATTERY_AT_SHUTDOWN=100
}

#######################################
# Main loop (mirrors cli.py main())
#######################################
main_loop() {
    log INFO "WOLNUT started. Monitoring UPS: $UPS"

    load_state
    if [ "$ON_BATTERY" = "1" ]; then
        log INFO "WOLNUT is resuming from a UPS battery event"
        RESTORATION=1
        reset_state
    fi

    ups_get_status
    log INFO "UPS power status: $UPS_STATUS, Battery: ${BATTERY_PCT}%"

    while true; do
        ups_get_status
        log DEBUG "UPS power status: $UPS_STATUS, Battery: ${BATTERY_PCT}%"

        # Probe every client.
        _i=1
        while [ "$_i" -le "$CLIENT_COUNT" ]; do
            eval "_host=\$c${_i}_host"
            if client_online "$_host"; then
                eval "c${_i}_online=1"
            else
                eval "c${_i}_online=0"
            fi
            _i=$((_i + 1))
        done

        if _contains "$UPS_STATUS" OB && [ "$ON_BATTERY" = "0" ]; then
            # ---- Power loss -------------------------------------------------
            _i=1
            while [ "$_i" -le "$CLIENT_COUNT" ]; do
                eval "_o=\$c${_i}_online"
                eval "c${_i}_was_online=\$_o"
                _i=$((_i + 1))
            done
            ON_BATTERY=1
            BATTERY_AT_SHUTDOWN="$BATTERY_PCT"
            log WARN "UPS switched to battery power."

        elif { _contains "$UPS_STATUS" OL && [ "$ON_BATTERY" = "1" ]; } || [ "$RESTORATION" = "1" ]; then
            # ---- Power restoration -----------------------------------------
            ON_BATTERY=0
            RESTORATION=1
            [ "$RESTORATION_START" = "0" ] && RESTORATION_START=$(date +%s)
            _now=$(date +%s)

            if [ "$BATTERY_PCT" -lt "$MIN_BATTERY_PERCENT" ]; then
                log INFO "Power restored, but battery still below minimum (${BATTERY_PCT}%/${MIN_BATTERY_PERCENT}%). Waiting..."

            elif [ $((_now - RESTORATION_START)) -lt "$RESTORE_DELAY_SEC" ]; then
                _left=$((RESTORE_DELAY_SEC - (_now - RESTORATION_START)))
                log INFO "Power restored, waiting ${_left} seconds before waking clients..."

            else
                if [ "$WOL_BEING_SENT" = "0" ]; then
                    log INFO "Power restored and battery >= ${MIN_BATTERY_PERCENT}%. Preparing to send WOL..."
                    WOL_BEING_SENT=1
                fi

                _down=0
                _i=1
                while [ "$_i" -le "$CLIENT_COUNT" ]; do
                    eval "_name=\$c${_i}_name"
                    eval "_skip=\$c${_i}_skip"
                    eval "_was=\$c${_i}_was_online"
                    eval "_online=\$c${_i}_online"

                    if [ "$_skip" = "1" ]; then
                        _i=$((_i + 1)); continue
                    fi
                    if [ "$_was" != "1" ]; then
                        log INFO "Skipping WOL for $_name: was not online before power loss"
                        eval "c${_i}_skip=1"
                        _i=$((_i + 1)); continue
                    fi
                    if [ "$_online" = "1" ]; then
                        eval "_seen=\$c${_i}_recovered"
                        if [ "${_seen:-0}" != "1" ]; then
                            log INFO "$_name is online."
                            eval "c${_i}_recovered=1"
                        fi
                        _i=$((_i + 1)); continue
                    fi

                    # Client still offline.
                    _down=$((_down + 1))
                    eval "_last=\$c${_i}_wol_sent_at"
                    eval "_mac=\$c${_i}_mac"
                    if [ $((_now - _last)) -ge "$REATTEMPT_DELAY" ]; then
                        log INFO "Sending WOL packet to $_name at $_mac"
                        if send_wol "$_mac"; then
                            eval "c${_i}_wol_sent_at=\$_now"
                        else
                            log ERROR "Failed to send WOL packet to $_mac"
                        fi
                    else
                        log DEBUG "Waiting to retry WOL for $_name (delay not reached)"
                    fi
                    _i=$((_i + 1))
                done

                if [ "$_down" -eq 0 ]; then
                    log INFO "Power Restored and all clients are back online!"
                    RESTORATION=0
                    RESTORATION_START=0
                    WOL_BEING_SENT=0
                    _clear_recovered
                    reset_state
                elif [ $((_now - RESTORATION_START)) -gt "$CLIENT_TIMEOUT_SEC" ]; then
                    log WARN "Some devices failed to come back online within the timeout period."
                    _i=1
                    while [ "$_i" -le "$CLIENT_COUNT" ]; do
                        eval "_skip=\$c${_i}_skip"
                        eval "_online=\$c${_i}_online"
                        eval "_was=\$c${_i}_was_online"
                        eval "_name=\$c${_i}_name"
                        if [ "$_skip" != "1" ] && [ "$_was" = "1" ] && [ "$_online" != "1" ]; then
                            log WARN "$_name failed to come back online within timeout period."
                        fi
                        _i=$((_i + 1))
                    done
                    RESTORATION=0
                    RESTORATION_START=0
                    WOL_BEING_SENT=0
                    _clear_recovered
                fi
            fi

        elif [ "$ON_BATTERY" = "0" ] && [ "$RESTORATION" = "0" ]; then
            # ---- Normal operation ------------------------------------------
            reset_state
        fi

        save_state

        if [ "$ON_BATTERY" = "0" ]; then
            sleep "$POLL_INTERVAL"
        else
            sleep 2
        fi
    done
}

# Helper: does haystack contain needle as a token? (ups.status is space-sep)
_contains() {
    case " $1 " in
        *" $2 "*) return 0 ;;
        *) return 1 ;;
    esac
}

_clear_recovered() {
    _i=1
    while [ "$_i" -le "$CLIENT_COUNT" ]; do
        eval "c${_i}_recovered=0"
        _i=$((_i + 1))
    done
}

#######################################
# Entry point
#######################################
while [ $# -gt 0 ]; do
    case "$1" in
        -c) CONFIG_FILE="$2"; shift 2 ;;
        -c*) CONFIG_FILE="${1#-c}"; shift ;;
        -v|--verbose) FORCE_DEBUG=1; shift ;;
        -h|--help)
            echo "Usage: $0 [-c /etc/wolnut.conf] [-v]"
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
done

command -v timeout >/dev/null 2>&1 && TIMEOUT_BIN="timeout 5"

trap 'log INFO "Stopping."; exit 0' TERM INT

load_config || exit 1
detect_wol_tool || exit 1
parse_clients || exit 1
BATTERY_AT_SHUTDOWN=100
main_loop
