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


def prepare_baselines(run):
    # Add the same debug-only clock hook as the current Workspace. Never edit a checkout.
    for version, commit in (("56", "474c924155bd8165f6cc642342b3754aa67c87b9"),
                            ("55", "0b66c0a885186ca03972344e5e9b8a9d229e7c8e")):
        preflight()
        destination = run / ("src" + version)
        destination.mkdir()
        archive = subprocess.check_output(["git", "archive", "--format=tar", commit])
        subprocess.run(["/usr/bin/tar", "-xf", "-", "-C", destination], input=archive, check=True)
        if version == "56":
            continue  # Native worker probe since 0.56.
        path = destination / "Sources/DiskCove/Stores/Workspace.swift"
        require(path.resolve() == path and path.stat().st_nlink == 1, "Invalid fixture source")
        code = path.read_text()
        prop = "    private var scanTask: Task<Void, Never>?"
        job = ("        let job = Task.detached(priority: deepControl == nil ? .userInitiated : .utility) "
               "{ [self, scanner, deepControl] in")
        require(code.count(prop) == code.count(job) == 1, "Unexpected scan implementation")
        code = code.replace(prop, "#if DEBUG\n    @ObservationIgnored var scanWorkerExited: (@Sendable () -> Void)?\n#endif\n" + prop)
        code = code.replace(job, "#if DEBUG\n        let observer = scanWorkerExited\n#endif\n" + job +
                            "\n#if DEBUG\n        defer { observer?() }\n#endif")
        path.write_text(code)
        print(f"Prepared {commit} with debug exit probe in {destination}", flush=True)


def build(run, work, product):
    debug = run / product / "out"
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
                    *(["-D", "PAGE_CONTROLS"] if product in ("build52", "build53", "build54", "build55", "build56", "build") else []),
                    *(["-D", "LIVE_REVIEW"] if product in ("build54", "build55", "build56", "build") else []),
                    *(["-D", "INCREMENTAL_REVIEW"] if product in ("build55", "build56", "build") else []),
                    *(["-D", "STOP_REVIEW"] if product in ("build56", "build") else []),
                    *(["-D", "DETACHED_REVIEW"] if product == "build" else []),
                    products / "CoveCore.o", *parts, "-o", binary], check=True)
    return binary


def measure(run, binary, load, large, trace=None, clicks=False, live=False, full=False):
    def preferences():
        return plistlib.loads(subprocess.check_output(["/usr/bin/defaults", "export", binary.name, "-"]))

    with tempfile.TemporaryDirectory(dir=binary.parent) as home:
        env = dict(HOME=home, CFFIXED_USER_HOME=home, TMPDIR=str(run / "tmp"), PATH="/usr/bin:/bin",
                   TEST_DOMAIN=binary.name, RUN_ROOT=str(run), NSUnbufferedIO="YES")
        plist = Path.home() / "Library/Preferences" / (binary.name + ".plist")
        require(not os.path.lexists(plist) and not preferences(), "Fixture preferences already exist")
        try:
            flags = ["--load" if load else "--standard"]
            if large:
                flags.append("--large")
            if clicks:
                flags.append("--clicks")
            if live:
                flags.append("--live")
            if full:
                flags.append("--full")
            if trace:
                require(not os.path.lexists(trace), "Use a fresh run for profiling")
                variables = [arg for key, value in env.items() for arg in ("--env", f"{key}={value}")]
                recording = subprocess.run(
                    ["xcrun", "xctrace", "record", "--no-prompt", "--template", "SwiftUI",
                     "--output", trace, "--time-limit", "150s", "--target-stdout", "-",
                     *variables, "--launch", "--", binary, *flags], cwd=home, timeout=540,
                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
                print(recording.stdout, flush=True)
                recording.check_returncode()
                require(trace.is_dir() and "Deep UI files=" in recording.stdout, "Profiling fixture did not finish")
            else:
                subprocess.run([binary, *flags], cwd=home, env=env, timeout=180, check=True)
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
    parser.add_argument("--prepare-baselines", action="store_true", help="Export v0.55 and v0.56 with a debug exit probe, then stop")
    parser.add_argument("--baseline", action="store_true", help="Use the separate v0.55 debug products in build55")
    parser.add_argument("--clicks", action="store_true", help="Exercise the page and scan controls in v0.52 or newer")
    parser.add_argument("--compare", action="store_true", help="Alternate the builds, with and without the worker")
    parser.add_argument("--include-49", action="store_true", help="Also include build49 through build54 in comparisons")
    parser.add_argument("--full", action="store_true", help="Type, page, scroll and cancel in the full live sheet since v0.54")
    parser.add_argument("--live", action="store_true", help="Exercise live search, sort and revalidation in the current build")
    parser.add_argument("--profile", action="store_true", help="Record one isolated SwiftUI trace inside the run")
    parser.add_argument("--large", action="store_true", help="20,000 files, 4096 logs, 96 marks and 16 redraws")
    parser.add_argument("--load", action="store_true", help="One additional read and hash worker")
    parser.add_argument("--repeat", type=int, default=1, choices=range(1, 11))
    args = parser.parse_args()
    if args.full and (args.live or args.clicks or args.include_49 or args.profile):
        parser.error("--full exercises the v0.54 and newer live review sheet separately")
    if args.live and (args.compare or args.baseline or args.profile or args.clicks):
        parser.error("--live is a separate current-build check")
    if args.clicks and args.include_49:
        parser.error("--clicks requires the page controls introduced in v0.52")
    if args.include_49 and not args.compare:
        parser.error("--include-49 needs --compare")
    if args.profile and (args.compare or args.repeat != 1):
        parser.error("Record one profile separately from timing comparisons")
    if args.compare and (args.baseline or args.load):
        parser.error("--compare includes the builds and load conditions")
    for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, interrupted)
    preflight()
    with harness(args.run) as root, tempfile.TemporaryDirectory(dir=root) as directory:
        if args.prepare_baselines:
            prepare_baselines(root)
            raise SystemExit(0)
        products = ["build55" if args.baseline else "build"]
        if args.compare:
            products = ["build55", "build56", "build"]
            if args.include_49:
                products = ["build49", "build50", "build51", "build52", "build53", "build54"] + products
        binaries = {}
        for product in products:
            preflight()
            binaries[product] = build(root, Path(directory), product)
        for attempt in range(1, args.repeat + 1):
            # Rotate the first build and reverse the loaded order to distribute drift.
            cases = [(product, args.load) for product in products]
            if args.compare:
                cases += [(product, True) for product in reversed(products)]
            for product, load in cases:
                preflight()
                executable = binaries[product]
                print(f"build={product} sample={attempt} "
                      f"cpus={os.cpu_count()} load1m={os.getloadavg()[0]:.2f} worker={load} "
                      f"large={args.large} clicks={args.clicks} domain={executable.name}", flush=True)
                trace = root / ("baseline.trace" if args.baseline else "current.trace") if args.profile else None
                measure(root, executable, load, args.large, trace, args.clicks, args.live, args.full)
            products.append(products.pop(0))
