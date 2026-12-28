"""From the repo root, run LC_ALL=C python3 -B script/test_handoff.py "$R" in a live release harness."""
import fcntl
import os
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

from release import harness, interrupted, preflight, require


def build(root):
    swift = ["swiftc", "-swift-version", "6", "-warnings-as-errors", "-parse-as-library",
             "-module-cache-path", root / "modules"]
    subprocess.run([*swift, "-module-name", "CoveCore", "-emit-module", "-emit-module-path", root / "CoveCore.swiftmodule",
                    "-emit-object", "Sources/CoveCore/InstanceLock.swift", "-o", root / "InstanceLock.o"], check=True)
    binary = root / "TidyBeacon"
    subprocess.run([*swift, "-I", root, root / "InstanceLock.o", "Sources/DiskCove/App/SingleInstance.swift",
                    "script/test_handoff.swift", "-o", binary], check=True)
    return binary


def bundle(home, identifier, binary, version, *, accessory=False):
    app = home / f"Fixture{version}.app"
    exe = app / "Contents/MacOS/TidyBeacon"
    exe.parent.mkdir(parents=True)
    shutil.copy(binary, exe)
    info = dict(CFBundleIdentifier=identifier, CFBundleExecutable=exe.name, CFBundlePackageType="APPL",
                CFBundleVersion=str(version), CFBundleShortVersionString=f"0.{version}.0",
                NSPrincipalClass="NSApplication", LSUIElement=accessory)
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
    subprocess.run(["codesign", "--sign", "-", "--timestamp=none", app], check=True)
    return exe


def until(condition, message):
    deadline = time.monotonic() + 85
    while not condition():
        require(time.monotonic() < deadline, message)
        time.sleep(0.1)


def preferences(identifier):
    return plistlib.loads(subprocess.check_output(["/usr/bin/defaults", "export", identifier, "-"]))


def exercise(home, binary, mode):
    identifier = "org.tidybeacon.fixture." + uuid.uuid4().hex
    # cfprefsd may persist the SwiftUI window frame independently of CFFIXED_USER_HOME.
    prefs = Path.home() / "Library/Preferences" / (identifier + ".plist")
    require(not os.path.lexists(prefs) and not preferences(identifier), "Fixture domain already exists")
    support = home / "Library/Application Support"
    support.mkdir(parents=True)
    env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=os.environ["TMPDIR"], PATH="/usr/bin:/bin")
    current = int(plistlib.loads(Path("Resources/Info.plist").read_bytes())["CFBundleVersion"])
    require(current > 1, "Expected an upgrade candidate")
    old = bundle(home, identifier, binary, current - 1, accessory=True)
    new = bundle(home, identifier, binary, current)
    print(f"Checking {mode} with fixture builds {current - 1} and {current}", flush=True)
    children = {}

    def launch(exe, role):
        log = home / role
        with log.open("xb") as stream:
            child = subprocess.Popen([exe], env=dict(env, FIXTURE_ID=identifier, PEER=role), cwd=home, stdout=stream)
        children[child] = log
        return child

    def events(child):
        return children[child].read_text().splitlines()

    def ready(child):
        require(child.poll() is None, f"{mode} exited before readiness")
        return "ready" in events(child)

    try:
        previous = None
        if mode != "duplicates":
            previous = launch(old, "slow" if mode == "contended" else mode)
            until(lambda: ready(previous), "Old peer did not start")
        start = time.monotonic()
        candidate = launch(new, "first")
        if mode == "busy":
            owner = previous
            require(candidate.wait(timeout=45) == 0 and "refused" in events(owner)
                    and "stage Previous session declined to quit" in events(candidate), "Refusal unverified")
        else:
            if mode in ("duplicates", "contended"):
                launch(new, "second")
            if previous:
                require(previous.wait(timeout=85) == 0 and events(previous).count("delayed") == 1
                        and time.monotonic() - start >= (33 if mode == "legacy" else 6),
                        "Missed delayed quit or requested twice")
            until(lambda: sum(p.poll() is None for p in children) == 1, "Duplicate did not yield")
            owner = next(p for p in children if p.poll() is None)
            until(lambda: ready(owner), "Launch did not complete")
            if mode == "legacy":
                require(any(e.startswith("stage Still waiting after") for e in events(owner)), "Missed timeout prompt")
        time.sleep(1)
        require(ready(owner) and all(p == owner or p.poll() == 0 for p in children)
                and sum(events(p).count("ready") for p in children) == len({previous, owner} - {None}),
                "Unexpected session owner or additional dashboard")
        with (support / (identifier + ".instance.lock")).open("rb") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                print(f"{mode}: one ready owner, PID {owner.pid}, {time.monotonic() - start:.2f}s")
            else:
                raise RuntimeError("Ready session lost its lock")
    finally:
        # Only our own unreaped child handles. Never target the installed app by name.
        for child in children:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
            print(mode, children[child].name, child.pid, events(child), flush=True)
        saved = preferences(identifier)
        if saved:
            require(set(saved) == {"NSWindow Frame main-AppWindow-1"} and not prefs.is_symlink()
                    and preferences(identifier) == saved, f"Unexpected fixture preferences in {identifier}")
            subprocess.run(["/usr/bin/defaults", "delete", identifier], check=True)
            require(not preferences(identifier), f"Fixture cleanup failed for {identifier}")


if __name__ == "__main__":
    require(len(sys.argv) == 2 and Path(sys.argv[1]).is_absolute(), __doc__)
    for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, interrupted)
    preflight()
    with harness(sys.argv[1]) as run:
        folder = run / "handoff"
        folder.mkdir(exist_ok=True)
        require(not folder.is_symlink(), "Invalid fixture directory")
        with tempfile.TemporaryDirectory(dir=folder) as work:
            binary = build(Path(work))
            for case in ("duplicates", "busy", "slow", "contended", "legacy"):
                exercise(Path(work) / case, binary, case)
