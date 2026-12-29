#!/usr/bin/env bash
#
# Cartographer3D firmware helper - guides users through probe firmware changes.
#
#   ./fw_update.sh                   interactive menu
#   ./fw_update.sh --update          update the firmware on a probe
#   ./fw_update.sh --switch-to-can   convert a probe from USB to CAN (formerly v4_switch.sh)

set -euo pipefail

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

BASEDIR=${HOME}
KLIPPY_ENV=${HOME}/klippy-env
FWU_USB_BUILD=full
if grep -Fqs "ID=buildroot" /etc/os-release; then
    KLIPPY_ENV=/usr/share/klippy-env
    BASEDIR=/usr/data
    FWU_USB_BUILD=lite
fi

# Inner width between | borders (wider reduces overlap on long paths and messages)
readonly _BOX_INNER=90
readonly _API_BASE="https://api.cartographer3d.com/q/device_name"
readonly _API_UUID_BASE="https://api.cartographer3d.com/q/uuid"
readonly _FWU_REPORT_BASE="https://api.cartographer3d.com/report"
readonly _CSV="${_SCRIPT_DIR}/firmware_list.csv"
readonly _FW_ROOT="${_SCRIPT_DIR}/firmware"

# ---- Probe identity (gather_cartographer_identity / detect_probe) ----
CARTO_SERIAL=""
CARTO_CANBUS=""
# Which [mcu ...] block had canbus_uuid: "cartographer" | "scanner" (empty if unknown)
CARTO_MCU_SECTION=""
FWU_KLIPPY_LOG_PATH=""
FWU_MCU_SECTION_FILES=()
# From Moonraker object query when on CAN (e.g. 1000000)
FWU_CANBUS_FREQUENCY=""
# Semver parsed from Moonraker mcu_version (e.g. 6.1.0 from "CARTOGRAPHER V4 6.1.0")
CURRENTFW=""
DETECTED_PROBE="unknown"
# When V4 or C36: api_usb | api_uuid | moonraker | usb_name
FWU_V4_VIA=""
# The V4 and the C36 have the same processor; only the running firmware's name tells them apart.
# "yes" when that name settled it, "no" when the user has to say which one it is.
FWU_PROBE_NAMED="no"
# Connection: CAN | USB | unknown (from config; CAN takes precedence over serial)
FWU_PROTOCOL="unknown"
# Normalized CAN baud: 250000 | 500000 | 1000000 | empty for USB
FWU_CAN_SPEED=""
# yes if CAN baud was defaulted because Moonraker did not report it
FWU_CAN_SPEED_ASSUMED="no"

# ---- Firmware rows for this probe/link, from firmware_list.csv (load_firmware_rows) ----
# Parallel arrays, newest version first.
FW_VER=()
FW_KIND=()
FW_PATH=()
FW_MIN=()
# Distinct versions, newest first
FWU_VERSIONS=()

# ---- User selection (choose_firmware) ----
FWU_FW_VERSION_CHOSEN=""
FWU_REC_FULL_PATH=""
FWU_REC_LITE_PATH=""
# full | lite
FWU_FW_SELECTED_KIND=""
# Path relative to firmware/
FWU_FW_SELECTED_PATH=""
# Linux CAN net device for flashing (CAN probes only)
FWU_CAN_INTERFACE="can0"

# ---- cartographer3d-plugin in the Klipper venv ----
# Full version string, e.g. 1.5.3b2.dev1
FWU_PLUGIN_VERSION_RAW=""
# Leading X.Y.Z of the above
FWU_PLUGIN_TRIPLET=""
# Highest min_plugin_version for the chosen firmware version (empty = none)
FWU_NEED_PLUGIN=""

# ---- Flash tooling (resolve_flash_tools / usb_enter_katapult) ----
KLIPPER_DIR="${BASEDIR}/klipper"
KLIPPY_PY="${KLIPPY_ENV}/bin/python"
FLASH_TOOL=""
KATAPULT_DEV=""

# ---- Scratch results returned by helpers (avoids subshells) ----
_API_JSON=""
_MOON_JSON=""
_MOON_BASE=""
_ASK_EOF=0

# ----------------------------------------------------------------------------------------
# Terminal UI
# ----------------------------------------------------------------------------------------

if [[ -t 1 ]]; then
    C_BOLD=$(tput bold 2>/dev/null || true)
    C_RESET=$(tput sgr0 2>/dev/null || true)
    C_ACCENT=$(tput setaf 6 2>/dev/null || true)
    C_RED=$(tput setaf 1 2>/dev/null || true)
    C_GREEN=$(tput setaf 2 2>/dev/null || true)
    C_WHITE=$(tput setaf 7 2>/dev/null || true)
else
    C_BOLD="" C_RESET="" C_ACCENT="" C_RED="" C_GREEN="" C_WHITE=""
fi
# Highlight for values inside a box, and how to return to the box body colour afterwards
readonly C_VAL="${C_BOLD}${C_WHITE}"
readonly C_BODY="${C_RESET}${C_ACCENT}"

# ASCII box only - UTF-8 line-drawing chars break on C/POSIX locale or serial consoles
_BOX_LINE="$(printf '%*s' "$_BOX_INNER" '')"
readonly _BOX_LINE="${_BOX_LINE// /-}"

_clear() { clear 2>/dev/null || true; }

box_rule() { printf '%s+%s+%s\n' "$C_ACCENT" "$_BOX_LINE" "$C_RESET"; }

# One box row. $1 may contain the C_* colours above; they are ignored when measuring width so
# the right-hand border stays aligned. Text wider than the box is cut (use box_text to wrap).
box_row() {
    local inner="${1:-}" plain c
    plain="$inner"
    for c in "$C_BOLD" "$C_RESET" "$C_ACCENT" "$C_RED" "$C_GREEN" "$C_WHITE"; do
        [[ -n "$c" ]] && plain="${plain//"$c"/}"
    done
    if ((${#plain} > _BOX_INNER)); then
        plain="${plain:0:_BOX_INNER}"
        inner="$plain"
    fi
    printf '%s|%s%*s%s|%s\n' "$C_ACCENT" "$inner" "$((_BOX_INNER - ${#plain}))" '' "$C_ACCENT" "$C_RESET"
}

# Word-wrap plain text into box rows (2-space indent).
box_text() {
    local -a words=()
    local word line="" max=$((_BOX_INNER - 4))
    read -r -a words <<<"$1" || true
    for word in ${words[@]+"${words[@]}"}; do
        if [[ -n "$line" ]] && ((${#line} + 1 + ${#word} > max)); then
            box_row "  $line"
            line="$word"
        else
            line="${line:+$line }$word"
        fi
    done
    if [[ -n "$line" ]]; then box_row "  $line"; fi
}

# Top rule + centred bold title + rule
box_open() {
    local title="$1" pad
    printf -v pad '%*s' "$(((_BOX_INNER - ${#title}) / 2))" ''
    box_rule
    box_row "${pad}${C_BOLD}${title}${C_BODY}"
    box_rule
}

_trunc() {
    local s="$1" max="${2:-$((_BOX_INNER - 4))}"
    if ((${#s} > max)); then
        printf '%s' "${s:0:$((max - 3))}..."
    else
        printf '%s' "$s"
    fi
}

_err() {
    printf '%sERROR: %s%s\n' "$C_RED" "$1" "$C_RESET"
    shift
    local extra
    for extra in "$@"; do printf '  %s\n' "$extra"; done
}

# Prompt and read one trimmed line into REPLY. Uses the terminal even when stdin is piped.
# Never fails; _ASK_EOF=1 when nothing could be read.
_ask() {
    REPLY=""
    _ASK_EOF=0
    if [[ ! -t 0 ]] && { : </dev/tty; } 2>/dev/null; then
        read -r -p "$1" REPLY </dev/tty || _ASK_EOF=1
    else
        read -r -p "$1" REPLY || _ASK_EOF=1
    fi
    REPLY="${REPLY#"${REPLY%%[![:space:]]*}"}"
    REPLY="${REPLY%"${REPLY##*[![:space:]]}"}"
    return 0
}

_pause() { _ask "Press Enter to continue... "; }

# ----------------------------------------------------------------------------------------
# Small helpers
# ----------------------------------------------------------------------------------------

# True if version $1 >= $2 (numeric X.Y.Z compare; missing parts count as 0)
_ver_ge() {
    local -a a=() b=()
    local i x y
    IFS=. read -r -a a <<<"$1" || true
    IFS=. read -r -a b <<<"$2" || true
    for i in 0 1 2; do
        x="${a[i]:-0}"
        y="${b[i]:-0}"
        x="${x//[^0-9]/}"
        y="${y//[^0-9]/}"
        ((10#${x:-0} > 10#${y:-0})) && return 0
        ((10#${x:-0} < 10#${y:-0})) && return 1
    done
    return 0
}

_urlencode() {
    local s="$1" out="" c i
    local LC_ALL=C
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        case "$c" in
            [a-zA-Z0-9.~_-]) out+="$c" ;;
            *)
                printf -v c '%%%02X' "'$c"
                out+="$c"
                ;;
        esac
    done
    printf '%s' "$out"
}

# First /dev/serial/by-id/ entry whose name matches regex $1 (case-insensitive). Prints full path.
_find_by_id() {
    local f
    shopt -s nocasematch
    for f in /dev/serial/by-id/*; do
        if [[ -e "$f" && "${f##*/}" =~ $1 ]]; then
            shopt -u nocasematch
            printf '%s' "$f"
            return 0
        fi
    done
    shopt -u nocasematch
    return 1
}

# Every /dev/serial/by-id/ path, one per line
_list_by_id() {
    local f
    for f in /dev/serial/by-id/*; do
        if [[ -e "$f" ]]; then printf '%s\n' "$f"; fi
    done
}

# First device with processor $1 that is not in the earlier _list_by_id output $2 and is not in Katapult
_find_new_by_id() {
    local f
    while IFS= read -r f; do
        [[ -n "$f" && $'\n'"$2"$'\n' != *$'\n'"$f"$'\n'* ]] || continue
        case "${f##*/}" in *[Kk]atapult* | *[Cc]an[Bb]oot*) continue ;; esac
        if [[ "${f##*/}" == *"_$1"* ]]; then
            printf '%s' "$f"
            return 0
        fi
    done < <(_list_by_id)
    return 1
}

# Firmware 6.3.0 shows up on USB under stock Klipper's name ("usb-Klipper_stm32g431xx_<serial>"),
# so the name alone cannot tell a Cartographer V4 from any other STM32G431 board. Such a device
# is offered, but only flashed after the user confirms it is the probe (FWU_GENERIC_USB=yes).
_GENERIC_USB_RE='^usb-Klipper_stm32g431'
FWU_GENERIC_USB=""
FWU_GENERIC_COUNT=0

_is_generic_usb_name() {
    [[ "${1##*/}" =~ $_GENERIC_USB_RE ]]
}

device_name_from_serial_path() {
    local s="$1"
    if [[ "$s" =~ /serial/by-id/([^[:space:]]+) ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    elif [[ "$s" == /* ]]; then
        printf '%s' "${s##*/}"
    else
        printf '%s' "$s"
    fi
}

# Hex string for flashtool -u (strip colons/dashes, 0x; lower-case)
_canbus_uuid_for_flash() {
    local u="$1"
    u="${u//:/}"
    u="${u//-/}"
    u="${u#0x}"
    u="${u#0X}"
    printf '%s' "$u" | tr '[:upper:]' '[:lower:]'
}

# Normalize user input like "1" -> can1, "CAN2" -> can2, "" -> can0
_normalize_can_if() {
    local raw
    raw="$(printf '%s' "$1" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
    if [[ -z "$raw" ]]; then
        printf 'can0'
    elif [[ "$raw" =~ ^[0-9]+$ ]]; then
        printf 'can%s' "$raw"
    else
        printf '%s' "$raw"
    fi
}

# ----------------------------------------------------------------------------------------
# Probe detection
# ----------------------------------------------------------------------------------------

# True if file contains [mcu cartographer] or [mcu scanner] (Klipper config dump)
_has_cartographer_section() {
    [[ -f "$1" ]] && grep -qEi '^[[:space:]]*\[mcu[[:space:]]+(cartographer|scanner)\]' "$1" 2>/dev/null
}

# Prefer a klippy.log that actually contains the probe's [mcu ...] section; else the first one found.
find_klippy_log() {
    local p first=""
    local -a candidates=(
        "${BASEDIR}/printer_data/logs/klippy.log"
        "${BASEDIR}/klipper_logs/klippy.log"
        "${BASEDIR}/logs/klippy.log"
        "${BASEDIR}/mainsail_data/logs/klippy.log"
        "${BASEDIR}/fluidd_data/logs/klippy.log"
        "${PWD}/klippy.log"
    )
    for p in "${candidates[@]}"; do
        [[ -f "$p" ]] || continue
        [[ -z "$first" ]] && first="$p"
        if _has_cartographer_section "$p"; then
            printf '%s' "$p"
            return 0
        fi
    done
    # Only walk the tree (slow on big home directories) when no standard location has a log
    if [[ -z "$first" ]]; then
        while IFS= read -r p; do
            [[ -z "$first" ]] && first="$p"
            if _has_cartographer_section "$p"; then
                printf '%s' "$p"
                return 0
            fi
        done < <(find "${BASEDIR}" -maxdepth 12 -name 'klippy.log' -type f 2>/dev/null)
    fi
    [[ -n "$first" ]] || return 1
    printf '%s' "$first"
}

# Config files that may hold [mcu cartographer] / serial / canbus_uuid (same idea as web_flasher.py)
collect_cartographer_config_files() {
    local base="${BASEDIR}/printer_data/config" f line inc
    local -a out=()
    [[ -f "$base/printer.cfg" ]] && out+=("$base/printer.cfg")
    for f in "$base"/CARTOGRAPHER/*.cfg; do
        [[ -f "$f" ]] && out+=("$f")
    done
    # Simple one-level [include] expansion from printer.cfg
    if [[ -f "$base/printer.cfg" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" =~ ^[[:space:]]*\[include[[:space:]]+([^]]+)\] ]] || continue
            inc="${BASH_REMATCH[1]%%#*}"
            inc="${inc#"${inc%%[![:space:]]*}"}"
            inc="${inc%"${inc##*[![:space:]]}"}"
            [[ -z "$inc" ]] && continue
            # Unquoted on purpose: include lines may hold globs
            for f in "$base"/$inc; do
                [[ -f "$f" ]] && out+=("$f")
            done
        done <"$base/printer.cfg"
    fi
    # Legacy layout
    [[ -f "${BASEDIR}/klipper_config/printer.cfg" ]] && out+=("${BASEDIR}/klipper_config/printer.cfg")
    ((${#out[@]})) || return 0
    printf '%s\n' "${out[@]}" | awk '!seen[$0]++'
}

# Parse [mcu cartographer] / [mcu scanner] blocks from klippy.log and the config files in ONE
# python run. Within a file the last value wins (klippy.log holds several config dumps); across
# files the first file that has a value wins (the log reflects what Klipper actually loaded).
gather_cartographer_identity() {
    local -a files=()
    local f log tag val
    CARTO_SERIAL=""
    CARTO_CANBUS=""
    CARTO_MCU_SECTION=""
    FWU_KLIPPY_LOG_PATH=""
    FWU_MCU_SECTION_FILES=()

    log="$(find_klippy_log 2>/dev/null || true)"
    if [[ -n "$log" ]]; then
        FWU_KLIPPY_LOG_PATH="$log"
        files+=("$log")
    fi
    while IFS= read -r f; do
        [[ -n "$f" ]] && files+=("$f")
    done < <(collect_cartographer_config_files)
    ((${#files[@]})) || return 0

    while IFS='|' read -r tag val; do
        case "$tag" in
            CANBUS) CARTO_CANBUS="$val" ;;
            SECTION) CARTO_MCU_SECTION="$val" ;;
            SERIAL) CARTO_SERIAL="$val" ;;
            HAS) FWU_MCU_SECTION_FILES+=("$val") ;;
        esac
    done < <(
        python3 - "${files[@]}" <<'PY'
import re
import sys

HDR = re.compile(r"^\s*\[mcu\s+(cartographer|scanner)\]", re.I)
# re.search, not re.match: klippy.log lines can carry a prefix before the key.
CANBUS = re.compile(r"canbus_uuid\s*[:=]\s*([^\s#]+)", re.I)
SERIAL = re.compile(r"serial\s*[:=]\s*(.+)$", re.I)

found = {}
for path in sys.argv[1:]:
    canbus = serial = section = current = None
    in_block = has_section = False
    try:
        with open(path, "r", errors="replace") as fh:
            for line in fh:
                if "[" not in line and not in_block:
                    continue
                raw = line.rstrip("\r\n")
                s = raw.strip()
                m = HDR.match(s)
                if m:
                    current = m.group(1).lower()
                    in_block = has_section = True
                    continue
                # "=====" ends the config copy in klippy.log; CONFIG_SERIAL=y further on is not a serial
                if s.startswith(("[", "=====")):
                    in_block = False
                    continue
                if not in_block or not s or s.startswith("#"):
                    continue
                m = CANBUS.search(raw)
                if m:
                    canbus, section = m.group(1).strip(), current
                    continue
                m = SERIAL.search(raw)
                if m:
                    serial = m.group(1).split("#")[0].strip().strip('"').strip("'")
                    # Preserve the MCU section for USB Moonraker queries.
                    # CAN takes precedence when both identifiers are present.
                    if not canbus:
                        section = current
    except OSError:
        continue
    if has_section:
        print("HAS|" + path)
    for key, val in (("CANBUS", canbus), ("SECTION", section), ("SERIAL", serial)):
        if val and key not in found:
            found[key] = val
            print(key + "|" + val)
PY
    )
}

# Fallback for when klippy.log and the config name no probe: look at what is plugged in.
#   FWU_USB_SCAN  by_id    - a running Cartographer in /dev/serial/by-id (CARTO_SERIAL is set to it)
#                 katapult - a probe-type MCU sitting in the Katapult bootloader (CARTO_SERIAL set)
#                 klipper  - the only generically named STM32G431 Klipper device, which may be a
#                            V4 on 6.3.0 firmware (CARTO_SERIAL set). With several of them none
#                            is picked; FWU_GENERIC_COUNT says how many there were.
#   FWU_DFU_DEVICE         - the lsusb line of an STM32 in DFU mode (0483:df11), if there is one
scan_usb_for_probe() {
    local dev d f generic=""
    FWU_USB_SCAN=""
    FWU_DFU_DEVICE=""
    FWU_GENERIC_COUNT=0

    dev="$(_find_by_id '^usb-Cartographer' || true)"
    if [[ -n "$dev" ]]; then
        FWU_USB_SCAN="by_id"
    else
        dev="$(_find_by_id '^usb-katapult_stm32(f042|g431|g474)' || true)"
        if [[ -n "$dev" ]]; then
            FWU_USB_SCAN="katapult"
        else
            for f in /dev/serial/by-id/*; do
                if [[ -e "$f" ]] && _is_generic_usb_name "$f"; then
                    generic="$f"
                    FWU_GENERIC_COUNT=$((FWU_GENERIC_COUNT + 1))
                fi
            done
            if ((FWU_GENERIC_COUNT == 1)); then
                dev="$generic"
                FWU_USB_SCAN="klipper"
            fi
        fi
    fi
    [[ -n "$dev" ]] && CARTO_SERIAL="$dev"

    FWU_DFU_DEVICE="$(_dfu_devices | head -n 1 || true)"
}

# One line per STM32 in DFU mode (0483:df11), in lsusb form: "Bus 001 Device 009: ID 0483:df11 ..."
_dfu_devices() {
    local d
    if command -v lsusb >/dev/null 2>&1; then
        lsusb -d 0483:df11 2>/dev/null || true
        return 0
    fi
    # No lsusb (some buildroot hosts): read the same ids from sysfs
    for d in /sys/bus/usb/devices/*; do
        [[ -r "$d/idVendor" && -r "$d/idProduct" ]] || continue
        if [[ "$(<"$d/idVendor")" == 0483 && "$(<"$d/idProduct")" == df11 ]]; then
            printf 'Bus %03d Device %03d: ID 0483:df11 STM32 device in DFU mode\n' \
                "$((10#$(<"$d/busnum")))" "$((10#$(<"$d/devnum")))"
        fi
    done
}

# GET $1; succeed (body in _API_JSON) only for a 200 that looks like a Cartographer device record
query_cartographer_api() {
    local out re='"(serial_number|device_uuid|mcu_type|firmware_version)"'
    _API_JSON=""
    out="$(curl -sS -w '\n%{http_code}' --connect-timeout 10 --max-time 25 "$1" 2>/dev/null)" || return 1
    [[ "${out##*$'\n'}" == 200 ]] || return 1
    out="${out%$'\n'*}"
    [[ "$out" =~ $re ]] || return 1
    _API_JSON="$out"
}

# Call Moonraker: _moonraker <path> [curl args...]; body in _MOON_JSON. The address that answers
# is remembered in _MOON_BASE so later calls go straight to it.
_moonraker() {
    local path="$1" base out
    shift
    _MOON_JSON=""
    # Moonraker's own port first; port 80 only works behind the usual nginx proxy
    for base in ${_MOON_BASE:-http://127.0.0.1:7125 http://localhost:7125 http://127.0.0.1 http://localhost}; do
        out="$(curl -sS -w '\n%{http_code}' --connect-timeout 2 --max-time 8 "$@" "${base}${path}" 2>/dev/null)" || continue
        [[ "${out##*$'\n'}" == 200 ]] || continue
        out="${out%$'\n'*}"
        [[ "$out" == *'"result"'* ]] || continue
        _MOON_BASE="$base"
        _MOON_JSON="$out"
        return 0
    done
    return 1
}

# Moonraker objects/query for "mcu cartographer" | "mcu scanner"; body in _MOON_JSON
query_moonraker_mcu_object() {
    if [[ "${1:-}" == scanner ]]; then
        _moonraker "/printer/objects/query?mcu%20scanner"
    else
        _moonraker "/printer/objects/query?mcu%20cartographer"
    fi
}

# After an update Klipper must reconnect to the probe. Offer FIRMWARE_RESTART, but never without
# asking: it aborts a print that is running.
offer_firmware_restart() {
    local state="" re='"state"[[:space:]]*:[[:space:]]*"([^"]*)"'
    echo ""
    if ! _moonraker "/printer/objects/query?print_stats"; then
        echo "  Moonraker is not reachable, so Klipper could not be restarted from here."
        echo "  Run FIRMWARE_RESTART from your printer's console to start using the new firmware."
        return 0
    fi
    if [[ "$_MOON_JSON" =~ $re ]]; then state="${BASH_REMATCH[1]}"; fi

    echo "  Klipper needs a FIRMWARE_RESTART to start using the new probe firmware."
    if [[ "$state" == printing || "$state" == paused ]]; then
        echo "${C_RED}${C_BOLD}  WARNING: a print is in progress (${state}). A firmware restart will abort it.${C_RESET}"
        _ask "  Restart Klipper anyway? Type YES to abort the print and restart: "
        if [[ "$REPLY" != YES ]]; then
            echo "  Not restarted. Run FIRMWARE_RESTART from the console when the print has finished."
            return 0
        fi
    else
        echo "${C_RED}  This stops anything the printer is doing, including a print in progress.${C_RESET}"
        _ask "  Run FIRMWARE_RESTART now? [y/N] "
        if [[ "$REPLY" != [Yy]* ]]; then
            echo "  Not restarted. Run FIRMWARE_RESTART from the console when you are ready."
            return 0
        fi
    fi

    if _moonraker "/printer/firmware_restart" -X POST; then
        echo "  FIRMWARE_RESTART sent; Klipper is restarting."
    else
        echo "  Could not send FIRMWARE_RESTART. Run it from your printer's console."
    fi
}

detect_probe() {
    local moon_kind="cartographer" raw="" re
    DETECTED_PROBE="unknown"
    FWU_V4_VIA=""
    FWU_PROBE_NAMED="no"
    FWU_CANBUS_FREQUENCY=""
    CURRENTFW=""

    gather_cartographer_identity
    [[ "$CARTO_MCU_SECTION" == scanner ]] && moon_kind="scanner"

    # Nothing in the log or config: fall back to what is actually plugged in
    FWU_USB_SCAN=""
    FWU_DFU_DEVICE=""
    FWU_GENERIC_USB=""
    FWU_GENERIC_COUNT=0
    if [[ -z "$CARTO_SERIAL" && -z "$CARTO_CANBUS" ]]; then scan_usb_for_probe; fi
    if [[ -z "$CARTO_CANBUS" && -n "$CARTO_SERIAL" ]] && _is_generic_usb_name "$CARTO_SERIAL"; then
        FWU_GENERIC_USB="yes"
    fi

    # The Cartographer3D API knows every V4 (and cannot tell a C36 from one) by USB device name or CAN uuid
    if [[ -n "$CARTO_SERIAL" && "$FWU_USB_SCAN" != katapult ]] &&
        query_cartographer_api "${_API_BASE}/$(_urlencode "$(device_name_from_serial_path "$CARTO_SERIAL")")?update=1"; then
        DETECTED_PROBE="v4"
        FWU_V4_VIA="api_usb"
    elif [[ -n "$CARTO_CANBUS" ]] &&
        query_cartographer_api "${_API_UUID_BASE}/$(_urlencode "$CARTO_CANBUS")?update=1"; then
        DETECTED_PROBE="v4"
        FWU_V4_VIA="api_uuid"
    fi

    # Moonraker: running firmware version, CAN bus speed, and MCU type as the fallback probe check
    query_moonraker_mcu_object "$moon_kind" || true
    re='"CANBUS_FREQUENCY"[[:space:]]*:[[:space:]]*([0-9]+)'
    [[ "$_MOON_JSON" =~ $re ]] && FWU_CANBUS_FREQUENCY="${BASH_REMATCH[1]}"
    re='"mcu_version"[[:space:]]*:[[:space:]]*"([^"]*)"'
    if [[ "$_MOON_JSON" =~ $re ]]; then
        raw="${BASH_REMATCH[1]}"
        if [[ "$raw" =~ ([0-9]+\.[0-9]+\.[0-9]+) || "$raw" =~ ([0-9]+\.[0-9]+) ]]; then
            CURRENTFW="${BASH_REMATCH[1]}"
        fi
    fi

    if [[ "$DETECTED_PROBE" == unknown ]]; then
        shopt -s nocasematch
        if [[ "$_MOON_JSON" == *stm32f042x6* ]]; then
            DETECTED_PROBE="v3"
        elif [[ "$_MOON_JSON" == *stm32g431* || "$_MOON_JSON" == *stm32g474* ]]; then
            DETECTED_PROBE="v4"
            FWU_V4_VIA="moonraker"
        fi
        shopt -u nocasematch
    fi

    # A device found by the USB scan carries its MCU type in its name
    if [[ "$DETECTED_PROBE" == unknown && (-n "$FWU_USB_SCAN" || "$FWU_GENERIC_USB" == yes) ]]; then
        shopt -s nocasematch
        if [[ "${CARTO_SERIAL##*/}" == *stm32f042* ]]; then
            DETECTED_PROBE="v3"
            FWU_V4_VIA="usb_name"
        elif [[ "${CARTO_SERIAL##*/}" == *stm32g431* || "${CARTO_SERIAL##*/}" == *stm32g474* ]]; then
            DETECTED_PROBE="v4"
            FWU_V4_VIA="usb_name"
        fi
        shopt -u nocasematch
    fi

    # Same processor, different probe: the name of the running firmware decides (V4 5.x was "HT").
    # V4 6.3.0 names neither, so it stays undecided and the user is asked.
    if [[ "$DETECTED_PROBE" == v4 ]]; then
        shopt -s nocasematch
        re='(^|[^[:alnum:]])(C36|V4|HT)([^[:alnum:]]|$)'
        if [[ "$raw" =~ $re ]]; then
            FWU_PROBE_NAMED="yes"
            if [[ "${BASH_REMATCH[2]}" == c36 ]]; then DETECTED_PROBE="c36"; fi
        fi
        shopt -u nocasematch
    fi

    # C36 firmware also has its own USB name (usb-CartographerC36_...)
    if [[ "$FWU_PROBE_NAMED" != yes && ("$DETECTED_PROBE" == v4 || "$DETECTED_PROBE" == unknown) ]] &&
        [[ "$(_probe_from_usb_name "${CARTO_SERIAL##*/}")" == c36 ]]; then
        DETECTED_PROBE="c36"
        FWU_PROBE_NAMED="yes"
        FWU_V4_VIA="c36_usb_name"
    fi

    # CAN vs USB from Klipper config (canbus_uuid wins over serial)
    FWU_PROTOCOL="unknown"
    FWU_CAN_SPEED=""
    FWU_CAN_SPEED_ASSUMED="no"
    if [[ -n "$CARTO_CANBUS" ]]; then
        FWU_PROTOCOL="CAN"
        case "$FWU_CANBUS_FREQUENCY" in
            250000 | 500000 | 1000000) FWU_CAN_SPEED="$FWU_CANBUS_FREQUENCY" ;;
            *)
                FWU_CAN_SPEED="1000000"
                FWU_CAN_SPEED_ASSUMED="yes"
                ;;
        esac
    elif [[ -n "$CARTO_SERIAL" ]]; then
        FWU_PROTOCOL="USB"
    fi
}

# ----------------------------------------------------------------------------------------
# Plugin version + firmware table
# ----------------------------------------------------------------------------------------

detect_cartographer_plugin_version() {
    local raw=""
    FWU_PLUGIN_VERSION_RAW=""
    FWU_PLUGIN_TRIPLET=""
    # Package metadata lookup is far quicker than "pip list"; keep pip as the fallback
    if [[ -x "$KLIPPY_PY" ]]; then
        raw="$("$KLIPPY_PY" -c 'from importlib.metadata import version; print(version("cartographer3d-plugin"))' 2>/dev/null || true)"
    fi
    if [[ -z "$raw" && -x "${KLIPPY_ENV}/bin/pip" ]]; then
        raw="$("${KLIPPY_ENV}/bin/pip" list 2>/dev/null | awk 'tolower($1) == "cartographer3d-plugin" { print $NF; exit }' || true)"
    fi
    [[ -n "$raw" ]] || return 0
    FWU_PLUGIN_VERSION_RAW="$raw"
    if [[ "$raw" =~ ^([0-9]+\.[0-9]+\.[0-9]+) ]]; then FWU_PLUGIN_TRIPLET="${BASH_REMATCH[1]}"; fi
}

# Which images load_firmware_rows reads: "Update" (firmware only, flashed through Katapult) or
# "DFU" (combined Katapult + Cartographer images, flashed with dfu-util)
FWU_PROCESS="Update"

# Read firmware_list.csv once: every FWU_PROCESS row for DETECTED_PROBE / FWU_PROTOCOL / FWU_CAN_SPEED
# (on a K1-type host USB updates are limited to the Lite build), newest version first.
load_firmware_rows() {
    local v k p m last=""
    FW_VER=() FW_KIND=() FW_PATH=() FW_MIN=() FWU_VERSIONS=()
    [[ -f "$_CSV" ]] || return 1
    while IFS='|' read -r v k p m; do
        [[ -n "$v" && -n "$p" ]] || continue
        FW_VER+=("$v")
        FW_KIND+=("$k")
        FW_PATH+=("$p")
        FW_MIN+=("$m")
        [[ "$v" != "$last" ]] && FWU_VERSIONS+=("$v")
        last="$v"
    done < <(
        python3 - "$_CSV" "$DETECTED_PROBE" "$FWU_PROTOCOL" "${FWU_CAN_SPEED:-}" "$FWU_USB_BUILD" "$FWU_PROCESS" <<'PY'
import csv
import sys

path, probe, proto, can_speed, usb_build, process = sys.argv[1:7]
kind = "Cartographer + Katapult" if process == "DFU" else "Cartographer"


def vtuple(s):
    try:
        return tuple(int(p) for p in s.split(".")[:3])
    except ValueError:
        return None


rows = []
try:
    with open(path, newline="", encoding="utf-8") as f:
        for row in csv.DictReader(f):
            def g(key):
                return (row.get(key) or "").strip()

            if (g("process"), g("firmware_type"), g("probe_version"), g("protocol")) != (
                process, kind, probe, proto):
                continue
            speed = g("can_speed")
            if (speed != can_speed) if proto == "CAN" else bool(speed):
                continue
            lite = g("is_lite").lower() in ("yes", "true", "1", "y")
            if process != "DFU" and proto == "USB" and usb_build == "lite" and not lite:
                continue
            need = vtuple(g("min_plugin_version")) if g("min_plugin_version") else None
            rows.append((
                vtuple(g("firmware_version")) or (0, 0, 0),
                g("firmware_version"),
                "lite" if lite else "full",
                g("filepath"),
                ".".join(str(x) for x in need) if need else "",
            ))
except OSError:
    sys.exit(0)

rows.sort(key=lambda r: r[3])
rows.sort(key=lambda r: r[0], reverse=True)
for r in rows:
    print("|".join(r[1:]))
PY
    )
    ((${#FW_VER[@]}))
}

# Highest min_plugin_version among the rows of version $1 -> FWU_NEED_PLUGIN (empty = no requirement)
_plugin_requirement_for() {
    local i
    FWU_NEED_PLUGIN=""
    for i in "${!FW_VER[@]}"; do
        [[ "${FW_VER[i]}" == "$1" && -n "${FW_MIN[i]}" ]] || continue
        if [[ -z "$FWU_NEED_PLUGIN" ]] || ! _ver_ge "$FWU_NEED_PLUGIN" "${FW_MIN[i]}"; then
            FWU_NEED_PLUGIN="${FW_MIN[i]}"
        fi
    done
}

_plugin_satisfies() { # $1 = required X.Y.Z (empty = anything goes)
    # A DFU recovery is not held back by the plugin: the requirement is shown before flashing instead
    [[ "$FWU_PROCESS" == DFU ]] && return 0
    [[ -z "$1" ]] && return 0
    [[ -n "$FWU_PLUGIN_TRIPLET" ]] && _ver_ge "$FWU_PLUGIN_TRIPLET" "$1"
}

# If the chosen firmware needs a newer cartographer3d-plugin than is installed, upgrade it.
maybe_upgrade_plugin() {
    local pip_exe="${KLIPPY_ENV}/bin/pip"
    _plugin_requirement_for "$FWU_FW_VERSION_CHOSEN"
    _plugin_satisfies "$FWU_NEED_PLUGIN" && return 0

    echo ""
    echo "  Firmware ${FWU_FW_VERSION_CHOSEN} needs cartographer3d-plugin ${FWU_NEED_PLUGIN} or newer (see min_plugin_version in firmware_list.csv)."
    echo "  Upgrading cartographer3d-plugin in $KLIPPY_ENV now:"
    echo "    ${pip_exe} install --upgrade cartographer3d-plugin"
    echo ""
    if [[ ! -x "$pip_exe" ]]; then
        echo "  ERROR: ${pip_exe} not found or not executable. Install or upgrade the plugin manually, then re-run this script."
        return 0
    fi
    if ! "$pip_exe" install --upgrade cartographer3d-plugin; then
        echo "  WARNING: pip install failed. Fix the error above or upgrade the plugin manually, then retry."
    fi
    detect_cartographer_plugin_version
}

# Full / Lite files for version $1 that the installed plugin can drive -> FWU_REC_FULL_PATH / FWU_REC_LITE_PATH
_select_builds_for_version() {
    local i
    FWU_REC_FULL_PATH=""
    FWU_REC_LITE_PATH=""
    for i in "${!FW_VER[@]}"; do
        [[ "${FW_VER[i]}" == "$1" ]] || continue
        _plugin_satisfies "${FW_MIN[i]}" || continue
        if [[ "${FW_KIND[i]}" == lite ]]; then
            [[ -z "$FWU_REC_LITE_PATH" ]] && FWU_REC_LITE_PATH="${FW_PATH[i]}"
        else
            [[ -z "$FWU_REC_FULL_PATH" ]] && FWU_REC_FULL_PATH="${FW_PATH[i]}"
        fi
    done
    [[ -n "$FWU_REC_FULL_PATH" || -n "$FWU_REC_LITE_PATH" ]]
}

# ----------------------------------------------------------------------------------------
# Screens
# ----------------------------------------------------------------------------------------

show_welcome() {
    _clear
    box_open 'Welcome to the Cartographer3D Update Script'
    box_row
    box_row '  This process updates firmware on your Cartographer probe.'
    box_row '  Please read each screen fully and follow the instructions.'
    box_row
    box_rule
    echo ""
}

_box_current_fw_row() {
    if [[ -n "$CURRENTFW" ]]; then
        box_row "  Current firmware (running): ${C_RED}${CURRENTFW}${C_BODY}"
    else
        box_row "  Current firmware (running): not reported"
    fi
}

show_probe_detection() {
    local n=${#FWU_MCU_SECTION_FILES[@]}
    _clear
    box_open 'Detecting your probe'
    box_row

    if [[ -n "$FWU_KLIPPY_LOG_PATH" ]]; then
        box_row '  Klippy log: found'
        box_row "  $(_trunc "$FWU_KLIPPY_LOG_PATH" $((_BOX_INNER - 2)))"
    else
        box_row '  Klippy log: not found'
        box_row '  (searched under $BASEDIR, printer_data/logs, ...)'
    fi
    box_row

    if ((n > 0)); then
        box_row '  [mcu cartographer] / [mcu scanner]: found'
        box_row "  $(_trunc "${FWU_MCU_SECTION_FILES[0]}" $((_BOX_INNER - 2)))"
        if ((n > 1)); then box_row "  (+ $((n - 1)) more file(s))"; fi
    else
        box_row '  [mcu cartographer] / [mcu scanner]: not found'
        box_row '  (in scanned klippy.log + config files)'
    fi
    box_row

    if [[ -n "$CARTO_CANBUS" ]]; then
        box_row "  Parsed canbus_uuid: $(_trunc "$CARTO_CANBUS" $((_BOX_INNER - 22)))"
    fi
    if [[ -n "$CARTO_SERIAL" && -z "$FWU_USB_SCAN" ]]; then
        box_row "  Parsed serial: $(_trunc "$CARTO_SERIAL" $((_BOX_INNER - 18)))"
    fi
    if [[ -n "$CARTO_CANBUS" || (-n "$CARTO_SERIAL" && -z "$FWU_USB_SCAN") ]]; then box_row; fi

    if [[ -z "$CARTO_CANBUS" && (-n "$FWU_USB_SCAN" || -z "$CARTO_SERIAL") ]]; then
        box_row '  Nothing in the log or config, so checked USB instead:'
        case "$FWU_USB_SCAN" in
            by_id)
                box_row '  /dev/serial/by-id: Cartographer found'
                box_row "  $(_trunc "${CARTO_SERIAL##*/}" $((_BOX_INNER - 2)))"
                ;;
            katapult)
                box_row '  /dev/serial/by-id: probe in the Katapult bootloader'
                box_row "  $(_trunc "${CARTO_SERIAL##*/}" $((_BOX_INNER - 2)))"
                ;;
            klipper)
                box_row '  /dev/serial/by-id: possible Cartographer V4 (generic name)'
                box_row "  $(_trunc "${CARTO_SERIAL##*/}" $((_BOX_INNER - 2)))"
                ;;
            *)
                box_row '  /dev/serial/by-id: no Cartographer or Katapult device'
                if ((FWU_GENERIC_COUNT > 1)); then
                    box_text "${FWU_GENERIC_COUNT} devices named usb-Klipper_stm32g431... are connected. One may be a Cartographer V4 on 6.3.0 firmware, but there is no telling which, so none was picked. Put the probe's serial: in [mcu cartographer] and run this again."
                fi
                ;;
        esac
        if [[ -n "$FWU_DFU_DEVICE" ]]; then
            box_row "${C_RED}  lsusb: a device in DFU mode is connected (0483:df11)${C_BODY}"
        else
            box_row '  lsusb: no device in DFU mode'
        fi
        box_row
    fi

    if [[ -n "$CARTO_CANBUS" && -n "$FWU_CANBUS_FREQUENCY" ]]; then
        box_row "  CAN bus frequency (from Moonraker): ${FWU_CANBUS_FREQUENCY} Hz"
        box_row
    fi

    if [[ "$FWU_PROTOCOL" == CAN ]]; then
        box_row "  Link for firmware lookup: CAN @ ${FWU_CAN_SPEED:-?} baud"
        if [[ "$FWU_CAN_SPEED_ASSUMED" == yes ]]; then
            box_row '  (Moonraker did not report CANBUS_FREQUENCY; using 1000000.)'
        fi
        box_row
    elif [[ "$FWU_PROTOCOL" == USB ]]; then
        box_row '  Link for firmware lookup: USB'
        box_row
    fi

    case "$DETECTED_PROBE" in
        v4 | c36)
            if [[ "$FWU_PROBE_NAMED" == yes ]]; then
                if [[ "$FWU_V4_VIA" == c36_usb_name ]]; then
                    box_row "  C36 detected (from its USB device name)."
                else
                    box_row "  ${DETECTED_PROBE^^} detected (from the name of its running firmware)."
                fi
            else
                box_row '  V4 or C36 detected. They have the same processor and the'
                box_row '  running firmware does not say which; you will be asked.'
            fi
            case "$FWU_V4_VIA" in
                moonraker) box_row '  Moonraker reports stm32g431 (V4 or C36).' ;;
                api_usb) box_row '  Cartographer3D API confirmed this USB device.' ;;
                usb_name) box_row '  The USB device name reports an STM32G4 (V4 or C36).' ;;
                api_uuid) ;;
                *) box_row '  Cartographer3D API confirmed registration.' ;;
            esac
            ;;
        v3)
            box_row '  V3 detected.'
            if [[ "$FWU_V4_VIA" == usb_name ]]; then
                box_row '  The USB device name reports MCU stm32f042x6.'
            else
                # Report the MCU section used for the Moonraker query.
                box_row "  Moonraker reports MCU stm32f042x6 for [mcu ${CARTO_MCU_SECTION:-cartographer}]."
            fi
            ;;
        *)
            box_row '  Could not determine probe type automatically.'
            box_row '  Check that klippy.log lists [mcu cartographer] or [mcu'
            box_row '  scanner], and Moonraker is reachable for USB probes.'
            if [[ -n "$FWU_DFU_DEVICE" ]]; then
                box_row
                box_text "A device in DFU mode is connected. If that is your probe, it cannot take a normal update, but it can be recovered: the next step offers to flash a combined Katapult + Cartographer image with dfu-util."
            fi
            ;;
    esac
    if [[ "$FWU_GENERIC_USB" == yes ]]; then
        box_row
        box_row "${C_RED}${C_BOLD}  WARNING: THIS MIGHT NOT BE YOUR PROBE${C_BODY}"
        box_text "Its USB name (usb-Klipper_stm32g431...) is the one Cartographer firmware 6.3.0 uses, but so does any other STM32G431 board running Klipper, such as a toolhead or mainboard. Flashing probe firmware to another board will stop it working."
        box_text "Only flash if you are sure this device is your Cartographer."
    fi
    box_row
    box_rule
    echo ""
}

# Let the user pick version + build for DETECTED_PROBE / FWU_PROTOCOL / FWU_CAN_SPEED.
# On success FWU_FW_SELECTED_PATH is set; it stays empty when nothing suitable exists.
choose_firmware() {
    local i n avail="" file
    FWU_FW_VERSION_CHOSEN=""
    FWU_FW_SELECTED_KIND=""
    FWU_FW_SELECTED_PATH=""
    FWU_CAN_INTERFACE="can0"

    _clear
    box_open 'Firmware recommendation'
    box_row

    if ! _known_probe "$DETECTED_PROBE"; then
        box_row '  Probe type is unknown; cannot pick a firmware file yet.'
        box_row
        box_rule
        echo ""
        return 0
    fi
    if [[ "$FWU_PROTOCOL" != CAN && "$FWU_PROTOCOL" != USB ]]; then
        box_row '  No canbus_uuid or serial found in config; protocol unknown.'
        box_row
        box_rule
        echo ""
        return 0
    fi

    if [[ "$FWU_PROTOCOL" == CAN ]]; then
        box_row "  Protocol: CAN  (${FWU_CAN_SPEED} baud)"
        if [[ "$FWU_CAN_SPEED_ASSUMED" == yes ]]; then
            box_row '  (Moonraker did not report CANBUS_FREQUENCY; using 1000000.)'
        fi
    else
        box_row '  Protocol: USB'
    fi
    box_row "  Probe: ${DETECTED_PROBE}"
    _box_current_fw_row
    box_row

    detect_cartographer_plugin_version
    if [[ -n "$FWU_PLUGIN_TRIPLET" ]]; then
        box_row "  Klipper cartographer3d-plugin: ${FWU_PLUGIN_TRIPLET} (${FWU_PLUGIN_VERSION_RAW})"
    elif [[ -n "$FWU_PLUGIN_VERSION_RAW" ]]; then
        box_row "  Klipper cartographer3d-plugin: ${FWU_PLUGIN_VERSION_RAW} (could not parse X.Y.Z)"
    elif [[ -x "$KLIPPY_PY" ]]; then
        box_row "  Klipper cartographer3d-plugin: not installed in $KLIPPY_ENV (upgrade from your plugin source)."
    else
        box_row "  Klipper cartographer3d-plugin: ${KLIPPY_PY} not found; detection skipped."
    fi
    box_row

    if ! load_firmware_rows; then
        box_row '  No matching firmware rows in firmware_list.csv for this probe and link.'
        box_row '  Check firmware_list.csv next to this script.'
        box_row
        box_rule
        echo ""
        return 0
    fi

    n=${#FWU_VERSIONS[@]}
    for ((i = 0; i < n; i++)); do avail+="${avail:+, }${FWU_VERSIONS[i]}"; done
    box_row "  Available versions: $(_trunc "$avail" $((_BOX_INNER - 22)))"
    box_row '  (newest listed first; you can choose below)'
    box_row
    box_rule
    echo ""

    if [[ "$FWU_PROTOCOL" == CAN && "$FWU_PROCESS" != DFU ]]; then
        echo "${C_ACCENT}  Linux CAN network (for flashing tools that use ip link / socketcan).${C_RESET}"
        echo "  Default is can0; use can1 or can2 if your adapter shows up that way."
        _ask "  CAN interface [can0]: "
        FWU_CAN_INTERFACE="$(_normalize_can_if "$REPLY")"
        echo "  Using CAN interface: ${FWU_CAN_INTERFACE}"
        echo ""
    fi

    echo "${C_ACCENT}  Choose firmware version: type the number for your option.${C_RESET}"
    echo ""
    echo "  Select firmware version:"
    for ((i = 0; i < n; i++)); do echo "    $((i + 1)) - ${FWU_VERSIONS[i]}"; done
    _ask "  Enter choice [1]: "
    i="${REPLY//[^0-9]/}"
    if [[ -z "$i" ]] || ((10#$i < 1 || 10#$i > n)); then i=1; fi
    FWU_FW_VERSION_CHOSEN="${FWU_VERSIONS[$((10#$i - 1))]}"

    maybe_upgrade_plugin

    if ! _select_builds_for_version "$FWU_FW_VERSION_CHOSEN"; then
        echo ""
        echo "  Firmware ${FWU_FW_VERSION_CHOSEN} still needs cartographer3d-plugin ${FWU_NEED_PLUGIN:-?} or newer (see min_plugin_version in firmware_list.csv)."
        echo "  Your Klipper env reports: ${FWU_PLUGIN_VERSION_RAW:-not detected}"
        echo "  Try: ${KLIPPY_ENV}/bin/pip install --upgrade cartographer3d-plugin"
        echo "  Check: ${KLIPPY_ENV}/bin/pip list | grep cartographer3d-plugin"
        echo ""
        return 0
    fi

    _clear
    box_open 'Firmware recommendation'
    box_row
    if [[ "$FWU_PROTOCOL" == CAN && "$FWU_PROCESS" == DFU ]]; then
        box_row "  Protocol: CAN @ ${FWU_CAN_SPEED} baud"
    elif [[ "$FWU_PROTOCOL" == CAN ]]; then
        box_row "  Protocol: CAN @ ${FWU_CAN_SPEED} baud, interface: ${FWU_CAN_INTERFACE}"
    else
        box_row '  Protocol: USB'
    fi
    box_row "  Probe: ${DETECTED_PROBE}   Firmware version: ${FWU_FW_VERSION_CHOSEN}"
    _box_current_fw_row
    box_row
    if [[ -n "$FWU_REC_FULL_PATH" ]]; then
        box_row '  Full build (default):'
        box_row "    ${C_VAL}$(_trunc "${FWU_REC_FULL_PATH##*/}")${C_BODY}"
    fi
    if [[ -n "$FWU_REC_LITE_PATH" ]]; then
        box_row '  Lite build:'
        box_row "    ${C_VAL}$(_trunc "${FWU_REC_LITE_PATH##*/}")${C_BODY}"
    fi
    box_row
    box_row '  Lite is for slower hosts: Raspberry Pi 2 class SBCs, or host MCUs'
    box_row '  such as Creality K1 / Qidi, where Full can overload the bus or CPU.'
    box_row
    box_rule
    echo ""

    if [[ -n "$FWU_REC_FULL_PATH" && -n "$FWU_REC_LITE_PATH" ]]; then
        echo "${C_ACCENT}  Choose build: type the number for your option.${C_RESET}"
        echo ""
        echo "  1 - Full (recommended). Full Klipper firmware; best for most Raspberry Pi and host PCs (default)."
        echo "  2 - Lite. For slower hosts: Pi 2-class SBCs, or host MCUs such as Creality K1 / Qidi, where Full can overload the bus or CPU."
        echo "  Build type:"
        _ask "  Enter choice [1]: "
        if [[ "$REPLY" == 2 ]]; then FWU_FW_SELECTED_KIND="lite"; else FWU_FW_SELECTED_KIND="full"; fi
    elif [[ -n "$FWU_REC_FULL_PATH" ]]; then
        FWU_FW_SELECTED_KIND="full"
        echo "  (Only a Full build exists for this probe, link, and version.)"
    else
        FWU_FW_SELECTED_KIND="lite"
        echo "  (Only a Lite-class build is listed for this combo.)"
    fi
    if [[ "$FWU_FW_SELECTED_KIND" == lite ]]; then
        FWU_FW_SELECTED_PATH="$FWU_REC_LITE_PATH"
    else
        FWU_FW_SELECTED_PATH="$FWU_REC_FULL_PATH"
    fi
    file="${FWU_FW_SELECTED_PATH##*/}"

    echo ""
    echo "  Selected: ${FWU_FW_SELECTED_KIND}  ->  ${file}"
    echo "  Relative path under firmware/: ${FWU_FW_SELECTED_PATH}"
    if [[ "$FWU_PROTOCOL" == CAN && "$FWU_PROCESS" != DFU ]]; then echo "  CAN interface for flashing: ${FWU_CAN_INTERFACE}"; fi
    echo ""
}

# Recap selections before flashing (only when a file was chosen).
show_flash_selection_summary() {
    local pv build
    case "$DETECTED_PROBE" in
        v3) pv="V3" ;;
        v4) pv="V4" ;;
        c36) pv="C36" ;;
        *) pv="Unknown" ;;
    esac
    if [[ "$FWU_FW_SELECTED_KIND" == lite ]]; then build="Lite"; else build="Full"; fi

    _clear
    box_open 'Your selections'
    box_row "  Flashing from ${C_RED}${CURRENTFW:-unknown}${C_BODY} to ${C_RED}${FWU_FW_VERSION_CHOSEN:-unknown}${C_BODY}"
    box_row
    box_row "  Probe version:      ${pv}"
    box_row "  Firmware version:   ${FWU_FW_VERSION_CHOSEN:-unknown}"
    if [[ "$FWU_PROTOCOL" == CAN ]]; then
        box_row "  Protocol:           CAN @ ${FWU_CAN_SPEED:-?} baud"
        if [[ "$FWU_CAN_SPEED_ASSUMED" == yes ]]; then
            box_row "  Baud rate assumed (Moonraker did not report CANBUS_FREQUENCY; using 1000000.)"
        fi
    else
        box_row "  Protocol:           USB"
    fi
    box_row "  Build:              ${build}"
    box_row
    box_row "${C_BOLD}  Recovery${C_BODY}"
    box_text "If the wrong firmware image is flashed, recovery is almost always possible by entering DFU mode and reflashing the correct file. Entering DFU can be awkward on some boards and may take several attempts; you will need a USB cable between this host and the probe."
    box_rule
    echo ""
}

# ----------------------------------------------------------------------------------------
# Flashing
# ----------------------------------------------------------------------------------------

# Locate Klipper's python and a Katapult flash tool; clone Katapult only if Klipper ships none.
resolve_flash_tools() {
    local t
    if [[ ! -x "$KLIPPY_PY" ]]; then
        _err "Klipper Python not found or not executable:" "$KLIPPY_PY"
        return 1
    fi
    FLASH_TOOL=""
    for t in \
        "${KLIPPER_DIR}/lib/canboot/flash_can.py" \
        "${KLIPPER_DIR}/lib/katapult/flashtool.py" \
        "${BASEDIR}/katapult/scripts/flashtool.py"; do
        if [[ -f "$t" ]]; then
            FLASH_TOOL="$t"
            return 0
        fi
    done
    echo "No Katapult flash tool found in Klipper; cloning Katapult into ${BASEDIR}/katapult ..."
    if git clone --depth 1 https://github.com/Arksine/katapult.git "${BASEDIR}/katapult" &&
        [[ -f "${BASEDIR}/katapult/scripts/flashtool.py" ]]; then
        FLASH_TOOL="${BASEDIR}/katapult/scripts/flashtool.py"
        return 0
    fi
    _err "Could not find flash_can.py or flashtool.py. Checked:" \
        "${KLIPPER_DIR}/lib/canboot/flash_can.py" \
        "${KLIPPER_DIR}/lib/katapult/flashtool.py" \
        "${BASEDIR}/katapult/scripts/flashtool.py"
    return 1
}

# Reboot the USB probe $1 (by-id path) into Katapult and wait for it -> KATAPULT_DEV.
# With no probe path, offers a device that is already sitting in Katapult (e.g. after a failed flash).
usb_enter_katapult() {
    local carto="${1:-}" serial i
    KATAPULT_DEV=""

    if [[ -z "$carto" ]]; then
        KATAPULT_DEV="$(_find_by_id katapult || true)"
        if [[ -z "$KATAPULT_DEV" ]]; then
            _err "No Cartographer probe found in /dev/serial/by-id/. Is it plugged in via USB?"
            return 1
        fi
        echo "No Cartographer USB device found, but this device is already in the Katapult bootloader:"
        echo "  ${KATAPULT_DEV}"
        _ask "Is this your probe, and should it be flashed? [y/N] "
        if [[ "$REPLY" != [Yy]* ]]; then
            KATAPULT_DEV=""
            return 1
        fi
        return 0
    fi

    if [[ ! -d "${KLIPPER_DIR}/scripts" ]]; then
        _err "Missing Klipper scripts directory:" "${KLIPPER_DIR}/scripts"
        return 1
    fi
    echo "Entering bootloader via flash_usb (Cartographer: ${carto##*/}) ..."
    (cd "${KLIPPER_DIR}/scripts" &&
        "$KLIPPY_PY" -c 'import sys, flash_usb as u; u.enter_bootloader(sys.argv[1])' "$carto") || {
        _err "enter_bootloader failed."
        return 1
    }

    echo "Waiting for Katapult device to appear ..."
    # Katapult keeps the chip serial, so prefer the device that matches this probe; only after a
    # few seconds accept any Katapult device.
    serial="${carto##*_}"
    for ((i = 1; i <= 30; i++)); do
        sleep 1
        KATAPULT_DEV="$(_find_by_id "katapult.*${serial}" || true)"
        if [[ -z "$KATAPULT_DEV" ]] && ((i >= 5)); then
            KATAPULT_DEV="$(_find_by_id katapult || true)"
        fi
        [[ -n "$KATAPULT_DEV" ]] && return 0
    done
    _err "No Katapult device in /dev/serial/by-id/ after bootloader (waited ~30s)."
    return 1
}

# _run_flash_tool <firmware.bin> <flash tool args...>
_run_flash_tool() {
    local bin="$1"
    shift
    "$KLIPPY_PY" "$FLASH_TOOL" -f "$bin" "$@" || {
        _err "${FLASH_TOOL##*/} failed."
        return 1
    }
}

# Flash the selected .bin with the Katapult flash tool (USB: enter bootloader first)
perform_firmware_flash() {
    local fw_bin uuid_hex carto
    if [[ -z "$FWU_FW_SELECTED_PATH" ]]; then
        echo "No firmware path selected; skipping flash."
        return 1
    fi
    fw_bin="${_FW_ROOT}/${FWU_FW_SELECTED_PATH}"
    if [[ ! -f "$fw_bin" ]]; then
        _err "Firmware file not found:" "$fw_bin"
        return 1
    fi
    resolve_flash_tools || return 1

    case "$FWU_PROTOCOL" in
        USB)
            if [[ "$FWU_GENERIC_USB" == yes && -e "$CARTO_SERIAL" ]]; then
                # Generic Klipper name (6.3.0 firmware): never flashed without an explicit YES
                echo "${C_RED}${C_BOLD}WARNING: this device MIGHT NOT be your probe.${C_RESET}"
                echo "  ${CARTO_SERIAL}"
                echo "  Its name does not say it is a Cartographer: any STM32G431 board running Klipper"
                echo "  (a toolhead board, a mainboard) is named the same way. Flashing probe firmware"
                echo "  to another board will stop that board working."
                _ask "  Only continue if you are sure. Type YES to flash this device: "
                if [[ "$REPLY" != YES ]]; then
                    echo "  Nothing was flashed."
                    return 1
                fi
                carto="$CARTO_SERIAL"
            else
                carto="$(_find_by_id cartographer || true)"
            fi
            usb_enter_katapult "$carto" || return 1
            echo "Flashing ${fw_bin##*/} via Katapult (${KATAPULT_DEV##*/}) ..."
            _run_flash_tool "$fw_bin" -d "$KATAPULT_DEV" || return 1
            ;;
        CAN)
            # No -d: the tool talks to Katapult on the CAN bus and needs -u <canbus uuid>.
            uuid_hex="$(_canbus_uuid_for_flash "$CARTO_CANBUS")"
            if [[ -n "$uuid_hex" ]]; then
                echo "Flashing ${fw_bin##*/} over CAN (interface ${FWU_CAN_INTERFACE}, uuid ${uuid_hex}) ..."
                echo "  (CAN probes do not need a Katapult device under /dev/serial/by-id/.)"
                _run_flash_tool "$fw_bin" -i "$FWU_CAN_INTERFACE" -u "$uuid_hex" || return 1
            else
                KATAPULT_DEV="$(_find_by_id katapult || true)"
                if [[ -z "$KATAPULT_DEV" ]]; then
                    _err "No canbus_uuid in Klipper config and no Katapult USB device in /dev/serial/by-id/." \
                        "For a probe on the CAN bus, ensure canbus_uuid is in printer.cfg so the flash tool can use -u." \
                        "Or connect a Katapult USB interface and try again."
                    return 1
                fi
                echo "Flashing ${fw_bin##*/} via Katapult USB (${KATAPULT_DEV##*/}) ..."
                echo "  (No canbus_uuid in config; using serial -d mode.)"
                _run_flash_tool "$fw_bin" -d "$KATAPULT_DEV" || return 1
            fi
            ;;
        *)
            _err "Protocol is not USB or CAN; cannot flash automatically."
            return 1
            ;;
    esac
    echo "${FLASH_TOOL##*/} finished."
}

# ----------------------------------------------------------------------------------------
# Thank you + optional anonymous usage report
# ----------------------------------------------------------------------------------------

show_thanks_and_optional_stats() {
    local protocol="$FWU_PROTOCOL" identifier="" firmware flavour baud="" probe="$DETECTED_PROBE"
    local -a args

    case "$protocol" in
        CAN)
            identifier="$(_canbus_uuid_for_flash "$CARTO_CANBUS")"
            baud="${FWU_CAN_SPEED:-$FWU_CANBUS_FREQUENCY}"
            ;;
        USB) identifier="$(device_name_from_serial_path "$CARTO_SERIAL")" ;;
    esac
    _known_probe "$probe" || probe="unknown"
    firmware="${FWU_FW_VERSION_CHOSEN:-unknown}"
    if [[ "$FWU_FW_SELECTED_KIND" == lite ]]; then flavour="Lite"; else flavour="Full"; fi

    if [[ -z "$identifier" ]]; then
        _clear
        box_open 'Thank you'
        box_text "Thank you for updating your Cartographer probe firmware."
        box_rule
        echo ""
        echo "  No anonymous report is available (need USB or CAN with serial / canbus_uuid from config)."
        echo ""
        return 0
    fi

    while true; do
        _clear
        box_open 'Thank you'
        box_text "Thank you for updating your Cartographer probe firmware."
        box_text "Optional anonymous usage report - see exactly what is sent below."
        box_text "Why this helps: we learn how many probes are in use and which firmware, USB vs CAN, and Full vs Lite are common - to focus support and testing."
        box_row "${C_BOLD}  What we send (one anonymous GET request)${C_BODY}"
        box_row "    protocol:      ${C_VAL}${protocol}${C_BODY}"
        box_row "    probe_version: ${C_VAL}${probe}${C_BODY}"
        box_row "    identifier:    ${C_VAL}$(_trunc "$identifier" $((_BOX_INNER - 20)))${C_BODY}"
        box_row "    firmware:      ${C_VAL}${firmware}${C_BODY}"
        box_row "    flavour:       ${C_VAL}${flavour}${C_BODY}"
        if [[ "$protocol" == CAN ]]; then
            box_row "    baudrate:      ${C_VAL}${baud:-(not set; omitted from request)}${C_BODY}"
        fi
        box_row "${C_BOLD}  What is not sent${C_BODY}"
        box_text "No Klipper config, printer name, location, or account details. Identifier above is an anonymous probe id. Aggregate stats only; never sold."
        box_rule
        echo ""
        echo "  Send anonymous report:"
        echo "    1 - Send the report above"
        echo "    2 - Do not send"
        _ask "  Enter 1 or 2: "
        if [[ "$REPLY" == 1 ]]; then break; fi
        if [[ "$REPLY" == 2 || "$_ASK_EOF" == 1 ]]; then
            echo "  Report not sent (you opted out)."
            echo ""
            return 0
        fi
    done

    args=(
        -sS -f -G "$_FWU_REPORT_BASE" -o /dev/null --connect-timeout 10 --max-time 25
        --data-urlencode "protocol=${protocol}"
        --data-urlencode "identifier=${identifier}"
        --data-urlencode "firmware=${firmware}"
        --data-urlencode "flavour=${flavour}"
        --data-urlencode "probe_version=${probe}"
    )
    if [[ -n "$baud" ]]; then args+=(--data-urlencode "baudrate=${baud}"); fi
    if curl "${args[@]}"; then
        echo "  Anonymous usage report sent, THANK YOU!"
    else
        echo "  Anonymous report could not be sent (network or server error)." >&2
    fi
    echo ""
}

# ----------------------------------------------------------------------------------------
# Flow 1: update the firmware on an installed probe
# ----------------------------------------------------------------------------------------

# A probe flashed from 6.3.0's generic USB name comes back as usb-Cartographer_..., and a C36 as
# usb-CartographerC36_..., which the serial: line in the Klipper config has to follow.
_report_new_usb_name() {
    local dev="" i serial=""
    # The chip serial stays the same, so another probe on this host is not mistaken for this one
    [[ "${CARTO_SERIAL##*/}" == usb-*_* ]] && serial="${CARTO_SERIAL##*_}"
    for ((i = 0; i < 10; i++)); do
        sleep 1
        dev="$(_find_by_id "^usb-Cartographer(C36)?_.*${serial}" || true)"
        [[ -n "$dev" ]] && break
    done
    [[ -n "$dev" && "$dev" != "$CARTO_SERIAL" ]] || return 0
    echo ""
    echo "${C_BOLD}  The probe has a new USB name with this firmware.${C_RESET} Before restarting Klipper, set"
    echo "  this in [mcu cartographer] / [mcu scanner]:"
    echo "    serial: ${dev}"
    CARTO_SERIAL="$dev"
}

# Settle V4 or C36 before any firmware is offered. A name found in the running firmware can still be
# corrected, because a C36 that was flashed with V4 firmware calls itself a V4.
_confirm_v4_or_c36() {
    local other="36"
    if [[ "$FWU_PROBE_NAMED" == yes ]]; then
        if [[ "$DETECTED_PROBE" == c36 ]]; then other="4"; fi
        _ask "Press Enter to continue with the ${DETECTED_PROBE^^}, or type ${other} if your probe is a $([[ $other == 4 ]] && echo V4 || echo C36): "
        if [[ "$REPLY" == "$other" ]]; then
            if [[ "$other" == 4 ]]; then DETECTED_PROBE="v4"; else DETECTED_PROBE="c36"; fi
        fi
    else
        _ask_v4_or_c36
    fi
}

run_update() {
    detect_probe
    show_probe_detection
    if [[ -n "$FWU_DFU_DEVICE" && "$FWU_PROTOCOL" == unknown ]]; then
        _ask "  Recover the device in DFU mode now? [y/N] "
        if [[ "$REPLY" == [Yy]* ]]; then
            run_dfu_flash
            return
        fi
    fi
    if [[ "$DETECTED_PROBE" == v4 || "$DETECTED_PROBE" == c36 ]]; then
        _confirm_v4_or_c36
    else
        _pause
    fi

    choose_firmware
    _pause
    [[ -n "$FWU_FW_SELECTED_PATH" ]] || return 0

    show_flash_selection_summary
    _ask "Flash the selected firmware now? [Y/n] "
    if [[ "$REPLY" == [Nn]* ]]; then
        echo "  Nothing was flashed."
        return 0
    fi
    echo ""
    _ask "Did you read the above information? [Y/n] "
    if [[ "$REPLY" == [Nn]* ]]; then
        echo "  Skipping flash (you indicated you had not read the information above)."
        return 0
    fi

    if ! perform_firmware_flash; then
        echo "Flashing did not complete; see the messages above. Nothing has been reported."
        return 1
    fi
    if [[ "$FWU_GENERIC_USB" == yes || ("$FWU_PROTOCOL" == USB && "$DETECTED_PROBE" == c36) ]]; then
        _report_new_usb_name
    fi
    offer_firmware_restart
    echo ""
    _pause
    show_thanks_and_optional_stats
}

# ----------------------------------------------------------------------------------------
# Flow 3: recover a probe that is in DFU mode (STM32 bootloader, 0483:df11) with dfu-util.
# DFU says nothing about what the board is, so the user confirms the probe type and picks
# how the probe will be connected; a combined Katapult + Cartographer image is then written.
# ----------------------------------------------------------------------------------------

# Flash size reported by the DFU device tells a V3 (STM32F042, 32 KB) from a V4 or C36 (STM32G431, 128 KB).
# Sets FWU_DFU_FLASH_KB and FWU_DFU_GUESS (v3 | g431 | empty). Uses DFU_SUDO.
_dfu_guess_probe() {
    local out re='/0x08000000/0*([0-9]+)\*0*([0-9]+)K'
    FWU_DFU_FLASH_KB=""
    FWU_DFU_GUESS=""
    out="$("${DFU_SUDO[@]}" dfu-util -l 2>/dev/null || true)"
    [[ "$out" =~ $re ]] || return 0
    FWU_DFU_FLASH_KB=$((10#${BASH_REMATCH[1]} * 10#${BASH_REMATCH[2]}))
    if ((FWU_DFU_FLASH_KB <= 32)); then
        FWU_DFU_GUESS="v3"
    elif ((FWU_DFU_FLASH_KB >= 64)); then
        FWU_DFU_GUESS="g431"
    fi
}

run_dfu_flash() {
    local -a lines=() links=() labels=()
    local line re='Bus ([0-9]+) Device ([0-9]+)' node="" i fw_bin out rc dev speed

    FWU_PROCESS="DFU"
    CURRENTFW=""
    _clear
    box_open 'Recover a probe in DFU mode'
    box_row
    box_text "DFU mode is the processor's built-in bootloader. It is how a probe is recovered when it no longer shows up as a Cartographer or Katapult device, for example after a failed or wrong flash."
    box_row
    box_text "This writes a combined Katapult + Cartographer image with dfu-util. It replaces everything on the probe, bootloader included."
    box_row
    box_rule
    echo ""

    if ! command -v dfu-util >/dev/null 2>&1; then
        _err "dfu-util is not installed. Install it and run this again:" "  sudo apt install dfu-util"
        return 1
    fi

    while true; do
        lines=()
        while IFS= read -r line; do
            [[ -n "$line" ]] && lines+=("$line")
        done < <(_dfu_devices)
        ((${#lines[@]} == 1)) && break
        if ((${#lines[@]} > 1)); then
            echo "  ${#lines[@]} devices in DFU mode are connected:"
            printf '    %s\n' "${lines[@]}"
            echo "  Unplug all but the probe so the right one is flashed."
        else
            echo "  No device in DFU mode (USB id 0483:df11) is connected."
            echo "  Put the probe in DFU mode and connect it to this host with a USB cable."
        fi
        _ask "  Press Enter to look again, or type q to stop: "
        if [[ "$REPLY" == [Qq]* || "$_ASK_EOF" == 1 ]]; then return 0; fi
        echo ""
    done
    echo "  Found: ${lines[0]}"
    echo ""

    # dfu-util needs write access to the USB device; that usually means root
    DFU_SUDO=()
    if [[ "${lines[0]}" =~ $re ]]; then node="/dev/bus/usb/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"; fi
    if ((EUID != 0)) && [[ -z "$node" || ! -w "$node" ]]; then
        echo "  dfu-util needs root for this USB device, so sudo may ask for your password."
        DFU_SUDO=(sudo)
    fi

    _dfu_guess_probe
    DETECTED_PROBE="unknown"
    echo "${C_RED}  Every STM32 board looks the same in DFU mode. Make sure this device is your Cartographer${C_RESET}"
    echo "${C_RED}  probe and not a mainboard or toolhead board.${C_RESET}"
    echo ""
    if [[ "$FWU_DFU_GUESS" == g431 ]]; then
        echo "  The device reports ${FWU_DFU_FLASH_KB} KB of flash, which matches a Cartographer V4 or C36."
        _ask_v4_or_c36
    elif [[ -n "$FWU_DFU_GUESS" ]]; then
        echo "  The device reports ${FWU_DFU_FLASH_KB} KB of flash, which matches a Cartographer ${FWU_DFU_GUESS^^}."
        _ask "  Is this device your Cartographer ${FWU_DFU_GUESS^^}? [y/N] "
        if [[ "$REPLY" != [Yy]* ]]; then
            echo "  Nothing was flashed."
            return 0
        fi
        DETECTED_PROBE="$FWU_DFU_GUESS"
    else
        echo "  The probe type could not be read from the device."
        _ask_probe_type
    fi
    if [[ "$DETECTED_PROBE" == unknown ]]; then
        echo "  Nothing was flashed."
        return 0
    fi
    echo ""

    # Offer only the connections firmware_list.csv has a DFU image for
    FWU_CAN_SPEED_ASSUMED="no"
    for i in USB: CAN:1000000 CAN:500000 CAN:250000; do
        FWU_PROTOCOL="${i%%:*}"
        FWU_CAN_SPEED="${i#*:}"
        load_firmware_rows || continue
        links+=("$i")
        if [[ "$FWU_PROTOCOL" == USB ]]; then labels+=("USB"); else labels+=("CAN at ${FWU_CAN_SPEED} baud"); fi
    done
    if ((${#links[@]} == 0)); then
        _err "firmware_list.csv has no DFU image for a Cartographer ${DETECTED_PROBE^^}."
        return 1
    fi
    echo "  How will the probe be connected to the printer once it is flashed?"
    for i in "${!links[@]}"; do echo "    $((i + 1)) - ${labels[i]}"; done
    while true; do
        _ask "  Enter choice: "
        [[ "$_ASK_EOF" == 1 ]] && return 0
        i="${REPLY//[^0-9]/}"
        [[ -n "$i" ]] && ((10#$i >= 1 && 10#$i <= ${#links[@]})) && break
    done
    i="${links[$((10#$i - 1))]}"
    FWU_PROTOCOL="${i%%:*}"
    FWU_CAN_SPEED="${i#*:}"

    choose_firmware
    [[ -n "$FWU_FW_SELECTED_PATH" ]] || return 0
    fw_bin="${_FW_ROOT}/${FWU_FW_SELECTED_PATH}"
    if [[ ! -f "$fw_bin" ]]; then
        _err "Firmware file not found:" "$fw_bin"
        return 1
    fi

    _clear
    box_open 'Check before flashing'
    box_row
    box_row "  Device:     $(_trunc "${lines[0]}" $((_BOX_INNER - 14)))"
    box_row "  Probe:      Cartographer ${DETECTED_PROBE^^}"
    if [[ "$FWU_PROTOCOL" == CAN ]]; then
        box_row "  Connection: CAN at ${FWU_CAN_SPEED} baud"
    else
        box_row '  Connection: USB'
    fi
    box_row "  Firmware:   ${FWU_FW_VERSION_CHOSEN} (${FWU_FW_SELECTED_KIND:-full})"
    box_row "  File:       ${C_VAL}$(_trunc "${fw_bin##*/}" $((_BOX_INNER - 14)))${C_BODY}"
    box_row
    _plugin_requirement_for "$FWU_FW_VERSION_CHOSEN"
    if [[ -n "$FWU_NEED_PLUGIN" ]]; then
        box_text "Klipper needs cartographer3d-plugin ${FWU_NEED_PLUGIN} or newer to use this firmware (found: ${FWU_PLUGIN_VERSION_RAW:-none})."
        box_row
    fi
    box_text "Everything on the device is replaced, including its bootloader. If this goes wrong, put the probe back in DFU mode and run this again."
    box_row
    box_rule
    echo ""
    _ask "  Flash this image to the device in DFU mode? [y/N] "
    if [[ "$REPLY" != [Yy]* ]]; then
        echo "  Nothing was flashed."
        return 0
    fi

    echo ""
    echo "  ${DFU_SUDO[*]:+${DFU_SUDO[*]} }dfu-util -d 0483:df11 -R -a 0 -s 0x08000000:leave -D ${fw_bin}"
    echo ""
    out="$(mktemp)"
    rc=0
    # The probe has no by-id name in DFU mode: afterwards it is the one that is not in this list
    local before mcu="stm32g4"
    before="$(_list_by_id)"
    if [[ "$DETECTED_PROBE" == v3 ]]; then mcu="stm32f042"; fi
    "${DFU_SUDO[@]}" dfu-util -d 0483:df11 -R -a 0 -s 0x08000000:leave -D "$fw_bin" 2>&1 | tee "$out" || rc=$?
    # ":leave" makes some chips drop off the bus before dfu-util reads the final status, which it
    # reports as an error even though the image is written; trust its own "downloaded" line.
    if ((rc != 0)) && ! grep -q 'File downloaded successfully' "$out"; then
        rm -f "$out"
        _err "dfu-util did not finish. The probe has not been flashed correctly;" \
            "leave it in DFU mode (or put it back) and try again."
        return 1
    fi
    rm -f "$out"

    echo ""
    dev=""
    if [[ "$FWU_PROTOCOL" == USB ]]; then
        echo "${C_BOLD}  The image was written. Waiting for the probe to restart ...${C_RESET}"
        for ((i = 0; i < 10; i++)); do
            sleep 1
            dev="$(_find_new_by_id "$mcu" "$before" || true)"
            [[ -n "$dev" ]] && break
        done
    else
        echo "${C_BOLD}  The image was written.${C_RESET}"
    fi
    echo ""
    if [[ "$FWU_PROTOCOL" == USB ]]; then
        if [[ -n "$dev" ]]; then
            echo "  The probe is back on USB as:"
            echo "    ${dev}"
            echo "  Check the serial: line in [mcu cartographer] / [mcu scanner] matches it."
        else
            echo "  The probe has not shown up on USB yet. Unplug it and plug it back in, then check"
            echo "  /dev/serial/by-id/ for a usb-Cartographer_ device."
        fi
        offer_firmware_restart
    else
        speed="$FWU_CAN_SPEED"
        echo "  The probe now talks CAN at ${speed} baud, so it will not show up on USB."
        echo "  Unplug it, wire it to your CAN bus, and put its canbus_uuid in [mcu cartographer]"
        echo "  or [mcu scanner]. Your CAN bus must run at ${speed} baud."
    fi
    echo ""
}

# ----------------------------------------------------------------------------------------
# Flow 2: change how a probe is connected, without DFU mode (the first half was v4_switch.sh)
#   USB -> CAN: 1. flash a Katapult deployer over USB - it replaces the bootloader with CAN Katapult
#               2. the user re-wires the probe for CAN
#               3. flash CAN firmware over the CAN bus
#   CAN -> USB: 1. flash a Katapult deployer over CAN - it replaces the bootloader with USB Katapult
#               2. the user connects the probe by USB
#               3. flash USB firmware through Katapult
# ----------------------------------------------------------------------------------------

# Katapult deployer for probe $1 (v3 | v4 | c36) and target $2 (usb | 1000000 | 500000 | 250000)
# -> full path in FWU_DEPLOYER; fails when there is none or the file is missing.
_deployer_for() {
    local f=""
    case "$1:$2" in
        v3:usb) f="v2-v3/katapult-deployer/katapult-deployer-usb.bin" ;;
        v3:1000000) f="v2-v3/katapult-deployer/katapult-deployer-1m.bin" ;;
        v3:500000) f="v2-v3/katapult-deployer/katapult-deployer-500k.bin" ;;
        v3:250000) f="v2-v3/katapult-deployer/katapult-deployer-250k.bin" ;;
        v4:usb) f="v4/katapult-deployer/katapult_deployer_v4_USB.bin" ;;
        v4:1000000) f="v4/katapult-deployer/katapult_deployer_v4_CAN_1M.bin" ;;
        v4:500000) f="v4/katapult-deployer/katapult_deployer_v4_CAN_500K.bin" ;;
        v4:250000) f="v4/katapult-deployer/katapult_deployer_v4_CAN_250K.bin" ;;
        c36:usb) f="c36/katapult-deployer/katapult_deployer_c36_USB.bin" ;;
        c36:1000000) f="c36/katapult-deployer/katapult_deployer_c36_CAN_1M.bin" ;;
        c36:500000) f="c36/katapult-deployer/katapult_deployer_c36_CAN_500K.bin" ;;
        c36:250000) f="c36/katapult-deployer/katapult_deployer_c36_CAN_250K.bin" ;;
    esac
    FWU_DEPLOYER=""
    [[ -n "$f" && -f "${_FW_ROOT}/${f}" ]] || return 1
    FWU_DEPLOYER="${_FW_ROOT}/${f}"
}

# Probe type from a USB device name: prints c36, v3, v4 (which may also be a C36) or nothing
_probe_from_usb_name() {
    shopt -s nocasematch
    if [[ "$1" == *CartographerC36_* ]]; then
        echo c36
    elif [[ "$1" == *stm32f042* ]]; then
        echo v3
    elif [[ "$1" == *stm32g431* || "$1" == *stm32g474* ]]; then
        echo v4
    fi
    shopt -u nocasematch
}

_known_probe() { [[ "$1" == v3 || "$1" == v4 || "$1" == c36 ]]; }

# Ask "V4 or C36?" -> DETECTED_PROBE (unknown when the user backs out)
_ask_v4_or_c36() {
    echo "  The V4 and the C36 have the same processor but need different firmware. Which is yours?"
    echo "    4  - Cartographer V4"
    echo "    36 - Cartographer C36"
    _ask "  Enter 4 or 36 (anything else stops): "
    case "$REPLY" in
        4) DETECTED_PROBE="v4" ;;
        36) DETECTED_PROBE="c36" ;;
        *) DETECTED_PROBE="unknown" ;;
    esac
}

# Ask "V3, V4 or C36?" -> DETECTED_PROBE (unknown when the user backs out)
_ask_probe_type() {
    echo "  Which probe is it?"
    echo "    3  - Cartographer V3"
    echo "    4  - Cartographer V4"
    echo "    36 - Cartographer C36"
    _ask "  Enter 3, 4 or 36 (anything else stops): "
    case "$REPLY" in
        3) DETECTED_PROBE="v3" ;;
        4) DETECTED_PROBE="v4" ;;
        36) DETECTED_PROBE="c36" ;;
        *) DETECTED_PROBE="unknown" ;;
    esac
}

_show_v4_picture() {
    cat <<'EOF'
                                                                                               
       ................................::::::::::::::::::::-------------=============.         
    .:+++#%*+*#+=+#*#*%%*+*%#++#%%*-=====+++++++++++++++=:#%%%%%##%#%%%%#*##+%#==*%+-=#:.      
    .##+=#%*++%%%%%%%%#%%#%%#%%%%%#-======++++**++++++++=-#%%%%%%%%%#*%%%+*#+#%#*%%#*#%=.      
    :#%%%%%%%%%%%%%%#%%%%%%%%%%%#*#--==++=+++++++++++++==:#%%%%%%%%#%%%%%*#%%%%##%%#*+=-.      
    :*+#%%%%%%%%%%%%%%%%%%%%%%%##*#--=+++++++++++*++++++=:#%%%%%%%%%*%%%#%%%%%%%%#%%#+=-.      
    :###%%%%%#%%%#%#%%%%%%%%%%%#%%#-==--==============-==:##%#%%%%#%%%%#%%#%#%%%%#%%*==-.      
    :#%%%%%%%%%%%%%%%%##%%%%%%%%%%#---:=++##%######***:--:*%%%*%%%%%%%%%%%%%#%%%##%###*=.      
    :#%##%%%##%###*#%%%#%%%%%%%+#**#%%%%%%%%@%@@@@%@@%%%%%%%%%%%%%%%%%%%%%%%*%%%%%%*##*+.      
    :#%#####%%#%%%%%%%%%%%%%%%%%#**%%%%###%%%#%%%@%#####%%%##*#%%##%#%%%%%#%#%%%%%%###*+.      
    :##*==##**+#%%%#*##%%#%%%%%%##*%%%%%#***%#%%#**#%%%%%%%%##%%%%%%%%%%%%#%**#%#%%%#%%+.      
    :###########%#%**#%**%%%%%%%%%%%%%%#%#%#%=#*###++%%%%%%%%%%%%%%%%%%%%%%%%%%%##%%%%%+.      
    .##*++##***#%#%*#*#*##***%*%*%***%%#####%%%%%*###%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%+.      
    .##*++#%***#%%#**+*++*%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%+.      
    .#%%%#*##%%%%%%##***+*%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%+.      
    .*%%%%%%%%%%%%%%*+%%%%%%%%%%%%%%%%%%%%%%%%%*-:-#%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%+.      
    .*%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%#*+*%%#+:-*%*--#%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%+.      
    .*%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%=:=+=:::-#%%%%%+:-%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%+.      
    .*%%%#*++*#%%%%%%%%%%%%%%%%%%%%=:=#%%%%%#++*#%%%%%-:+%%%%%%%%%%%%%%%%%%%%#++=-=+*%%+.      
    .*#+-=====+=+%%%%%%%%%%%%%%%#+-=#+====--=+++=::=*%%*-:+#%%%%%%%%%%%%%%%#+:==---=-=**.      
    .*+==......=++%%######%##+=-:=#=:=#####%%%%%%%#+-:-*%#=:-=*##########%%++=... ..-===.      
    .+--:.    .:-=#*----------=#*-:-%#=::::::+##%#***#*-::=*#+=----------*#--:.    .:::-.      
    .++=-.    .-=+%*:::::::::::-=++=:-+#%%%%#+=--=++=-:-+*+=---::::::::::+%*+=... ..-=++..     
    .*#=:=--:-=-=#%*-----------::-=*#%%#*+==------==+#%#+-:::------------+%%*-==--==-=#*.      
    .+%%#++--=+#%%%#----=====---:::::::-=*#%%%%%%%%*=-:::::--============*%%%%#++=+*%%%*.      
     :*%%%%%%%%%%%%#+++++++++***#%%%%%%%%%%%%%%%%%%%%%%%%%%%###**++++++++#%%%%%%%%%%%%*..      
     ..=#%%%%%%%%%%%*+++#%%%%%%%+%%%%%%%%%%%%%%%%%%%%=#%%%%%%%%%%#=-*+-=+%%%%%%%%%%#=:.        
       ...:+#%%%%%%*=%%%#=+=-=**-+=*-+=*-==+==*-+-#++=+++=+*==*%%%*-+++%=+%%%%%%+:....         
            ..:+#%%#=+*=+=*===##-*=+-*=+-==#+-+-*-+=*=##++=+++*%%*=-++--=%%#*-...              
                ..:=*#%%%%%%%%%%%%%%%%+++#%%%%%%%+%%%%%%%%%%%%%%%%%%%%%#+-...                  
                   ...:=*%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%*-..                       
                         .:=#%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%%#=..                           
                            ..:=*#%%%%%%%%%%%%%%%%%%%%%%%%%%*=:..                              
                                ..:-*#%%%%%%%%%%%%%%%%%%*=:....                                
                                     ..-*%%%%%%%%%%%#=....                                     
                                         ...........                                           
EOF
}

_can_interface_is_up() {
    local out
    out="$(ip -o link show "$1" 2>/dev/null)" || return 1
    [[ "$out" =~ \<[^\>]*UP[^\>]*\> ]]
}

switch_to_can() {
    local carto uuid="" fw_bin re i speed
    local -a speeds=()

    _clear
    box_open 'Switch a probe from USB to CAN'
    box_row
    box_text "This converts a Cartographer V3, V4 or C36 that is currently connected over USB to CAN bus firmware."
    box_row
    box_text "Step 1: the Katapult bootloader is replaced with its CAN version, over USB."
    box_text "Step 2: you unplug the probe and re-install it wired for CAN."
    box_text "Step 3: the CAN firmware is flashed over the CAN bus."
    box_row
    box_text "After step 1 the probe no longer answers on USB. Going back needs the CAN to USB switch or DFU mode."
    box_row
    box_rule
    echo ""

    resolve_flash_tools || return 1

    echo "Detecting your Cartographer device..."
    carto="$(_find_by_id '^usb-Cartographer(C36)?_' || true)"
    if [[ -z "$carto" ]]; then
        _err "No Cartographer probe found on USB ports!" "Is the probe connected via USB?"
        return 1
    fi
    echo "Your Cartographer device is: ${carto}"
    echo ""

    DETECTED_PROBE="$(_probe_from_usb_name "${carto##*/}")"
    if [[ "$DETECTED_PROBE" == v4 ]]; then
        echo "This is a Cartographer V4 or C36. A V4 looks like this:"
        echo ""
        _show_v4_picture
        echo ""
        _ask_v4_or_c36
    elif [[ "$DETECTED_PROBE" == c36 ]]; then
        _ask "The device name says this is a Cartographer C36. Is that right? (y/n): "
        [[ "$REPLY" == [Yy]* ]] || _ask_v4_or_c36
    elif [[ "$DETECTED_PROBE" == v3 ]]; then
        _ask "The device name says this is a Cartographer V3. Is that right? (y/n): "
        [[ "$REPLY" == [Yy]* ]] || DETECTED_PROBE="unknown"
    else
        echo "The probe type could not be read from the device name."
        _ask_probe_type
    fi
    if [[ "$DETECTED_PROBE" == unknown ]]; then
        echo "Exiting; the probe has not been changed."
        return 1
    fi

    # The CAN uuid is derived from the chip serial; the Cartographer3D API maps USB name -> uuid (not for V3)
    if [[ "$DETECTED_PROBE" != v3 ]]; then
        echo "Querying API for device UUID..."
        re='"device_uuid"[[:space:]]*:[[:space:]]*"([^"]+)"'
        if query_cartographer_api "${_API_BASE}/$(_urlencode "${carto##*/}")" && [[ "$_API_JSON" =~ $re ]]; then
            uuid="$(_canbus_uuid_for_flash "${BASH_REMATCH[1]}")"
        fi
    fi
    if [[ -n "$uuid" ]]; then
        echo "Device UUID: ${uuid}"
    else
        echo "The probe's CAN UUID is not known yet. It will be read from the CAN bus once the"
        echo "probe is re-installed."
    fi
    echo ""

    for speed in 1000000 500000 250000; do
        _deployer_for "$DETECTED_PROBE" "$speed" && speeds+=("$speed")
    done
    if ((${#speeds[@]} == 0)); then
        _err "No CAN Katapult deployer for a Cartographer ${DETECTED_PROBE^^} under ${_FW_ROOT}."
        return 1
    fi
    echo "  What speed does your CAN bus run at?"
    for i in "${!speeds[@]}"; do
        echo "    $((i + 1)) - ${speeds[i]} baud$( ((i == 0)) && echo ' (default)')"
    done
    _ask "  Enter choice [1]: "
    i="${REPLY//[^0-9]/}"
    if [[ -z "$i" ]] || ((10#$i < 1 || 10#$i > ${#speeds[@]})); then i=1; fi
    speed="${speeds[$((10#$i - 1))]}"
    _deployer_for "$DETECTED_PROBE" "$speed"

    # From here the probe is treated like any probe on CAN, so the normal screens are reused
    FWU_V4_VIA="usb_name"
    FWU_PROTOCOL="CAN"
    FWU_CAN_SPEED="$speed"
    FWU_CAN_SPEED_ASSUMED="no"
    CARTO_SERIAL=""
    CARTO_CANBUS="$uuid"

    choose_firmware
    if [[ -z "$FWU_FW_SELECTED_PATH" ]]; then
        echo "No CAN firmware could be selected; the probe has not been changed."
        return 1
    fi
    fw_bin="${_FW_ROOT}/${FWU_FW_SELECTED_PATH}"
    if [[ ! -f "$fw_bin" ]]; then
        _err "Firmware file not found:" "$fw_bin"
        return 1
    fi
    _pause

    show_flash_selection_summary
    _ask "Switch this probe from USB to CAN now? [y/N] "
    if [[ "$REPLY" != [Yy]* ]]; then
        echo "  Nothing was flashed; the probe is unchanged."
        return 0
    fi

    echo ""
    echo "-------------------------------------------------------------"
    echo "Switching your Cartographer ${DETECTED_PROBE^^} to CAN (${speed}) Katapult..."
    echo "-------------------------------------------------------------"
    usb_enter_katapult "$carto" || return 1
    echo "Your Katapult device is: ${KATAPULT_DEV}"
    _run_flash_tool "$FWU_DEPLOYER" -d "$KATAPULT_DEV" || return 1
    echo "Giving the deployer a moment to install CAN Katapult - do not unplug yet ..."
    sleep 5

    _clear
    echo "${C_RED}${C_BOLD}Please unplug the USB probe and re-install it in CAN mode.${C_RESET}"
    echo ""
    echo "This script can finish the job once the probe is on the CAN bus. To do it by hand"
    echo "later (for example after a power cycle), run:"
    echo ""
    echo "${C_GREEN}${KLIPPY_PY} ${FLASH_TOOL} -i ${FWU_CAN_INTERFACE} -f ${fw_bin} -u ${uuid:-<canbus uuid>}${C_RESET}"
    echo ""
    echo "Then replace the probe's serial: line in your Klipper config with:"
    echo ""
    echo "${C_GREEN}canbus_uuid: ${uuid:-<canbus uuid>}${C_RESET}"
    echo ""
    echo "-------------------------------------------------------------"

    while true; do
        echo ""
        _ask "Press Enter when the probe is connected via CAN to flash it now, or type q to finish by hand later: "
        if [[ "$REPLY" == [Qq]* || "$_ASK_EOF" == 1 ]]; then
            echo "You can run the commands above manually when ready."
            return 0
        fi
        if ! _can_interface_is_up "$FWU_CAN_INTERFACE"; then
            echo "CAN interface (${FWU_CAN_INTERFACE}) is not up. Please connect the probe via CAN first."
            continue
        fi
        if [[ -z "$CARTO_CANBUS" ]]; then
            echo "Looking for Katapult devices on ${FWU_CAN_INTERFACE} ..."
            "$KLIPPY_PY" "$FLASH_TOOL" -i "$FWU_CAN_INTERFACE" -q || true
            _ask "Enter the probe's UUID from the list above (blank to retry): "
            CARTO_CANBUS="$(_canbus_uuid_for_flash "$REPLY")"
            [[ -n "$CARTO_CANBUS" ]] || continue
        fi
        if perform_firmware_flash; then break; fi
        echo "Flashing over CAN failed. Check wiring, termination and that the bus runs at ${speed} baud, then try again."
    done

    echo ""
    echo "-------------------------------------------------------------"
    echo "Flash complete! Remember to set this in your Klipper config:"
    echo "  canbus_uuid: ${CARTO_CANBUS}"
    echo "-------------------------------------------------------------"
    _pause
    show_thanks_and_optional_stats
}

switch_to_usb() {
    local uuid fw_bin i dev="" mcu

    _clear
    box_open 'Switch a probe from CAN to USB'
    box_row
    box_text "This converts a Cartographer V3, V4 or C36 that is currently connected over CAN bus to USB firmware."
    box_row
    box_text "Step 1: the Katapult bootloader is replaced with its USB version, over the CAN bus."
    box_text "Step 2: you disconnect the probe from CAN and connect it with a USB cable."
    box_text "Step 3: the USB firmware is flashed over USB."
    box_row
    box_text "After step 1 the probe no longer answers on CAN. Going back needs the USB to CAN switch or DFU mode."
    box_row
    box_rule
    echo ""

    resolve_flash_tools || return 1

    echo "Looking for your probe in the Klipper config..."
    detect_probe
    uuid="$(_canbus_uuid_for_flash "$CARTO_CANBUS")"
    if [[ -n "$uuid" ]]; then
        echo "  canbus_uuid from your config: ${uuid}"
    else
        echo "  No canbus_uuid for the probe was found in klippy.log or your config."
    fi
    if [[ "$DETECTED_PROBE" == v4 && "$FWU_PROBE_NAMED" != yes ]]; then
        _ask_v4_or_c36
    elif _known_probe "$DETECTED_PROBE"; then
        _ask "  This looks like a Cartographer ${DETECTED_PROBE^^}. Is that right? (y/n): "
        [[ "$REPLY" == [Yy]* ]] || _ask_probe_type
    else
        echo "  The probe type could not be detected."
        _ask_probe_type
    fi
    if [[ "$DETECTED_PROBE" == unknown ]]; then
        echo "Exiting; the probe has not been changed."
        return 1
    fi
    if ! _deployer_for "$DETECTED_PROBE" usb; then
        _err "No USB Katapult deployer for a Cartographer ${DETECTED_PROBE^^} under ${_FW_ROOT}."
        return 1
    fi
    echo ""

    # Firmware for the probe as it will be: on USB
    FWU_PROTOCOL="USB"
    FWU_CAN_SPEED=""
    FWU_CAN_SPEED_ASSUMED="no"
    CARTO_SERIAL=""
    choose_firmware
    if [[ -z "$FWU_FW_SELECTED_PATH" ]]; then
        echo "No USB firmware could be selected; the probe has not been changed."
        return 1
    fi
    fw_bin="${_FW_ROOT}/${FWU_FW_SELECTED_PATH}"
    if [[ ! -f "$fw_bin" ]]; then
        _err "Firmware file not found:" "$fw_bin"
        return 1
    fi

    echo "  Default CAN interface is can0; use can1 or can2 if your adapter shows up that way."
    _ask "  CAN interface the probe is on now [can0]: "
    FWU_CAN_INTERFACE="$(_normalize_can_if "$REPLY")"
    if ! _can_interface_is_up "$FWU_CAN_INTERFACE"; then
        _err "CAN interface (${FWU_CAN_INTERFACE}) is not up; the probe has not been changed."
        return 1
    fi
    while [[ -z "$uuid" ]]; do
        echo "  Looking for devices on ${FWU_CAN_INTERFACE} ..."
        "$KLIPPY_PY" "$FLASH_TOOL" -i "$FWU_CAN_INTERFACE" -q || true
        _ask "  Enter the probe's canbus_uuid (blank stops): "
        [[ -n "$REPLY" ]] || {
            echo "Exiting; the probe has not been changed."
            return 1
        }
        uuid="$(_canbus_uuid_for_flash "$REPLY")"
    done

    _clear
    box_open 'Check before switching'
    box_row
    box_row "  Probe:        Cartographer ${DETECTED_PROBE^^}"
    box_row "  On CAN now:   ${FWU_CAN_INTERFACE}, uuid ${uuid}"
    box_row "  Bootloader:   ${C_VAL}$(_trunc "${FWU_DEPLOYER##*/}" $((_BOX_INNER - 16)))${C_BODY}"
    box_row "  USB firmware: ${FWU_FW_VERSION_CHOSEN} (${FWU_FW_SELECTED_KIND:-full})"
    box_row "  File:         ${C_VAL}$(_trunc "${fw_bin##*/}" $((_BOX_INNER - 16)))${C_BODY}"
    box_row
    box_text "After the bootloader is replaced the probe stops answering on CAN, and Klipper will lose its connection to it until the switch is finished and your config is updated."
    box_row
    box_rule
    echo ""
    _ask "Switch this probe from CAN to USB now? [y/N] "
    if [[ "$REPLY" != [Yy]* ]]; then
        echo "  Nothing was flashed; the probe is unchanged."
        return 0
    fi

    echo ""
    echo "-------------------------------------------------------------"
    echo "Switching your Cartographer ${DETECTED_PROBE^^} to USB Katapult..."
    echo "-------------------------------------------------------------"
    _run_flash_tool "$FWU_DEPLOYER" -i "$FWU_CAN_INTERFACE" -u "$uuid" || return 1
    echo "Giving the deployer a moment to install USB Katapult - do not unplug yet ..."
    sleep 5

    _clear
    echo "${C_RED}${C_BOLD}Please disconnect the probe from CAN and connect it to this host with a USB cable.${C_RESET}"
    echo ""
    echo "This script can finish the job once the probe is on USB. To do it by hand later,"
    echo "find the probe with  ls /dev/serial/by-id/  (it is named usb-katapult_...) and run:"
    echo ""
    echo "${C_GREEN}${KLIPPY_PY} ${FLASH_TOOL} -f ${fw_bin} -d /dev/serial/by-id/<usb-katapult_...>${C_RESET}"
    echo ""
    echo "-------------------------------------------------------------"

    if [[ "$DETECTED_PROBE" == v3 ]]; then mcu="stm32f042"; else mcu="stm32g4"; fi
    while true; do
        echo ""
        _ask "Press Enter when the probe is connected via USB to flash it now, or type q to finish by hand later: "
        if [[ "$REPLY" == [Qq]* || "$_ASK_EOF" == 1 ]]; then
            echo "You can run the command above manually when ready."
            return 0
        fi
        # Prefer the Katapult device with this probe's processor; otherwise any Katapult device, confirmed
        dev="$(_find_by_id "^usb-katapult_${mcu}" || true)"
        if [[ -z "$dev" ]]; then
            dev="$(_find_by_id katapult || true)"
            if [[ -z "$dev" ]]; then
                echo "No Katapult device found in /dev/serial/by-id/. Check the USB cable and try again."
                continue
            fi
            _ask "Found ${dev##*/}. Is this your probe? [y/N] "
            [[ "$REPLY" == [Yy]* ]] || continue
        fi
        echo "Flashing ${fw_bin##*/} via Katapult (${dev##*/}) ..."
        if _run_flash_tool "$fw_bin" -d "$dev"; then break; fi
        echo "Flashing over USB failed. Check the cable and try again."
    done

    echo ""
    echo "Waiting for the probe to restart ..."
    CARTO_SERIAL=""
    for ((i = 0; i < 10; i++)); do
        sleep 1
        CARTO_SERIAL="$(_find_by_id '^usb-Cartographer(C36)?_' || true)"
        [[ -n "$CARTO_SERIAL" ]] && break
    done
    CARTO_CANBUS=""
    echo ""
    echo "-------------------------------------------------------------"
    echo "Flash complete! In your Klipper config, replace the probe's canbus_uuid: line with:"
    echo "  serial: ${CARTO_SERIAL:-/dev/serial/by-id/<usb-Cartographer_...>}"
    echo "Then save and restart Klipper."
    echo "-------------------------------------------------------------"
    _pause
    show_thanks_and_optional_stats
}

# ----------------------------------------------------------------------------------------

usage() {
    cat <<EOF
Usage: ${0##*/} [--update | --switch-to-can | --switch-to-usb | --dfu | --web | --help]

  (no option)       ask what to do
  --update          update the firmware on your Cartographer probe
  --switch-to-can   convert a Cartographer V3, V4 or C36 from USB to CAN
  --switch-to-usb   convert a Cartographer V3, V4 or C36 from CAN to USB
  --dfu             recover a probe that is in DFU mode (uses dfu-util)
  --web [options]   do the same from a browser: serves http://<this host>:4000
                    (options are passed to web_flasher.py, e.g. --port 4001)
EOF
}

main() {
    local mode=""
    case "${1:-}" in
        "") ;;
        --update | update) mode="update" ;;
        --switch-to-can | --v4-switch | switch) mode="switch" ;;
        --switch-to-usb) mode="tousb" ;;
        --dfu | dfu) mode="dfu" ;;
        --web | web)
            shift
            exec python3 "${_SCRIPT_DIR}/web_flasher.py" "$@"
            ;;
        -h | --help)
            usage
            return 0
            ;;
        *)
            usage >&2
            return 2
            ;;
    esac

    show_welcome
    if [[ -z "$mode" ]]; then
        echo "  What would you like to do?"
        echo "    1 - Update the firmware on my probe (default)"
        echo "    2 - Switch my probe from USB to CAN"
        echo "    3 - Switch my probe from CAN to USB"
        echo "    4 - Recover a probe that is in DFU mode"
        _ask "  Enter choice [1]: "
        case "$REPLY" in
            2) mode="switch" ;;
            3) mode="tousb" ;;
            4) mode="dfu" ;;
            *) mode="update" ;;
        esac
    else
        _pause
    fi

    if [[ "$mode" == switch ]]; then
        switch_to_can
    elif [[ "$mode" == tousb ]]; then
        switch_to_usb
    elif [[ "$mode" == dfu ]]; then
        run_dfu_flash
    else
        run_update
    fi
}

main "$@"
