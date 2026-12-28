#!/usr/bin/env python3
"""Cartographer3D web flasher - the browser version of fw_update.sh.

    python3 web_flasher.py            # then open http://<printer-ip>:4000
    python3 web_flasher.py --port 4000 --host 0.0.0.0

Standard library only, so it runs with the system python3 on any Klipper host.
It does the same work as fw_update.sh: finds the probe, picks firmware from
firmware_list.csv or a .bin file you add, flashes it with Katapult's flash tool, offers a Klipper
FIRMWARE_RESTART, and can convert a V4 probe from USB to CAN.

The page can flash hardware and restart Klipper, so by default it only answers
clients on the local network (see --public / --allow-host).
"""

import argparse
import csv
import glob
import hashlib
import ipaddress
import json
import os
import re
import socket
import shlex
import shutil
import struct
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zlib
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))

BASEDIR = os.path.expanduser("~")
KLIPPY_ENV = os.path.join(BASEDIR, "klippy-env")
USB_BUILD = "full"
try:
    with open("/etc/os-release") as _f:
        if "ID=buildroot" in _f.read():
            KLIPPY_ENV = "/usr/share/klippy-env"
            BASEDIR = "/usr/data"
            USB_BUILD = "lite"
except OSError:
    pass

KLIPPER_DIR = os.path.join(BASEDIR, "klipper")
KLIPPY_PY = os.path.join(KLIPPY_ENV, "bin", "python")
PIP = os.path.join(KLIPPY_ENV, "bin", "pip")
CSV_PATH = os.path.join(SCRIPT_DIR, "firmware_list.csv")
FW_ROOT = os.path.join(SCRIPT_DIR, "firmware")
CUSTOM_DIR = os.path.join(SCRIPT_DIR, "custom-firmware")  # files added from the page; kept out of git
# Katapult deployers: flashed like firmware, they replace the bootloader with one for another connection
DEPLOYERS = {
    ("v3", "usb"): "v2-v3/katapult-deployer/katapult-deployer-usb.bin",
    ("v3", "1000000"): "v2-v3/katapult-deployer/katapult-deployer-1m.bin",
    ("v3", "500000"): "v2-v3/katapult-deployer/katapult-deployer-500k.bin",
    ("v3", "250000"): "v2-v3/katapult-deployer/katapult-deployer-250k.bin",
    ("v4", "usb"): "v4/katapult-deployer/katapult_deployer_v4_USB.bin",
    ("v4", "1000000"): "v4/katapult-deployer/katapult_deployer_v4_CAN_1M.bin",
    ("v4", "500000"): "v4/katapult-deployer/katapult_deployer_v4_CAN_500K.bin",
    ("v4", "250000"): "v4/katapult-deployer/katapult_deployer_v4_CAN_250K.bin",
    ("c36", "usb"): "c36/katapult-deployer/katapult_deployer_c36_USB.bin",
    ("c36", "1000000"): "c36/katapult-deployer/katapult_deployer_c36_CAN_1M.bin",
    ("c36", "500000"): "c36/katapult-deployer/katapult_deployer_c36_CAN_500K.bin",
    ("c36", "250000"): "c36/katapult-deployer/katapult_deployer_c36_CAN_250K.bin",
}
PROBES = ("v3", "v4", "c36")
PROBE_MCU = {"v3": "stm32f042", "v4": "stm32g4", "c36": "stm32g4"}
# Same processor, so nothing but the name of the running firmware tells these apart
SAME_MCU = ["v4", "c36"]


def probe_from_fw_name(name):
    """v4 or c36 when a V4-type probe's firmware says which it is, else "". V4 5.x was called "HT";
    V4 6.3.0 names neither, so the user has to choose."""
    m = re.search(r"\b(C36|V4|HT)\b", name or "", re.I)
    return "" if not m else "c36" if m.group(1).lower() == "c36" else "v4"


def deployer_path(probe, target):
    """Full path of the deployer for probe (v3 | v4 | c36) and target (usb | CAN speed), or "" if missing."""
    rel = DEPLOYERS.get((probe, target))
    path = os.path.join(FW_ROOT, rel) if rel else ""
    return path if path and os.path.isfile(path) else ""


def probe_from_usb_name(name):
    """c36 from its own USB name, else v3 or v4 from the processor in it; "v4" may also be a C36."""
    low = os.path.basename(name or "").lower()
    if "cartographerc36_" in low:
        return "c36"
    if "stm32f042" in low:
        return "v3"
    if "stm32g431" in low or "stm32g474" in low:
        return "v4"
    return ""
PAGE = os.path.join(SCRIPT_DIR, "web", "index.html")
RESOURCES = os.path.join(SCRIPT_DIR, "resources")
BY_ID = "/dev/serial/by-id"

API_ROOT = "https://api.cartographer3d.com"
MOONRAKER_BASES = ["http://127.0.0.1:7125", "http://localhost:7125", "http://127.0.0.1", "http://localhost"]
_moon_base = None

RE_CAN_IF = re.compile(r"^[a-z][a-z0-9_.-]{0,14}$")
RE_UUID = re.compile(r"^[0-9a-f]{12}$")
RE_SECTION = re.compile(r"^\s*\[mcu\s+(cartographer|scanner)\]", re.I)
RE_CANBUS = re.compile(r"canbus_uuid\s*[:=]\s*([^\s#]+)", re.I)
RE_SERIAL = re.compile(r"serial\s*[:=]\s*(.+)$", re.I)
RE_INCLUDE = re.compile(r"^\s*\[include\s+([^\]]+)\]")


# --------------------------------------------------------------------------------------
# Small helpers
# --------------------------------------------------------------------------------------

def http_request(url, timeout=10, method="GET"):
    """Return (status, body). Never raises; status 0 means no answer."""
    try:
        req = urllib.request.Request(url, method=method, data=b"" if method == "POST" else None)
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, ""
    except Exception:
        return 0, ""


def moonraker(path, method="GET"):
    """Call Moonraker; return the parsed "result" or None. Remembers the address that answers."""
    global _moon_base
    for base in ([_moon_base] if _moon_base else MOONRAKER_BASES):
        status, body = http_request(base + path, timeout=8, method=method)
        if status != 200:
            continue
        try:
            data = json.loads(body)
        except ValueError:
            continue
        if isinstance(data, dict) and "result" in data:
            _moon_base = base
            return data["result"]
    _moon_base = None
    return None


def vtuple(s):
    try:
        return tuple(int(p) for p in str(s).strip().split(".")[:3])
    except ValueError:
        return None


def normalize_uuid(u):
    return re.sub(r"[:\-\s]", "", str(u or "")).lower().replace("0x", "", 1)


def device_name(serial_path):
    m = re.search(r"/serial/by-id/(\S+)", serial_path or "")
    if m:
        return m.group(1)
    return os.path.basename(serial_path) if (serial_path or "").startswith("/") else (serial_path or "")


def by_id(pattern):
    """Full paths in /dev/serial/by-id whose name matches the regex (case-insensitive)."""
    try:
        names = sorted(os.listdir(BY_ID))
    except OSError:
        return []
    return [os.path.join(BY_ID, n) for n in names if re.search(pattern, n, re.I)]


# Firmware 6.3.0 shows up on USB under stock Klipper's name ("usb-Klipper_stm32g431xx_<serial>"),
# so the name alone cannot tell a Cartographer V4 from any other STM32G431 board. Such a device
# is offered, but only flashed once the user has confirmed it is the probe.
RE_GENERIC_USB = r"^usb-Klipper_stm32g431"


def chip_serial(path):
    """The chip serial at the end of a by-id name. It stays the same across firmware and Katapult."""
    name = os.path.basename(path or "")
    return name.rsplit("_", 1)[1] if name.startswith("usb-") and "_" in name else ""


def is_generic_usb(path):
    return bool(re.match(RE_GENERIC_USB, os.path.basename(path or "")))


# Klipper cannot answer in these states: a question to it hangs until the request times out
KLIPPER_SILENT = ("startup", "disconnected")


def klipper_state():
    """ready | startup | shutdown | error | disconnected, or "" when Moonraker itself does not answer."""
    info = moonraker("/server/info")
    if info is None:
        return ""
    return "disconnected" if info.get("klippy_connected") is False else info.get("klippy_state") or "ready"


def klipper_objects(names):
    """Status of these Klipper objects, or None if Klipper cannot answer."""
    if klipper_state() in ("",) + KLIPPER_SILENT:
        return None
    return moonraker("/printer/objects/query?" + "&".join(urllib.parse.quote(n) for n in names))


def print_state():
    """Print state from Moonraker: {reachable, klipper, state, printing}. Klipper only prints while it is
    "ready"; if it is ready but the question fails, reachable is False so nothing is assumed."""
    klipper = klipper_state()
    if klipper and klipper != "ready":
        return {"reachable": True, "klipper": klipper, "state": "", "printing": False}
    res = moonraker("/printer/objects/query?print_stats") if klipper else None
    if res is None:
        return {"reachable": False, "klipper": klipper, "state": "", "printing": False}
    state = ((res.get("status") or {}).get("print_stats") or {}).get("state", "")
    return {"reachable": True, "klipper": klipper, "state": state, "printing": state in ("printing", "paused")}


# --------------------------------------------------------------------------------------
# Probe detection (same rules as fw_update.sh)
# --------------------------------------------------------------------------------------

def has_section(path):
    try:
        with open(path, "r", errors="replace") as fh:
            return any(RE_SECTION.match(line) for line in fh)
    except OSError:
        return False


def find_klippy_log():
    candidates = [
        os.path.join(BASEDIR, "printer_data/logs/klippy.log"),
        os.path.join(BASEDIR, "klipper_logs/klippy.log"),
        os.path.join(BASEDIR, "logs/klippy.log"),
        os.path.join(BASEDIR, "mainsail_data/logs/klippy.log"),
        os.path.join(BASEDIR, "fluidd_data/logs/klippy.log"),
    ]
    existing = [p for p in candidates if os.path.isfile(p)]
    for p in existing:
        if has_section(p):
            return p
    return existing[0] if existing else ""


def collect_config_files():
    base = os.path.join(BASEDIR, "printer_data/config")
    main = os.path.join(base, "printer.cfg")
    out = []
    if os.path.isfile(main):
        out.append(main)
    out += sorted(glob.glob(os.path.join(base, "CARTOGRAPHER", "*.cfg")))
    if os.path.isfile(main):
        try:
            with open(main, "r", errors="replace") as fh:
                for line in fh:
                    m = RE_INCLUDE.match(line)
                    if not m:
                        continue
                    inc = m.group(1).split("#")[0].strip()
                    if inc:
                        out += sorted(p for p in glob.glob(os.path.join(base, inc)) if os.path.isfile(p))
        except OSError:
            pass
    legacy = os.path.join(BASEDIR, "klipper_config/printer.cfg")
    if os.path.isfile(legacy):
        out.append(legacy)
    seen = set()
    return [p for p in out if not (p in seen or seen.add(p))]


def gather_identity():
    """Within a file the last value wins; across files the first file with a value wins."""
    log = find_klippy_log()
    found = {"canbus": "", "section": "", "serial": ""}
    section_files = []
    for path in ([log] if log else []) + collect_config_files():
        canbus = serial = section = current = None
        in_block = seen = False
        try:
            with open(path, "r", errors="replace") as fh:
                for line in fh:
                    if "[" not in line and not in_block:
                        continue
                    raw = line.rstrip("\r\n")
                    s = raw.strip()
                    m = RE_SECTION.match(s)
                    if m:
                        current = m.group(1).lower()
                        in_block = seen = True
                        continue
                    # "=====" ends the config copy in klippy.log; CONFIG_SERIAL=y further on is not a serial
                    if s.startswith(("[", "=====")):
                        in_block = False
                        continue
                    if not in_block or not s or s.startswith("#"):
                        continue
                    m = RE_CANBUS.search(raw)
                    if m:
                        canbus, section = m.group(1).strip(), current
                        continue
                    m = RE_SERIAL.search(raw)
                    if m:
                        serial = m.group(1).split("#")[0].strip().strip('"').strip("'")
        except OSError:
            continue
        if seen:
            section_files.append(path)
        for key, val in (("canbus", canbus), ("section", section), ("serial", serial)):
            if val and not found[key]:
                found[key] = val
    found.update(log=log, section_files=section_files)
    return found


DFU_ID = "0483:df11"  # STM32 built-in bootloader; the same for every STM32 board


def dfu_devices():
    """lsusb lines of every STM32 in DFU mode."""
    try:
        out = subprocess.run(["lsusb", "-d", DFU_ID], capture_output=True, text=True, timeout=10).stdout
        return [l.strip() for l in out.splitlines() if l.strip()]
    except FileNotFoundError:
        pass  # no lsusb (some buildroot hosts): read the same ids from sysfs
    except Exception:
        return []
    found = []
    for d in sorted(glob.glob("/sys/bus/usb/devices/*")):
        try:
            read = lambda n: open(os.path.join(d, n)).read().strip()
            if read("idVendor") == "0483" and read("idProduct") == "df11":
                found.append("Bus %03d Device %03d: ID %s STM32 device in DFU mode"
                             % (int(read("busnum")), int(read("devnum")), DFU_ID))
        except (OSError, ValueError):
            continue
    return found


def dfu_device():
    devices = dfu_devices()
    return devices[0] if devices else ""


def dfu_prefix(line):
    """Command prefix that lets dfu-util open the device: nothing, or sudo -n. None if neither works."""
    m = re.search(r"Bus (\d+) Device (\d+)", line or "")
    node = "/dev/bus/usb/%s/%s" % m.groups() if m else ""
    if os.geteuid() == 0 or (node and os.access(node, os.W_OK)):
        return []
    try:
        if subprocess.run(["sudo", "-n", "true"], capture_output=True, timeout=10).returncode == 0:
            return ["sudo", "-n"]
    except Exception:
        pass
    return None


def dfu_status():
    """What the DFU recovery page needs: the device, a guess at the probe type, and the images on offer."""
    devices = dfu_devices()
    installed = shutil.which("dfu-util") is not None
    flash_kb, guess, prefix, choices = 0, "", [], list(PROBES)
    if installed and len(devices) == 1:
        prefix = dfu_prefix(devices[0])
        try:
            out = subprocess.run((prefix or []) + ["dfu-util", "-l"], capture_output=True, text=True, timeout=15).stdout
        except Exception:
            out = ""
        # V3 is an STM32F042 (32 KB of flash), V4 and C36 an STM32G431 (128 KB)
        m = re.search(r"/0x08000000/0*(\d+)\*0*(\d+)K", out)
        if m:
            flash_kb = int(m.group(1)) * int(m.group(2))
            if flash_kb <= 32:
                guess = "v3"
            elif flash_kb >= 64:
                choices = SAME_MCU
    links = {}
    for probe in PROBES:
        links[probe] = [{"protocol": pr, "can_speed": sp}
                        for pr, sp in (("USB", ""), ("CAN", "1000000"), ("CAN", "500000"), ("CAN", "250000"))
                        if firmware_versions(probe, pr, sp, "DFU")]
    return {"installed": installed, "devices": devices, "flash_kb": flash_kb, "guess": guess,
            "choices": choices,
            "needs_root": prefix is None, "links": links}


def scan_usb():
    """Fallback when the log and config name no probe: what is plugged in?
    Returns (device path, "by_id" | "katapult" | "klipper" | "", DFU lsusb line, generic count).
    "klipper" is the only generically named STM32G431 Klipper device, which may be a V4 on 6.3.0
    firmware; with several of them none is picked and the count says how many there were."""
    found = by_id(r"^usb-Cartographer")
    if found:
        return found[0], "by_id", dfu_device(), 0
    found = by_id(r"^usb-katapult_stm32(f042|g431|g474)")
    if found:
        return found[0], "katapult", dfu_device(), 0
    generic = [p for p in by_id(RE_GENERIC_USB) if is_generic_usb(p)]
    if len(generic) == 1:
        return generic[0], "klipper", dfu_device(), 1
    return "", "", dfu_device(), len(generic)


def api_device(url):
    """Cartographer3D API record for a device, or None."""
    status, body = http_request(url, timeout=25)
    if status != 200 or not re.search(r'"(serial_number|device_uuid|mcu_type|firmware_version)"', body):
        return None
    try:
        return json.loads(body)
    except ValueError:
        return {}


RE_USB_MCU = re.compile(r"_((?:stm32|rp2|sam|lpc|at)[a-z0-9]*)_([0-9a-z]+)", re.I)


def usb_mcu(name):
    """Processor named in a Klipper or Katapult by-id name, else ""."""
    m = RE_USB_MCU.search(os.path.basename(name or ""))
    return m.group(1).lower() if m else ""


def mcu_probes(mcu):
    """The probes that use this processor. Every probe while it is not known."""
    return [p for p in PROBES if mcu.startswith(PROBE_MCU[p])] if mcu else list(PROBES)


def api_check(kind, ident):
    """Look a device up in the Cartographer3D API: (True | False | None if it did not answer, record).
    The API files USB probes under their Cartographer name only, so a probe that now calls itself
    Klipper or Katapult is looked up by its processor and chip serial under that name."""
    if kind == "usb":
        m = RE_USB_MCU.search(os.path.basename(ident))
        if not m:
            return False, {}
        serial = m.group(2)
        url = "%s/q/device_name/usb-Cartographer_%s_%s-if00" % (API_ROOT, m.group(1).lower(), serial)
        same = lambda rec: serial.lower() in str(rec.get("device_name")).lower()
    else:
        url = "%s/q/uuid/%s" % (API_ROOT, ident)
        same = lambda rec: normalize_uuid(rec.get("device_uuid")) == ident
    status, body = http_request(url, timeout=10)
    if status == 404:
        return False, {}
    try:
        rec = json.loads(body) if status == 200 else None
    except ValueError:
        rec = None
    if not isinstance(rec, dict):
        return None, {}
    return (True, rec) if same(rec) else (False, {})


def config_mcus():
    """Every [mcu] section with a serial or canbus_uuid: {section, serial, uuid, iface}."""
    def read(path):
        out, cur = [], None
        try:
            with open(path, "r", errors="replace") as fh:
                for line in fh:
                    s = line.split("#")[0].strip()
                    if s.startswith("====="):  # end of the config copy in klippy.log
                        cur = None
                        continue
                    if s.startswith("["):
                        m = re.match(r"\[(mcu(?:\s+[^\]]+)?)\]", s, re.I)
                        cur = {"section": " ".join(m.group(1).split()), "serial": "", "uuid": "", "iface": ""} if m else None
                        if cur:
                            out.append(cur)
                        continue
                    m = re.match(r"(serial|canbus_uuid|canbus_interface)\s*[:=]\s*(\S+)", s) if cur else None
                    if m:
                        key = {"canbus_uuid": "uuid", "canbus_interface": "iface"}.get(m.group(1), "serial")
                        cur[key] = normalize_uuid(m.group(2)) if key == "uuid" else m.group(2)
        except OSError:
            pass
        return [c for c in out if c["serial"] or c["uuid"]]

    found = [c for path in collect_config_files() for c in read(path)]
    if not found:  # an unusual config layout: Klipper copies its whole config into the log
        log = find_klippy_log()
        found = read(log) if log else []
    return found


def can_interfaces():
    """{name: bus speed as text, or ""} for every CAN interface of this host."""
    out = {}
    for path in sorted(glob.glob("/sys/class/net/*/type")):
        try:
            with open(path) as f:
                if f.read().strip() != "280":  # ARPHRD_CAN
                    continue
        except OSError:
            continue
        name, speed = path.split("/")[-2], ""
        try:
            text = subprocess.run(["ip", "-d", "link", "show", name], capture_output=True, text=True, timeout=5).stdout
            m = re.search(r"\bbitrate (\d+)", text)
            speed = m.group(1) if m and m.group(1) in ("250000", "500000", "1000000") else ""
        except Exception:
            pass
        out[name] = speed
    return out


def list_devices():
    """Everything on USB and CAN that might be the probe, for when detection does not find it.
    rank: "match" (in the Cartographer3D API), "likely" (its name, firmware or config section says so),
    "unknown", or "no" (it cannot be one: another processor, or the printer's main board)."""
    mcus = config_mcus()
    names = sorted({c["section"] for c in mcus})
    res = klipper_objects(names) if names else None
    status = (res or {}).get("status") or {}
    ifaces = can_interfaces()
    printing = print_state()["printing"]

    devices = []
    for path in by_id(""):
        name = os.path.basename(path)
        serial = RE_USB_MCU.search(name)
        cfg = next((c for c in mcus if c["serial"] and (
            os.path.realpath(c["serial"]) == os.path.realpath(path)
            or (serial and serial.group(2).lower() in c["serial"].lower()))), None)
        low = name.lower()
        app = next((a for k, a in (("katapult", "Katapult"), ("canboot", "Katapult"), ("cartographer", "Cartographer"),
                                   ("klipper", "Klipper")) if k in low), "")
        devices.append({"kind": "usb", "id": path, "name": name, "app": app, "iface": "", "can_speed": "",
                        "section": cfg["section"] if cfg else "", "mcu": usb_mcu(name)})

    nodes, notes = {}, []
    for iface, speed in ifaces.items():
        if printing:
            notes.append("%s was not searched because a print is in progress." % iface)
            continue
        found = can_status(iface, True)
        if not found["up"]:
            notes.append("%s is not up, so it was not searched." % iface)
        for n in found["nodes"]:
            nodes[n["uuid"]] = {"iface": iface, "can_speed": speed, "app": n["app"], "section": ""}
    for c in mcus:  # devices Klipper is already talking to do not answer a bus search
        if RE_UUID.match(c["uuid"]):
            iface = c["iface"] or "can0"
            node = nodes.setdefault(c["uuid"], {"iface": iface, "can_speed": ifaces.get(iface, ""), "app": "", "section": ""})
            node["section"] = c["section"]
    for uuid, n in sorted(nodes.items()):
        devices.append(dict(n, kind="can", id=uuid, name=uuid, mcu=""))

    for d in devices:
        info = status.get(d["section"]) or {}
        const = info.get("mcu_constants") or {}
        d["mcu"] = d["mcu"] or str(const.get("MCU") or "").lower()
        d["firmware"] = str(info.get("mcu_version") or "")
        if d["kind"] == "can" and str(const.get("CANBUS_FREQUENCY")) in ("250000", "500000", "1000000"):
            d["can_speed"] = str(const["CANBUS_FREQUENCY"])

    def judge(d):
        possible = bool(mcu_probes(d["mcu"])) and (d["kind"] == "can" or bool(d["mcu"]))
        d["api"], rec = api_check(d["kind"], d["name"]) if possible else (False, {})
        d["mcu"] = d["mcu"] or str(rec.get("mcu_type") or "").lower()
        d["registered_as"] = str(rec.get("firmware_version") or "")
        named = d["section"].lower() in ("mcu cartographer", "mcu scanner")
        d["choices"] = mcu_probes(d["mcu"]) if possible else []
        d["probe"] = d["choices"][0] if len(d["choices"]) == 1 else ""
        if d["choices"] == SAME_MCU:  # only the running firmware or the C36's own USB name tells these apart
            d["probe"] = "c36" if probe_from_usb_name(d["name"]) == "c36" else probe_from_fw_name(d["firmware"])
        d["rank"] = ("no" if not d["choices"] else "match" if d["api"] else "no" if d["section"].lower() == "mcu"
                     else "likely" if d["app"] == "Cartographer" or named or "cartographer" in d["firmware"].lower()
                     else "unknown")
        v = re.search(r"\d+\.\d+\.\d+", d["firmware"])
        d["current_fw"] = v.group(0) if v and "cartographer" in d["firmware"].lower() else ""
        return d

    with ThreadPoolExecutor(max_workers=8) as pool:
        devices = list(pool.map(judge, devices))
    devices.sort(key=lambda d: ("match", "likely", "unknown", "no").index(d["rank"]))
    return {"devices": devices, "notes": notes, "can_interfaces": sorted(ifaces), "dfu": dfu_device(),
            "api_down": any(d["api"] is None for d in devices)}


def plugin_version():
    raw = ""
    if os.access(KLIPPY_PY, os.X_OK):
        try:
            raw = subprocess.run(
                [KLIPPY_PY, "-c", 'from importlib.metadata import version; print(version("cartographer3d-plugin"))'],
                capture_output=True, text=True, timeout=30).stdout.strip()
        except Exception:
            raw = ""
    if not raw and os.access(PIP, os.X_OK):
        try:
            out = subprocess.run([PIP, "list"], capture_output=True, text=True, timeout=60).stdout
            for line in out.splitlines():
                parts = line.split()
                if parts and parts[0].lower() == "cartographer3d-plugin":
                    raw = parts[-1]
                    break
        except Exception:
            pass
    m = re.match(r"^(\d+\.\d+\.\d+)", raw)
    return raw, (m.group(1) if m else "")


def detect():
    ident = gather_identity()
    probe, via = "unknown", ""
    quote = lambda s: urllib.parse.quote(s, safe="")

    usb_scan, dfu, scanned, generic_count = "", "", False, 0
    if not ident["serial"] and not ident["canbus"]:
        scanned = True
        ident["serial"], usb_scan, dfu, generic_count = scan_usb()
    generic = bool(not ident["canbus"] and is_generic_usb(ident["serial"]))

    if ident["serial"] and usb_scan != "katapult" and api_device(
            "%s/q/device_name/%s?update=1" % (API_ROOT, quote(device_name(ident["serial"])))) is not None:
        probe, via = "v4", "api_usb"
    elif ident["canbus"] and api_device(
            "%s/q/uuid/%s?update=1" % (API_ROOT, quote(ident["canbus"]))) is not None:
        probe, via = "v4", "api_uuid"
    elif generic or usb_scan == "katapult":  # its name says Klipper or Katapult: ask by chip serial
        known, _ = api_check("usb", ident["serial"])
        if known:
            probe, via, generic = probe_from_usb_name(ident["serial"]) or "v4", "api_usb", False

    kind = "scanner" if ident["section"] == "scanner" else "cartographer"
    res = klipper_objects(["mcu " + kind])
    blob = json.dumps(res) if res is not None else ""
    freq = ""
    m = re.search(r'"CANBUS_FREQUENCY"\s*:\s*(\d+)', blob)
    if m:
        freq = m.group(1)
    current = fw_name = ""
    m = re.search(r'"mcu_version"\s*:\s*"([^"]*)"', blob)
    if m:
        fw_name = m.group(1)
        v = re.search(r"\d+\.\d+\.\d+", m.group(1)) or re.search(r"\d+\.\d+", m.group(1))
        current = v.group(0) if v else ""

    if probe == "unknown":
        low = blob.lower()
        if "stm32f042x6" in low:
            probe = "v3"
        elif "stm32g431" in low or "stm32g474" in low:
            probe, via = "v4", "moonraker"

    if probe == "unknown" and (usb_scan or generic):
        name = os.path.basename(ident["serial"]).lower()
        if "stm32f042" in name:
            probe, via = "v3", "usb_name"
        elif "stm32g431" in name or "stm32g474" in name:
            probe, via = "v4", "usb_name"

    # choices: what the page lets the user pick from; probe_named: the firmware itself said which
    choices, named = [], ""
    usb_c36 = probe_from_usb_name(ident["serial"]) == "c36"
    if probe == "unknown" and usb_c36:
        probe, via = "v4", "usb_name"
    if probe == "v4":
        choices, named = SAME_MCU, probe_from_fw_name(fw_name) or ("c36" if usb_c36 else "")
        probe = named or probe

    protocol, can_speed, assumed = "unknown", "", False
    if ident["canbus"]:
        protocol = "CAN"
        if freq in ("250000", "500000", "1000000"):
            can_speed = freq
        else:
            can_speed, assumed = "1000000", True
    elif ident["serial"]:
        protocol = "USB"

    missing = bool(not ident["canbus"] and ident["serial"].startswith("/") and not os.path.exists(ident["serial"]))
    raw, triplet = plugin_version()
    return {
        "missing": missing, "probe": probe, "choices": choices, "probe_named": bool(named), "via": via, "protocol": protocol,
        "can_speed": can_speed, "can_speed_assumed": assumed,
        "canbus_uuid": normalize_uuid(ident["canbus"]), "serial": ident["serial"],
        "device_name": device_name(ident["serial"]),
        "current_fw": current, "klipper": klipper_state(),
        "klippy_log": ident["log"], "section_files": ident["section_files"],
        "usb_scanned": scanned, "usb_scan": usb_scan, "dfu": dfu,
        "generic": generic, "generic_count": generic_count,
        "plugin": {"raw": raw, "version": triplet},
    }


# --------------------------------------------------------------------------------------
# Firmware table
# --------------------------------------------------------------------------------------

def firmware_versions(probe, protocol, can_speed, process="Update"):
    """Versions for this probe and link, newest first, each with its Full/Lite file and plugin need.
    process "Update" lists firmware flashed through Katapult; "DFU" the combined images for dfu-util."""
    kind = "Cartographer + Katapult" if process == "DFU" else "Cartographer"
    _, plugin = plugin_version()
    have = vtuple(plugin) if plugin else None
    versions = {}
    try:
        with open(CSV_PATH, newline="", encoding="utf-8") as f:
            for row in csv.DictReader(f):
                g = lambda k: (row.get(k) or "").strip()
                if (g("process"), g("firmware_type"), g("probe_version"), g("protocol")) != (
                        process, kind, probe, protocol):
                    continue
                speed = g("can_speed")
                if (speed != can_speed) if protocol == "CAN" else bool(speed):
                    continue
                lite = g("is_lite").lower() in ("yes", "true", "1", "y")
                # A K1-type host cannot keep up with Full over USB, so it is only offered Lite
                if process != "DFU" and protocol == "USB" and USB_BUILD == "lite" and not lite:
                    continue
                v = versions.setdefault(g("firmware_version"), {"paths": {"full": [], "lite": []}, "need": None})
                v["paths"]["lite" if lite else "full"].append(g("filepath"))
                need = vtuple(g("min_plugin_version")) if g("min_plugin_version") else None
                if need and (v["need"] is None or need > v["need"]):
                    v["need"] = need
    except OSError:
        return []
    out = []
    for ver in sorted(versions, key=lambda s: vtuple(s) or (0, 0, 0), reverse=True):
        v = versions[ver]
        builds = {k: sorted(p)[0] for k, p in v["paths"].items() if p}
        out.append({
            "version": ver,
            "builds": builds,
            "files": {k: os.path.basename(p) for k, p in builds.items()},
            "min_plugin": ".".join(str(x) for x in v["need"]) if v["need"] else "",
            # plugin_met: the installed plugin is new enough. plugin_ok: this version may be flashed;
            # a DFU recovery is not held back by the plugin, the page only shows the requirement.
            "plugin_met": v["need"] is None or (have is not None and have >= v["need"]),
            "plugin_ok": process == "DFU" or v["need"] is None or (have is not None and have >= v["need"]),
        })
    return out


def firmware_file(probe, protocol, can_speed, version, kind, process="Update"):
    """Absolute path of one firmware file, validated against firmware_list.csv."""
    for v in firmware_versions(probe, protocol, can_speed, process):
        if v["version"] == version:
            if not v["plugin_ok"]:
                raise JobError("Firmware %s needs cartographer3d-plugin %s or newer." % (version, v["min_plugin"]))
            rel = v["builds"].get(kind)
            if not rel:
                break
            path = os.path.realpath(os.path.join(FW_ROOT, rel))
            if not path.startswith(os.path.realpath(FW_ROOT) + os.sep) or not os.path.isfile(path):
                raise JobError("Firmware file not found: %s" % rel)
            return path
    raise JobError("No %s firmware %s is listed for this probe and connection." % (kind, version))


# --------------------------------------------------------------------------------------
# Custom firmware: .bin files the user adds from the page
# --------------------------------------------------------------------------------------

FLASH_BASE = 0x08000000
APP_OFFSET = 0x2000  # Katapult owns the first 8 KiB on every probe
PROBE_FLASH = {"v3": 32 * 1024, "v4": 128 * 1024, "c36": 128 * 1024}
MAX_CUSTOM = max(PROBE_FLASH.values())
RE_CUSTOM = re.compile(r"[A-Za-z0-9_][A-Za-z0-9._+-]{0,95}\.bin")


def klipper_dictionary(data):
    """The data dictionary Klipper compresses into every build (version, processor, pins), or {}."""
    for m in re.finditer(rb"\x78[\x01\x5e\x9c\xda]", data):
        try:
            d = json.loads(zlib.decompressobj().decompress(data[m.start():], 1 << 20))
        except (zlib.error, ValueError):
            continue
        if isinstance(d, dict) and isinstance(d.get("config"), dict):
            return d
    return {}


def starts_at(data, offset):
    """True if a program built to run from this flash offset starts there (valid stack and reset vector)."""
    if len(data) < offset + 8:
        return False
    stack, reset = struct.unpack_from("<II", data, offset)
    return (0x20000000 < stack <= 0x20020000 and reset & 1 == 1
            and FLASH_BASE + offset <= reset < FLASH_BASE + MAX_CUSTOM)


def check_custom(data, probe, protocol, can_speed, process="Update"):
    """(version, warnings) of a custom file that fits this probe and link; JobError says why one does not."""
    dfu = process == "DFU"
    if len(data) > PROBE_FLASH[probe] - (0 if dfu else APP_OFFSET):
        raise JobError("This file is too big for a Cartographer %s." % probe.upper())
    # A combined image runs from the start of flash; firmware for an update runs from after Katapult
    combined = (starts_at(data, 0) and struct.unpack_from("<I", data, 4)[0] < FLASH_BASE + APP_OFFSET
                and starts_at(data, APP_OFFSET))
    app = starts_at(data, APP_OFFSET if combined else 0)
    info = klipper_dictionary(data)
    config = info.get("config", {})
    if not app or not info:
        raise JobError("This is not Cartographer firmware: no Klipper firmware was found in it. "
                       "Bootloader and deployer files cannot be flashed here.")
    if dfu and not combined:
        raise JobError("This file has no Katapult bootloader in it. DFU recovery needs a combined "
                       "Katapult + Cartographer image.")
    if not dfu and combined:
        raise JobError("This is a combined Katapult + Cartographer image, which only DFU recovery can flash. "
                       "Use the file without Katapult.")
    if not dfu and struct.unpack_from("<I", data, 4)[0] < FLASH_BASE + APP_OFFSET:
        raise JobError("This firmware was not built for use with Katapult. Build it with an 8KiB bootloader offset.")
    mcu = str(config.get("MCU") or "").lower()
    if not mcu.startswith(PROBE_MCU[probe]):
        raise JobError("This firmware is for another processor (%s), not a Cartographer %s."
                       % (re.sub(r"[^a-z0-9]", "", mcu)[:20] or "unknown", probe.upper()))
    speed = config.get("CANBUS_FREQUENCY")
    built_for = "CAN at %s baud" % speed if speed else "USB"
    if bool(speed) != (protocol == "CAN") or (speed and str(speed) != can_speed):
        raise JobError("This firmware is built for %s, but the probe needs %s." % (
            built_for, "CAN at %s baud" % can_speed if protocol == "CAN" else "USB"))
    if "CANBUS_BRIDGE" in config or (speed and "RESERVE_PINS_USB" in config):
        raise JobError("This is USB to CAN bridge firmware, not probe firmware.")

    version = "".join(c for c in str(info.get("version") or "") if c.isprintable()).strip()[:60]
    named = probe_from_fw_name(version)
    if named and probe in SAME_MCU and named != probe:
        raise JobError("This firmware calls itself %s, which is for a Cartographer %s, not a %s."
                       % (version, named.upper(), probe.upper()))
    warnings = []
    if "cartographer" not in version.lower():
        warnings.append("It does not call itself Cartographer firmware. Klipper firmware for another board "
                        "with this processor looks the same from here.")
    elif probe in SAME_MCU and not named:
        warnings.append("It does not say whether it is for a V4 or a C36. They need different firmware.")
    if USB_BUILD == "lite" and protocol == "USB" and "lite" not in version.lower():
        warnings.append("It does not call itself a Lite build. This printer is too slow for a Full build over USB.")
    return version or "unnamed", warnings


def custom_path(name):
    if not RE_CUSTOM.fullmatch(name):
        raise JobError("That is not a custom firmware file name.")
    return os.path.join(CUSTOM_DIR, name)


def describe_custom(name, data, probe, protocol, can_speed, process):
    version, warnings = check_custom(data, probe, protocol, can_speed, process)
    return {"name": name, "version": version, "warnings": warnings, "size": len(data),
            "sha256": hashlib.sha256(data).hexdigest(), "path": custom_path(name)}


def read_custom(name):
    try:
        with open(custom_path(name), "rb") as f:
            return f.read(MAX_CUSTOM + 1)
    except OSError:
        raise JobError("The custom file %s is no longer on the printer. Add it again." % name)


def custom_files(probe, protocol, can_speed, process):
    """Files added earlier that fit this probe and link."""
    out = []
    try:
        names = sorted(n for n in os.listdir(CUSTOM_DIR) if RE_CUSTOM.fullmatch(n))
    except OSError:
        return out
    for name in names:
        try:
            out.append(describe_custom(name, read_custom(name), probe, protocol, can_speed, process))
        except JobError:
            continue
    return out


def add_custom(name, data, probe, protocol, can_speed, process):
    """Check an uploaded file and keep it. A file of the same name is replaced."""
    if not name.lower().endswith(".bin"):
        raise JobError("Choose a .bin file.")
    stem = re.sub(r"[^A-Za-z0-9._+-]+", "_", name[:-4]).lstrip(".+-")[:90] or "firmware"
    info = describe_custom(stem + ".bin", data, probe, protocol, can_speed, process)
    try:
        os.makedirs(CUSTOM_DIR, exist_ok=True)
        with open(os.path.join(CUSTOM_DIR, ".gitignore"), "w") as f:
            f.write("*\n")
        part = info["path"] + ".%d.part" % threading.get_ident()
        with open(part, "wb") as f:
            f.write(data)
        os.replace(part, info["path"])
    except OSError as e:
        raise JobError("The file could not be saved on the printer: %s" % (e.strerror or e))
    return info


def remove_custom(name):
    path = custom_path(name)
    if _job is not None and _job.state == "running":
        raise JobError("Wait for the running action to finish first.", "busy")
    try:
        os.remove(path)
    except FileNotFoundError:
        pass
    except OSError as e:
        raise JobError("The file could not be removed: %s" % (e.strerror or e))
    return {"removed": name}


def chosen_firmware(p, probe, protocol, can_speed, process="Update"):
    """Path of the file to flash: a listed version, or the exact custom file the user reviewed."""
    if p.get("custom"):
        name = str(p["custom"])
        info = describe_custom(name, read_custom(name), probe, protocol, can_speed, process)
        if info["sha256"] != p.get("sha256"):
            raise JobError("%s has changed since you reviewed it. Nothing was flashed. Choose it again." % name)
        return info["path"]
    kind = "lite" if p.get("kind") == "lite" else "full"
    return firmware_file(probe, protocol, can_speed, str(p.get("version") or ""), kind, process)


# --------------------------------------------------------------------------------------
# Jobs: one long-running action at a time, with a log the page polls
# --------------------------------------------------------------------------------------

class JobError(Exception):
    def __init__(self, message, code=""):
        super().__init__(message)
        self.code = code


class Job:
    def __init__(self, kind):
        self.kind = kind
        self.id = "%x" % int(time.time() * 1000)
        self.lines = []
        self.partial = ""
        self.state = "running"   # running | done | failed
        self.error = ""
        self.code = ""
        self.result = {}
        self.lock = threading.Lock()

    def log(self, text=""):
        with self.lock:
            self.lines.append(text)

    def run(self, cmd, cwd=None):
        """Run a command, streaming its output into the log (progress bars included)."""
        env = dict(os.environ, PYTHONUNBUFFERED="1")
        proc = subprocess.Popen(cmd, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        fd = proc.stdout.fileno()
        while True:
            chunk = os.read(fd, 4096)
            if not chunk:
                break
            with self.lock:
                for ch in chunk.decode("utf-8", "replace"):
                    if ch == "\n":
                        self.lines.append(self.partial)
                        self.partial = ""
                    elif ch == "\r":
                        self.partial = ""
                    else:
                        self.partial += ch
        code = proc.wait()
        with self.lock:
            if self.partial:
                self.lines.append(self.partial)
                self.partial = ""
        return code

    def snapshot(self, offset):
        with self.lock:
            return {
                "id": self.id, "kind": self.kind, "state": self.state,
                "lines": self.lines[offset:], "next": len(self.lines), "partial": self.partial,
                "error": self.error, "code": self.code, "result": self.result,
            }


_job = None
_job_lock = threading.Lock()


def start_job(kind, fn, params):
    global _job
    with _job_lock:
        if _job is not None and _job.state == "running":
            raise JobError("Another action (%s) is still running." % _job.kind, "busy")
        job = _job = Job(kind)

    def worker():
        try:
            fn(job, params)
            job.state = "done"
        except JobError as e:
            job.error, job.code = str(e), e.code
            job.log("ERROR: %s" % e)
            job.state = "failed"
        except Exception as e:  # keep the server alive whatever a flash tool does
            job.error = "%s: %s" % (type(e).__name__, e)
            job.log("ERROR: %s" % job.error)
            job.state = "failed"

    threading.Thread(target=worker, daemon=True).start()
    return job


def resolve_flash_tool(job=None):
    if not os.access(KLIPPY_PY, os.X_OK):
        raise JobError("Klipper Python not found: %s" % KLIPPY_PY)
    clone = os.path.join(BASEDIR, "katapult")
    candidates = [
        os.path.join(KLIPPER_DIR, "lib/canboot/flash_can.py"),
        os.path.join(KLIPPER_DIR, "lib/katapult/flashtool.py"),
        os.path.join(clone, "scripts/flashtool.py"),
    ]
    for t in candidates:
        if os.path.isfile(t):
            return t
    if job is not None:
        job.log("No Katapult flash tool found in Klipper; cloning Katapult into %s ..." % clone)
        job.run(["git", "clone", "--depth", "1", "https://github.com/Arksine/katapult.git", clone])
        if os.path.isfile(candidates[-1]):
            return candidates[-1]
    raise JobError("Could not find flash_can.py or flashtool.py under %s or %s." % (KLIPPER_DIR, clone))


def refuse_while_printing():
    if print_state()["printing"]:
        raise JobError("A print is in progress. Wait for it to finish before flashing the probe.", "printing")


def usb_enter_katapult(job, carto, allow_existing, probe=""):
    """Reboot a USB probe into Katapult and return the Katapult device path."""
    if not carto:
        existing = by_id("^usb-katapult_" + PROBE_MCU.get(probe, "")) or by_id("katapult")
        if not existing:
            raise JobError("No Cartographer probe found on USB. Is it plugged in via USB?")
        if not allow_existing:
            raise JobError("No Cartographer USB device found, but %s is already in the Katapult bootloader."
                           % os.path.basename(existing[0]), "katapult_only")
        job.log("Using the device already in Katapult: %s" % existing[0])
        return existing[0]

    scripts = os.path.join(KLIPPER_DIR, "scripts")
    if not os.path.isdir(scripts):
        raise JobError("Missing Klipper scripts directory: %s" % scripts)
    before = set(by_id("katapult"))
    job.log("Entering bootloader (%s) ..." % os.path.basename(carto))
    if job.run([KLIPPY_PY, "-c", "import sys, flash_usb as u; u.enter_bootloader(sys.argv[1])", carto],
               cwd=scripts) != 0:
        raise JobError("Could not put the probe into its bootloader.")

    job.log("Waiting for the Katapult device to appear ...")
    serial = re.escape(carto.rsplit("_", 1)[-1])
    for i in range(1, 31):
        time.sleep(1)
        # Katapult keeps the chip serial: prefer this probe, accept a newly appeared Katapult device
        # after 5 s, but never a board that was already waiting in Katapult
        found = by_id("katapult.*" + serial) or ([d for d in by_id("katapult") if d not in before] if i >= 5 else [])
        if found:
            return found[0]
    raise JobError("No Katapult device appeared after 30 seconds.")


def run_flash_tool(job, tool, firmware, args):
    job.log("Flashing %s ..." % os.path.basename(firmware))
    if job.run([KLIPPY_PY, tool, "-f", firmware] + args) != 0:
        raise JobError("%s reported an error. The log above has the details." % os.path.basename(tool))
    job.log("%s finished." % os.path.basename(tool))


def check_link(p):
    probe, protocol, speed = p.get("probe"), p.get("protocol"), str(p.get("can_speed") or "")
    if probe not in PROBES or protocol not in ("USB", "CAN"):
        raise JobError("Unknown probe type or connection.")
    if protocol == "CAN" and speed not in ("250000", "500000", "1000000"):
        raise JobError("Unknown CAN speed.")
    return probe, protocol, speed if protocol == "CAN" else ""


def job_flash(job, p):
    probe, protocol, speed = check_link(p)
    firmware = chosen_firmware(p, probe, protocol, speed)
    refuse_while_printing()
    tool = resolve_flash_tool(job)

    if protocol == "USB":
        # The page names the exact device the user confirmed; nothing else may be flashed in its place
        name = os.path.basename(str(p.get("device") or ""))
        if name:
            carto = [d for d in by_id("") if os.path.basename(d) == name]
            if not carto:
                raise JobError("%s is no longer connected. Nothing was flashed." % name)
            if probe not in mcu_probes(usb_mcu(name) or "none"):
                raise JobError("%s does not have a Cartographer %s's processor. Nothing was flashed." % (name, probe.upper()))
            job.log("Flashing the device you confirmed as the probe: %s" % carto[0])
        else:
            carto = by_id("cartographer")
        if name and re.search("katapult|canboot", name, re.I):
            dev = carto[0]
        else:
            dev = usb_enter_katapult(job, carto[0] if carto else "", bool(p.get("allow_katapult")), probe)
        run_flash_tool(job, tool, firmware, ["-d", dev])
        # The page shows the new serial path (it is what goes in the Klipper config after a CAN -> USB switch)
        # A custom build may use any USB name, so only its chip serial is certain
        name = r"^usb-(?!katapult|canboot)" if p.get("custom") else r"^usb-Cartographer(C36)?_"
        found = []
        for _ in range(10):
            time.sleep(1)
            found = by_id(name + ".*" + re.escape(chip_serial(dev)))
            if found:
                break
        job.result = {"device": found[0] if found else ""}
        return

    iface = str(p.get("can_interface") or "can0").strip().lower()
    uuid = normalize_uuid(p.get("uuid"))
    if not RE_CAN_IF.match(iface):
        raise JobError("That CAN interface name is not valid.")
    if uuid:
        if not RE_UUID.match(uuid):
            raise JobError("The CAN UUID should be 12 hexadecimal characters.")
        job.log("Using CAN interface %s, uuid %s" % (iface, uuid))
        run_flash_tool(job, tool, firmware, ["-i", iface, "-u", uuid])
    else:
        existing = by_id("katapult")
        if not existing:
            raise JobError("No canbus_uuid in the Klipper config and no Katapult USB device connected.")
        run_flash_tool(job, tool, firmware, ["-d", existing[0]])


def job_deployer(job, p):
    """Step 1 of a connection switch: replace the bootloader with Katapult for the other connection.
    direction "can": the probe is on USB now, deployer goes in through USB Katapult.
    direction "usb": the probe is on CAN now, deployer goes in over the CAN bus."""
    probe = p.get("probe")
    if probe not in PROBES:
        raise JobError("Unknown probe type.")
    to_usb = p.get("direction") == "usb"
    speed = str(p.get("can_speed") or "")
    deployer = deployer_path(probe, "usb" if to_usb else speed)
    if not deployer:
        raise JobError("There is no Katapult deployer for that probe and connection in this copy of the firmware.")
    refuse_while_printing()
    tool = resolve_flash_tool(job)

    if to_usb:
        iface = str(p.get("can_interface") or "can0").strip().lower()
        uuid = normalize_uuid(p.get("uuid"))
        if not RE_CAN_IF.match(iface):
            raise JobError("That CAN interface name is not valid.")
        if not RE_UUID.match(uuid):
            raise JobError("The CAN UUID should be 12 hexadecimal characters.")
        job.log("Using CAN interface %s, uuid %s" % (iface, uuid))
        run_flash_tool(job, tool, deployer, ["-i", iface, "-u", uuid])
        job.log("Giving the deployer a moment to install USB Katapult - do not unplug yet ...")
        time.sleep(5)
        job.log("Done. The probe now only answers on USB.")
    else:
        carto = by_id(r"^usb-Cartographer(C36)?_")
        if not carto:
            raise JobError("No Cartographer probe found on USB. Is it connected by USB?")
        named = probe_from_usb_name(carto[0])
        if named and PROBE_MCU[named] != PROBE_MCU[probe]:
            raise JobError("The probe on USB is not a Cartographer %s: its processor is different." % probe.upper())
        dev = usb_enter_katapult(job, carto[0], False)
        run_flash_tool(job, tool, deployer, ["-d", dev])
        job.log("Giving the deployer a moment to install CAN Katapult - do not unplug yet ...")
        time.sleep(5)
        job.log("Done. The probe now only answers on CAN.")
    # Real paths on this host, for the "finish by hand" command the page shows
    job.result = {"python": KLIPPY_PY, "tool": tool, "fw_root": FW_ROOT}


def job_dfu(job, p):
    """Write a combined Katapult + Cartographer image to the one device in DFU mode."""
    probe, protocol, speed = check_link(p)
    firmware = chosen_firmware(p, probe, protocol, speed, "DFU")
    if shutil.which("dfu-util") is None:
        raise JobError("dfu-util is not installed. Install it on the printer with: sudo apt install dfu-util")
    devices = dfu_devices()
    if not devices:
        raise JobError("No device in DFU mode is connected.")
    if len(devices) > 1:
        raise JobError("%d devices in DFU mode are connected. Unplug all but the probe." % len(devices))
    cmd = ["dfu-util", "-d", DFU_ID, "-R", "-a", "0", "-s", "0x08000000:leave", "-D", firmware]
    prefix = dfu_prefix(devices[0])
    if prefix is None:
        # The page shows this command in its own box with a copy button
        job.result = {"command": "sudo " + " ".join(shlex.quote(c) for c in cmd)}
        raise JobError("dfu-util needs root to open this USB device, and this page cannot ask for a password. "
                       "Run the command below in a terminal on the printer instead.", "needs_root")
    job.log("Device: %s" % devices[0])
    job.log(" ".join(prefix + cmd))
    before = set(by_id(""))
    start = len(job.lines)
    code = job.run(prefix + cmd)
    # ":leave" makes some chips drop off the bus before dfu-util reads the final status, which it
    # reports as an error even though the image is written; trust its own "downloaded" line.
    if code != 0 and not any("File downloaded successfully" in l for l in job.lines[start:]):
        raise JobError("dfu-util did not finish, so the probe has not been flashed correctly. "
                       "Leave it in DFU mode (or put it back) and try again.")
    if protocol == "CAN":
        job.log("The image was written. The probe now talks CAN, so it will not show up on USB.")
        return
    job.log("The image was written. Waiting for the probe to restart ...")
    # In DFU mode the probe had no by-id name, so it is the one that was not there before the flash;
    # any other probe already plugged in is not it. Katapult may show up briefly before the firmware.
    found = []
    for _ in range(10):
        time.sleep(1)
        found = [d for d in by_id("_" + PROBE_MCU[probe]) if d not in before
                 and not re.search("katapult|canboot", os.path.basename(d), re.I)]
        if found:
            break
    job.result = {"device": found[0] if found else ""}
    job.log("The probe is back on USB as %s" % found[0] if found else "The probe has not shown up on USB yet.")


def job_plugin_upgrade(job, p):
    if not os.access(PIP, os.X_OK):
        raise JobError("%s not found. Upgrade cartographer3d-plugin manually." % PIP)
    job.log("%s install --upgrade cartographer3d-plugin" % PIP)
    if job.run([PIP, "install", "--upgrade", "cartographer3d-plugin"]) != 0:
        raise JobError("pip could not upgrade the plugin. The log above has the details.")
    raw, _ = plugin_version()
    job.result = {"plugin": raw}
    job.log("cartographer3d-plugin is now %s." % (raw or "unknown"))


JOBS = {"flash": job_flash, "deployer": job_deployer, "plugin_upgrade": job_plugin_upgrade, "dfu": job_dfu}


# --------------------------------------------------------------------------------------
# Other actions
# --------------------------------------------------------------------------------------

def switch_device():
    """USB -> CAN: the probe on USB, its type, its CAN UUID when known, and the CAN speeds on offer."""
    carto = by_id(r"^usb-Cartographer(C36)?_")
    out = {"device": carto[0] if carto else "", "probe": "", "suggested": "", "uuid": "",
           "speeds": {pr: [sp for sp in ("1000000", "500000", "250000") if deployer_path(pr, sp)]
                      for pr in PROBES},
           "choices": list(PROBES)}
    if carto:
        out["probe"] = probe_from_usb_name(carto[0])
        if out["probe"] != "v3":  # the Cartographer3D API maps a V4's or C36's USB name to its CAN UUID
            rec = api_device("%s/q/device_name/%s" % (
                API_ROOT, urllib.parse.quote(os.path.basename(carto[0]), safe="")))
            uuid = normalize_uuid((rec or {}).get("device_uuid"))
            out["uuid"] = uuid if RE_UUID.match(uuid) else ""
            if rec is not None or out["probe"]:
                # Only a C36 has a USB name of its own; the user can still correct it
                out["suggested"] = "c36" if out["probe"] == "c36" else ""
                out["probe"], out["choices"] = "", SAME_MCU
    return out


def switch_usb_status(probe):
    """CAN -> USB: Katapult devices on USB once the probe has been moved, this probe's processor first."""
    mine = by_id("^usb-katapult_" + PROBE_MCU[probe]) if probe in PROBE_MCU else []
    return {"devices": mine or by_id("katapult"), "matched": bool(mine),
            "deployers": {pr: bool(deployer_path(pr, "usb")) for pr in PROBES}}


def can_status(iface, query):
    if not RE_CAN_IF.match(iface):
        raise JobError("That CAN interface name is not valid.")
    up = False
    try:
        out = subprocess.run(["ip", "-o", "link", "show", iface], capture_output=True, text=True, timeout=5).stdout
        up = bool(re.search(r"<[^>]*\bUP\b[^>]*>", out))
    except Exception:
        pass
    res = {"interface": iface, "up": up, "nodes": [], "output": ""}
    if up and query:
        try:
            tool = resolve_flash_tool()
            out = subprocess.run([KLIPPY_PY, tool, "-i", iface, "-q"],
                                 capture_output=True, text=True, timeout=30)
            res["output"] = (out.stdout + out.stderr).strip()
            for m in re.finditer(r"UUID:\s*([0-9a-fA-F]{12})(?:,\s*Application:\s*(\S+))?", res["output"]):
                res["nodes"].append({"uuid": m.group(1).lower(), "app": m.group(2) or ""})
        except JobError as e:
            res["output"] = str(e)
        except Exception as e:
            res["output"] = "CAN query failed: %s" % e
    return res


def firmware_restart(abort_print):
    st = print_state()
    if not st["reachable"]:
        raise JobError("Moonraker is not reachable. Run FIRMWARE_RESTART from your printer's console.", "moonraker")
    if st["klipper"] in KLIPPER_SILENT:
        raise JobError("Klipper is not running or is still connecting to its boards, so it cannot be restarted from here.")
    if st["printing"] and not abort_print:
        raise JobError("A print is in progress (%s). Restarting will abort it." % st["state"], "printing")
    if moonraker("/printer/firmware_restart", method="POST") is None:
        raise JobError("Could not send FIRMWARE_RESTART. Run it from your printer's console.")
    return {"restarted": True}


def send_report(p):
    fields = {}
    for key in ("protocol", "identifier", "firmware", "flavour", "probe_version", "baudrate"):
        val = str(p.get(key) or "").strip()
        if val:
            fields[key] = val[:120]
    if not fields.get("identifier") or fields.get("protocol") not in ("USB", "CAN"):
        raise JobError("Nothing to report: the probe's identifier is not known.")
    status, _ = http_request("%s/report?%s" % (API_ROOT, urllib.parse.urlencode(fields)), timeout=25)
    if not 200 <= status < 300:
        raise JobError("The report could not be sent (network or server error).")
    return {"sent": True}


# --------------------------------------------------------------------------------------
# HTTP
# --------------------------------------------------------------------------------------

class Handler(BaseHTTPRequestHandler):
    server_version = "CartographerWebFlasher/1"
    public = False
    extra_hosts = ()

    def log_message(self, fmt, *args):
        if self.path.startswith("/api/job?"):
            return  # polling noise
        sys.stderr.write("%s %s\n" % (self.address_string(), fmt % args))

    # -- access control: local network only, and no cross-site or DNS-rebinding requests --
    def allowed(self):
        if self.public:
            return True
        try:
            ip = ipaddress.ip_address(self.client_address[0].split("%")[0])
            mapped = getattr(ip, "ipv4_mapped", None)
            ip = mapped or ip
            if not (ip.is_loopback or ip.is_private or ip.is_link_local):
                return False
        except ValueError:
            return False
        host = (self.headers.get("Host") or "").strip().lower()
        host = host[1:host.index("]")] if host.startswith("[") and "]" in host else host.split(":")[0]
        try:
            ipaddress.ip_address(host)
            return True
        except ValueError:
            pass
        return ("." not in host or host.endswith((".local", ".lan", ".home", ".internal"))
                or host in (socket.gethostname().lower(), socket.getfqdn().lower()) or host in self.extra_hosts)

    def send_json(self, data, status=200):
        body = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def send_file(self, path, ctype):
        try:
            with open(path, "rb") as f:
                body = f.read()
        except OSError:
            return self.send_json({"error": "Not found"}, 404)
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if not self.allowed():
            return self.send_json({"error": "This page is only available on the local network."}, 403)
        url = urllib.parse.urlsplit(self.path)
        q = {k: v[0] for k, v in urllib.parse.parse_qs(url.query).items()}
        try:
            if url.path in ("/", "/index.html"):
                return self.send_file(PAGE, "text/html; charset=utf-8")
            m = re.fullmatch(r"/resources/([A-Za-z0-9_-]+)\.(png|webp)", url.path)
            if m:  # any image in resources/, so new artwork needs no server change
                return self.send_file(os.path.join(RESOURCES, "%s.%s" % m.groups()), "image/" + m.group(2))
            if url.path == "/api/detect":
                return self.send_json(detect())
            if url.path == "/api/devices":
                return self.send_json(list_devices())
            if url.path == "/api/firmware":
                probe, protocol, speed = check_link(q)
                raw, version = plugin_version()
                process = "DFU" if q.get("process") == "dfu" else "Update"
                return self.send_json({"versions": firmware_versions(probe, protocol, speed, process),
                                       "custom": custom_files(probe, protocol, speed, process),
                                       "plugin": {"raw": raw, "version": version}})
            if url.path == "/api/job":
                if _job is None:
                    return self.send_json({"state": "none"})
                return self.send_json(_job.snapshot(max(0, int(q.get("offset", "0") or 0))))
            if url.path == "/api/dfu":
                return self.send_json(dfu_status())
            if url.path == "/api/printer":
                return self.send_json(print_state())
            if url.path == "/api/switch/device":
                return self.send_json(switch_device())
            if url.path == "/api/switch/usb":
                return self.send_json(switch_usb_status(q.get("probe", "")))
            if url.path == "/api/can":
                return self.send_json(can_status(q.get("interface", "can0").strip().lower(), q.get("query") == "1"))
        except JobError as e:
            return self.send_json({"error": str(e), "code": e.code}, 400)
        except Exception as e:
            return self.send_json({"error": "%s: %s" % (type(e).__name__, e)}, 500)
        self.send_json({"error": "Not found"}, 404)

    def receive_custom(self, q):
        """The request body is the firmware file itself."""
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        try:
            if length > MAX_CUSTOM:
                raise JobError("This file is too big to be probe firmware.")
            data = self.rfile.read(max(0, length))
            if not data or len(data) != length:
                raise JobError("The file is empty or did not arrive complete. Try again.")
            probe, protocol, speed = check_link(q)
            process = "DFU" if q.get("process") == "dfu" else "Update"
            return self.send_json(add_custom(q.get("name", ""), data, probe, protocol, speed, process))
        except JobError as e:
            return self.send_json({"error": str(e), "code": e.code}, 400)
        except Exception as e:
            return self.send_json({"error": "%s: %s" % (type(e).__name__, e)}, 500)

    def do_POST(self):
        # The custom header cannot be sent cross-site without a CORS preflight, which is never granted
        if not self.allowed() or self.headers.get("X-Carto-Flasher") != "1":
            return self.send_json({"error": "This page is only available on the local network."}, 403)
        url = urllib.parse.urlsplit(self.path)
        if url.path == "/api/custom":
            return self.receive_custom({k: v[0] for k, v in urllib.parse.parse_qs(url.query).items()})
        try:
            length = int(self.headers.get("Content-Length") or 0)
            p = json.loads(self.rfile.read(min(length, 65536)) or b"{}")
            if not isinstance(p, dict):
                raise ValueError
        except ValueError:
            return self.send_json({"error": "Bad request"}, 400)
        path = url.path
        try:
            if path == "/api/custom/remove":
                return self.send_json(remove_custom(str(p.get("name") or "")))
            if path == "/api/job/start":
                fn = JOBS.get(p.get("action"))
                if fn is None:
                    return self.send_json({"error": "Unknown action"}, 400)
                return self.send_json({"id": start_job(p["action"], fn, p).id})
            if path == "/api/restart":
                return self.send_json(firmware_restart(p.get("abort_print") is True))
            if path == "/api/report":
                return self.send_json(send_report(p))
        except JobError as e:
            return self.send_json({"error": str(e), "code": e.code}, 409 if e.code else 400)
        except Exception as e:
            return self.send_json({"error": "%s: %s" % (type(e).__name__, e)}, 500)
        self.send_json({"error": "Not found"}, 404)


def main():
    ap = argparse.ArgumentParser(description="Cartographer3D web flasher")
    ap.add_argument("--host", default="0.0.0.0", help="address to listen on (default: all interfaces)")
    ap.add_argument("--port", type=int, default=4000)
    ap.add_argument("--allow-host", action="append", default=[], metavar="NAME",
                    help="extra hostname the page may be opened under (repeatable)")
    ap.add_argument("--public", action="store_true",
                    help="answer clients outside the local network too (not recommended)")
    args = ap.parse_args()
    Handler.public = args.public
    Handler.extra_hosts = tuple(h.lower() for h in args.allow_host)

    ThreadingHTTPServer.daemon_threads = True
    try:
        server = ThreadingHTTPServer((args.host, args.port), Handler)
    except OSError as e:
        sys.exit("Could not listen on %s:%d - %s" % (args.host, args.port, e))

    addr = "localhost"
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("192.0.2.1", 9))  # no packet is sent; this only picks the outgoing interface
        addr = s.getsockname()[0]
        s.close()
    except OSError:
        pass
    print("Cartographer web flasher is running.")
    print("  Open http://%s:%d in a browser on the same network." % (addr, args.port))
    print("  Press Ctrl+C to stop.")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopped.")


if __name__ == "__main__":
    main()
