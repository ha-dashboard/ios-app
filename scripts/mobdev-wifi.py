#!/usr/bin/env python3
"""Reach an iOS 15-16 device over Wi-Fi when usbmuxd does not list it.

`idevice_id -n`, `ideviceinstaller -n` and `xcrun devicectl` all depend on
usbmuxd or CoreDevice discovering the device. When they report "not found"
but the device answers ping and TCP port 62078, connect to lockdownd directly:
usbmuxd still serves the pair record, and a heartbeat thread keeps the device
from closing every service connection (without it each call fails with
ConnectionAbortedError).

Usage:
  scripts/mobdev-wifi.py find                       # Bonjour: name, model, iOS, address
  scripts/mobdev-wifi.py info    <host> <udid>      # app version, battery, lock state
  scripts/mobdev-wifi.py crashes <host> <udid> <dir>  # copy app + Jetsam reports
  scripts/mobdev-wifi.py logs    <host> <udid> <dir>  # copy Documents/*.txt and *.log

BUNDLE_ID is read from the environment, as in the other scripts (.env).
Needs pymobiledevice3 (`brew install pymobiledevice3` or pip).
"""
import os
import shutil
import sys
import threading
import time

try:
    from pymobiledevice3.lockdown import create_using_tcp
except ImportError:
    # pymobiledevice3 is usually installed for a different interpreter: reuse it.
    cli = shutil.which("pymobiledevice3")
    interpreter = open(cli).readline()[2:].strip() if cli else ""
    if not interpreter or os.path.realpath(interpreter) == os.path.realpath(sys.executable):
        sys.exit("pymobiledevice3 is not installed")
    os.execv(interpreter, [interpreter, *sys.argv])

from pymobiledevice3.pair_records import get_usbmux_pairing_record
from pymobiledevice3.services.crash_reports import CrashReportsManager
from pymobiledevice3.services.house_arrest import HouseArrestService
from pymobiledevice3.services.installation_proxy import InstallationProxyService

REPORT_MARKERS = ("HA Dashboard", "HADashboard", "JetsamEvent")
LOG_SUFFIXES = (".txt", ".log")


def connect(host, udid):
    record = get_usbmux_pairing_record(identifier=udid)
    if record is None:
        sys.exit("usbmuxd has no pair record for this UDID: pair once over USB")
    lockdown = create_using_tcp(host, identifier=udid, autopair=False, pair_record=record)
    if not lockdown.paired:
        sys.exit("device refused the pair record")

    def heartbeat():
        try:
            service = lockdown.start_lockdown_service("com.apple.mobile.heartbeat")
            while True:
                service.recv_plist()
                service.send_plist({"Command": "Polo"})
        except Exception as error:  # the main thread reports its own failure
            print(f"heartbeat ended: {type(error).__name__}", file=sys.stderr)

    threading.Thread(target=heartbeat, daemon=True).start()
    time.sleep(2)
    return lockdown


def find():
    os.execvp("pymobiledevice3", ["pymobiledevice3", "bonjour", "mobdev2"])


def info(lockdown):
    bundle_id = os.environ.get("BUNDLE_ID", "")
    print(f"iOS {lockdown.product_version}, locked: {lockdown.get_value(key='PasswordProtected')}")
    battery = lockdown.get_value("com.apple.mobile.battery")
    print(f"battery {battery.get('BatteryCurrentCapacity')}%, external power: {battery.get('ExternalConnected')}")
    with InstallationProxyService(lockdown=lockdown) as proxy:
        app = proxy.get_apps(application_type="User", bundle_identifiers=[bundle_id]).get(bundle_id)
    if app is None:
        print(f"{bundle_id or 'BUNDLE_ID'}: not installed")
    else:
        print(f"app {app.get('CFBundleShortVersionString')} ({app.get('CFBundleVersion')})")


def crashes(lockdown, out):
    manager = CrashReportsManager(lockdown)
    names = manager.ls("/", depth=2)
    hits = sorted(name for name in names if any(marker in name for marker in REPORT_MARKERS))
    print(f"{len(names)} reports on device, {len(hits)} for the app or Jetsam")
    for name in hits:
        print(f"  {name}")
        manager.pull(out, entry=name, erase=False)


def logs(lockdown, out):
    with HouseArrestService(lockdown=lockdown, bundle_id=os.environ["BUNDLE_ID"]) as container:
        for name in container.listdir("/Documents"):
            if name.endswith(LOG_SUFFIXES):
                data = container.get_file_contents(f"/Documents/{name}")
                with open(os.path.join(out, name), "wb") as handle:
                    handle.write(data)
                print(f"  {name}: {len(data)} bytes")


def main(argv):
    if len(argv) == 2 and argv[1] == "find":
        find()
    if len(argv) == 4 and argv[1] == "info":
        info(connect(argv[2], argv[3]))
    elif len(argv) == 5 and argv[1] in ("crashes", "logs"):
        os.makedirs(argv[4], exist_ok=True)
        (crashes if argv[1] == "crashes" else logs)(connect(argv[2], argv[3]), argv[4])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv)
