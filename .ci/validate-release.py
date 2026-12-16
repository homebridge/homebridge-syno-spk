#!/usr/bin/env python3
"""Checks a Homebridge release for Synology. Needs only Python 3.9 or newer, and no secret.

validate-release.py packages <version> <folder>
    Before publishing. The folder holds the release's synology-spk-repo.json and .spk files.
validate-release.py live <feed.json> [--wait <seconds>]
    After publishing. Checks that users get this feed. --wait: keep trying for this long.
"""
import argparse
import hashlib
import json
import struct
import sys
import tarfile
import time
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FEED_URL = "https://repo.homebridge.io/synology-spk-repo.json"
SOURCE_URL = "https://synology.homebridge.io/"  # what users enter in Package Center
DOWNLOADS = "https://github.com/homebridge/homebridge-syno-spk/releases/download"

SPK_FILES = [
    "INFO", "package.tgz", "PACKAGE_ICON.PNG", "PACKAGE_ICON_256.PNG", "conf/privilege", "conf/resource",
    "conf/systemd/pkguser-homebridge.service", "scripts/preinst", "scripts/postinst", "scripts/preuninst",
    "scripts/postuninst", "scripts/preupgrade", "scripts/postupgrade", "scripts/start-stop-status",
]
PAYLOAD_FILES = [
    "app/start.sh", "app/source.sh", "app/hb-service", "app/hb-shell", "app/homebridge.sc", "app/bin/node",
    "app/lib/node_modules/homebridge-config-ui-x/package.json",
    "app/lib/node_modules/homebridge-config-ui-x/dist/bin/hb-service.js", "ui/config",
]
EXECUTABLES = ["app/start.sh", "app/hb-service", "app/hb-shell", "app/bin/node"]
# "arch" in the INFO file -> CPU type (e_machine) in the header of the bundled Node.js
X86_64, X86, ARM64, ARM32 = 62, 3, 183, 40
CPU = {"x86_64": X86_64, "i686": X86, "armv8": ARM64, "armada37xx": ARM64, "armv7": ARM32, "armada38x": ARM32}

failures = 0


def check(good, text, detail=""):
    global failures
    if good:
        print(f"  ok    {text}")
    else:
        failures += 1
        print(f"  FAIL  {text}" + (f": {detail}" if detail else ""))
    return bool(good)


def load_feed(text):
    """The feed as {device type: package}. Raises ValueError when it does not have that form."""
    feed = json.loads(text)
    if not isinstance(feed, dict) or not feed:
        raise ValueError("the feed is empty or not an object")
    result = {}
    for device, packages in feed.items():
        if not isinstance(packages, list) or len(packages) != 1 or not isinstance(packages[0], dict):
            raise ValueError(f"{device} must have exactly one package")
        missing = [k for k in ("package", "version", "link", "size", "md5") if not packages[0].get(k)]
        if missing:
            raise ValueError(f"{device} has no {', '.join(missing)}")
        result[device] = packages[0]
    return result


def members(archive):
    """Files in a tar archive, by name without a leading ./"""
    return {m.name[2:] if m.name.startswith("./") else m.name: m for m in archive}


def check_spk(path, version, devices, retired):
    with tarfile.open(path) as spk:
        files = members(spk)
        missing = [f for f in SPK_FILES if f not in files]
        if not check(not missing, "it has every file DSM needs", ", ".join(missing)):
            return
        lines = spk.extractfile(files["INFO"]).read().decode().splitlines()
        info = {k: v.strip('"') for k, _, v in (line.partition("=") for line in lines)}
        arch = info.get("arch", "")
        check(info.get("package") == "homebridge", "INFO: the package is homebridge", info.get("package"))
        check(info.get("version") == version, f"INFO: the version is {version}", info.get("version"))
        check(arch in devices, f"INFO: the feed offers it to its own device type ({arch})", ", ".join(devices))
        not_executable = [f for f in SPK_FILES if f.startswith("scripts/") and not files[f].mode & 0o100]
        check(not not_executable, "the install scripts can be run", ", ".join(not_executable))

        with tarfile.open(fileobj=spk.extractfile(files["package.tgz"])) as payload:
            inside = members(payload)
            missing = [f for f in PAYLOAD_FILES if f not in inside]
            if not check(not missing, "Homebridge's own files are there", ", ".join(missing)):
                return
            not_executable = [f for f in EXECUTABLES if not inside[f].mode & 0o100]
            check(not not_executable, "the programs can be run", ", ".join(not_executable))
            header = payload.extractfile(inside["app/bin/node"]).read(20)
            cpu = struct.unpack("<H", header[18:20])[0] if header[:4] == b"\x7fELF" else None
            right_cpu = cpu is not None and cpu == CPU.get(arch)
            if retired and not right_cpu:
                # an old release must stay publishable (rollback); its package is not built any more
                print(f"  warn  Node.js is not built for this CPU ({arch}); this package is no longer built")
            else:
                check(right_cpu, f"Node.js is built for this CPU ({arch})", f"ELF machine {cpu}")
            ui = json.load(payload.extractfile(inside["app/lib/node_modules/homebridge-config-ui-x/package.json"]))
            print(f"  info  Homebridge UI {ui.get('version')}, {info.get('os_min_ver')} or newer")


def check_packages(version, folder):
    print("=== The feed file")
    try:
        feed = load_feed((folder / "synology-spk-repo.json").read_text())
    except (OSError, ValueError) as error:
        check(False, "the feed file can be read", error)
        return
    check(True, f"the feed file can be read ({len(feed)} device types)")

    platforms = json.loads((ROOT / "repo/device-types.json").read_text())
    for platform, devices in platforms.items():
        wanted = f"{DOWNLOADS}/{version}/homebridge-{platform}-{version}.spk"
        wrong = [d for d in devices if feed.get(d, {}).get("link") != wanted]
        check(not wrong, f"{platform}: each of its device types gets this package", ", ".join(wrong))
    wrong = [d for d, p in feed.items() if p["version"] != version or p["package"] != "homebridge"]
    check(not wrong, f"every device type gets homebridge {version}", ", ".join(wrong))
    linked = {p["link"].rsplit("/", 1)[-1] for p in feed.values()}
    unused = [f.name for f in folder.glob("*.spk") if f.name not in linked]
    check(not unused, "every package of the release is in the feed", ", ".join(unused))

    for link in sorted({p["link"] for p in feed.values()}):
        name = link.rsplit("/", 1)[-1]
        print(f"\n=== {name}")
        devices = [d for d, p in feed.items() if p["link"] == link]
        check(link == f"{DOWNLOADS}/{version}/{name}", "the link points to this release", link)
        path = folder / name
        if not check(path.is_file(), "the release has this file"):
            continue
        data = path.read_bytes()
        check(all(feed[d]["size"] == len(data) for d in devices), "the size matches the feed", len(data))
        md5 = hashlib.md5(data).hexdigest()
        check(all(feed[d]["md5"] == md5 for d in devices), "the checksum matches the feed", md5)
        try:
            check_spk(path, version, devices, retired=name.split("-")[1] not in platforms)
        except (tarfile.TarError, OSError, EOFError, ValueError) as error:
            check(False, "the package can be opened", error)


def get(url, method="GET"):
    # Cloudflare can refuse Python's own name, so give another one
    request = urllib.request.Request(url, method=method, headers={"User-Agent": "homebridge-release-check"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return response.headers, response.read()


def live_problems(feed):
    """What is wrong with the live sites, as a list of texts."""
    problems = []
    try:
        if load_feed(get(FEED_URL)[1]) != feed:
            problems.append(f"{FEED_URL} is not the feed of this release")
    except (OSError, ValueError) as error:
        problems.append(f"{FEED_URL}: {error}")
    for device, package in feed.items():
        # the same question a Synology device asks
        query = urllib.parse.urlencode({
            "language": "enu", "unique": f"synology_{device}_check", "arch": device, "major": 7, "minor": 2,
            "build": 72806, "package_update_channel": "stable"})
        try:
            offered = json.loads(get(f"{SOURCE_URL}?{query}")[1])["packages"]
            found = [{k: p.get(k) for k in ("version", "link", "size", "md5")} for p in offered]
            if found != [{k: package[k] for k in ("version", "link", "size", "md5")}]:
                versions = ", ".join(str(p["version"]) for p in found) or "nothing"
                problems.append(f"{device}: {SOURCE_URL} offers {versions}, not this release of {package['version']}")
        except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
            problems.append(f"{device}: {SOURCE_URL}: {error!r}")
    return problems


def check_live(feed_file, wait):
    feed = load_feed(feed_file.read_text())
    print("=== What users get")
    end = time.monotonic() + wait
    while (problems := live_problems(feed)) and time.monotonic() < end:
        print(f"  ...   {len(problems)} not right yet ({problems[0]}), trying again in 20 seconds", flush=True)
        time.sleep(20)
    for problem in problems:
        check(False, problem)
    if not problems:
        check(True, f"{FEED_URL} is the feed of this release")
        check(True, f"{SOURCE_URL} offers the right package to all {len(feed)} device types")
    for link, size in sorted({(p["link"], p["size"]) for p in feed.values()}):
        try:
            length = int(get(link, "HEAD")[0].get("Content-Length", -1))
            check(length == size, f"{link} can be downloaded", f"{length} bytes, the feed says {size}")
        except OSError as error:
            check(False, f"{link} can be downloaded", error)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    packages = commands.add_parser("packages")
    packages.add_argument("version")
    packages.add_argument("folder", type=Path)
    live = commands.add_parser("live")
    live.add_argument("feed", type=Path)
    live.add_argument("--wait", type=int, default=0)
    args = parser.parse_args()
    if args.command == "packages":
        check_packages(args.version, args.folder)
    else:
        check_live(args.feed, args.wait)
    print(f"\n{failures} check(s) failed." if failures else "\nAll checks passed.")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
