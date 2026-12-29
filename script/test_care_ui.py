"""From the repo root after swift test: LC_ALL=C python3 -B script/test_care_ui.py "$R" --compare --repeat 3."""
import argparse
import os
import plistlib
import signal
import subprocess
import tempfile
import uuid
from pathlib import Path

from release import harness, interrupted, preflight, require


def build(run, work, baseline):
    debug = run / ("build47" if baseline else "build") / "out"
    products = debug / "Products/Debug"
    objects = debug / "Intermediates.noindex/TidyBeacon.build/Debug/TidyBeacon-p.build/Objects-normal/arm64"
    parts = sorted(p for p in objects.glob("*.o") if p.name != "DiskCoveApp.o")
    require(parts and debug.resolve() == debug, "Expected a local arm64 debug build inside this run")
    binary = work / ("TidyBeaconCareFixture" + uuid.uuid4().hex)
    cache = run / "cache/care-ui"
    require(cache.resolve() == cache, "Invalid module cache")
    subprocess.run(["swiftc", "-parse-as-library", "-warnings-as-errors", "-target", "arm64-apple-macos14.0",
                    "-module-cache-path", cache, "-I", objects, "-I", products,
                    "-F", products / "PackageFrameworks", "script/test_care_ui.swift",
                    products / "CoveCore.o", *parts, "-o", binary], check=True)
    return binary


def measure(run, binary, load):
    def preferences():
        return plistlib.loads(subprocess.check_output(["/usr/bin/defaults", "export", binary.name, "-"]))

    with tempfile.TemporaryDirectory(dir=binary.parent) as home:
        env = dict(HOME=home, CFFIXED_USER_HOME=home, TMPDIR=str(run / "tmp"), PATH="/usr/bin:/bin",
                   TEST_DOMAIN=binary.name, RUN_ROOT=str(run), NSUnbufferedIO="YES")
        plist = Path.home() / "Library/Preferences" / (binary.name + ".plist")
        require(not os.path.lexists(plist) and not preferences(), "Fixture preferences already exist")
        try:
            subprocess.run([binary, "--load" if load else "--standard"], cwd=home, env=env,
                           timeout=180, check=True)
        finally:
            # Some SwiftUI settings are persisted outside CFFIXED_USER_HOME by cfprefsd.
            if preferences():
                subprocess.run(["/usr/bin/defaults", "delete", binary.name], check=True)
            require(not preferences(), "Failed to clear isolated preferences")
            if os.path.lexists(plist):
                require(not plist.is_symlink() and plist.is_file() and plist.stat().st_uid == os.getuid()
                        and plistlib.loads(plist.read_bytes()) == {}, f"Unexpected fixture preferences in {plist}")
                plist.unlink()
            require(not os.path.lexists(plist), "Fixture preferences were recreated")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    parser.add_argument("--baseline", action="store_true", help="Use the separate v0.47 debug products in build47")
    parser.add_argument("--compare", action="store_true", help="Alternate both builds, with and without the worker")
    parser.add_argument("--load", action="store_true", help="One additional read and hash worker")
    parser.add_argument("--repeat", type=int, default=1, choices=range(1, 11))
    args = parser.parse_args()
    if args.compare and (args.baseline or args.load):
        parser.error("--compare includes both builds and load conditions")
    for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, interrupted)
    preflight()
    with harness(args.run) as root, tempfile.TemporaryDirectory(dir=root) as directory:
        cases = [(True, False), (False, False), (False, True), (True, True)] if args.compare else [(args.baseline, args.load)]
        binaries = {}
        for baseline, _ in cases:
            if baseline not in binaries:
                preflight()
                binaries[baseline] = build(root, Path(directory), baseline)
        for attempt in range(1, args.repeat + 1):
            for baseline, load in cases:
                preflight()
                executable = binaries[baseline]
                print(f"build={'build47' if baseline else 'build'} sample={attempt} "
                      f"cpus={os.cpu_count()} load1m={os.getloadavg()[0]:.2f} worker={load} "
                      f"domain={executable.name}", flush=True)
                measure(root, executable, load)
            cases.reverse()
