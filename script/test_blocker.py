"""Run LC_ALL=C python3 -B script/test_blocker.py "$R" after the arm64 debug build."""
import os
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import threading
import uuid
from pathlib import Path

from release import harness, interrupted, preflight, require
from test_handoff import preferences


def exercise(run, home, uninstall=False):
    products = run / "build/out/Products/Debug"
    require(products.resolve() == products and (products / "CoveCore.o").is_file(), "Missing debug build")
    cache = run / "cache/blocker"
    require(cache.resolve() == cache, "Invalid module cache")
    probe = home / "BlockerProbe"
    subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", "-warnings-as-errors",
                    "-target", "arm64-apple-macos14.0", "-module-cache-path", cache,
                    "-I", products, "-F", products / "PackageFrameworks", "script/test_blocker.swift",
                    products / "CoveCore.o", "-o", probe], check=True)
    identifier = "org.tidybeacon.holder." + uuid.uuid4().hex
    bundle = home / "Applications/FixtureHolder.app"
    binary = bundle / "Contents/MacOS/FixtureHolder"
    binary.parent.mkdir(parents=True)
    shutil.copy(probe, binary)
    env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(run / "tmp"), PATH="/usr/bin:/bin")
    info = dict(CFBundleIdentifier=identifier, CFBundleExecutable=binary.name, CFBundleName=binary.name,
                CFBundlePackageType="APPL", NSPrincipalClass="NSApplication", CFBundleVersion="1", LSEnvironment=env)
    (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
    subprocess.run(["codesign", "--sign", "-", "--timestamp=none", bundle], check=True)
    (home / "identity").write_text(identifier)
    (home / "sample").write_text("keep")
    (home / "refuse").touch()
    require(not preferences(identifier), "Fixture domain already exists")
    child = subprocess.Popen([binary], env=env, cwd=home)
    # Reap the first app as soon as it quits, even while the probe checks its relaunch.
    reaper = threading.Thread(target=child.wait, daemon=True)
    reaper.start()
    try:
        deadline = time.monotonic() + 20
        while not (home / f"ready-{child.pid}").is_file():
            require(child.poll() is None and time.monotonic() < deadline, "Holder did not start")
            time.sleep(0.1)
        subprocess.run([probe, str(child.pid)], cwd=home, env=dict(env, HOLDER_ID=identifier, CHECK_UNINSTALL=str(int(uninstall))),
                       timeout=180, check=True)
        require((home / "sample").read_text() == "keep", "Fixture changed unexpectedly")
    finally:
        # Both the initial and the Launch Services instance exit on this marker.
        (home / "stop").touch()
        reaper.join(timeout=12)
        require(not reaper.is_alive(), "Initial fixture did not exit")
        deadline = time.monotonic() + 12
        while str(binary) in subprocess.check_output(["ps", "-axo", "comm="], text=True).splitlines():
            require(time.monotonic() < deadline, "Fixture did not exit")
            time.sleep(0.1)
        if preferences(identifier):
            subprocess.run(["/usr/bin/defaults", "delete", identifier], check=True)
        require(not preferences(identifier), "Fixture domain remained")


if __name__ == "__main__":
    require(len(sys.argv) == 2 and Path(sys.argv[1]).is_absolute(), __doc__)
    for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, interrupted)
    preflight()
    with harness(sys.argv[1]) as run:
        for uninstall in (False, True):
            preflight()
            with tempfile.TemporaryDirectory(dir=run / "tmp") as root:
                exercise(run, Path(root), uninstall)
