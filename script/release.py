"""Offline local candidate preparation. Run via prepare_release.sh on macOS."""
import datetime
import hashlib
import json
import os
import plistlib
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import zipfile
from contextlib import contextmanager
from pathlib import Path

ROOT = Path.cwd()
RUNS = Path.home() / ".codex/runs"
APP = "TidyBeacon.app"
ID = "org.diskcove.app"


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def output(*command):
    return subprocess.check_output(command).decode().strip()


def preflight():
    volumes = [Path.home() / ".colima", Path.home() / ".codex", "/private/tmp"]
    paths = [p if os.path.exists(p) else Path(p).parent for p in volumes]
    for row in output("df", "-k", *paths).splitlines()[1:]:
        free = int(row.split()[3]) / 1_048_576
        require(free >= 60, f"Only {free:.1f} GiB available. Need 60 GiB before release preparation.")


def mounts(run):
    images = plistlib.loads(subprocess.check_output(["hdiutil", "info", "-plist"]))["images"]
    prefix = str(run) + "/"
    found = []
    for entry in images:
        image = entry["image-path"]
        points = [e["mount-point"] for e in entry["system-entities"] if "mount-point" in e]
        if image.startswith(prefix) or any(p.startswith(prefix) for p in points):
            require(entry.get("owner-uid") == os.getuid() and entry.get("writeable") is False
                    and not entry.get("shadow-path") and points, f"Unexpected attachment under {run}. Inspect manually.")
            found.extend((image, point) for point in points)
    return found


def identity(run, pid):
    return dict(schema="harness-run-v1", kind="release-prep", owner="codex-harness",
                host=socket.gethostname(), repo=str(ROOT), runId=run.name, pid=pid,
                pidStart=output("ps", "-o", "lstart=", "-p", str(pid)))


@contextmanager
def harness(reuse):
    if reuse:
        run = Path(reuse)
        marker = run / ".harness-run.json"
        require(run.parent == RUNS and run.resolve() == run and run.stat().st_uid == os.getuid()
                and not run.stat().st_mode & 0o077 and not marker.is_symlink(), "Expected a private run directory")
        data = json.loads(marker.read_text())
        data["pidStart"] = data["pidStart"].strip()
        require(data.get("startedAt") and all(data.get(key) == value for key, value in identity(run, int(data["pid"])).items())
                and str(run / "images") in data["resources"]["images"]
                and str(run / "tmp") in data["resources"]["tmpDirs"], "Wrong or inactive harness owner")
        for name in ("images", "tmp", "dist"):
            directory = run / name
            require(directory.is_dir() and not directory.is_symlink(), f"Invalid {directory}")
        os.environ["TMPDIR"] = str(run / "tmp")
        yield run
        return

    RUNS.mkdir(parents=True, exist_ok=True)
    run = Path(tempfile.mkdtemp(dir=RUNS, prefix="tidybeacon-release-"))
    evidence = RUNS.parent / "evidence/tidybeacon" / run.name
    try:
        record = identity(run, os.getpid())
        record.update(startedAt=datetime.datetime.now(datetime.timezone.utc).isoformat(),
                      resources=dict(images=[str(run / "images")], tmpDirs=[str(run / "tmp")], worktrees=[]))
        (run / ".harness-run.json").write_text(json.dumps(record))
        evidence.mkdir(parents=True)
        print(f"Evidence {evidence}", flush=True)
        (evidence / "unmarked.txt").write_text("".join(p.name + "\n" for p in RUNS.iterdir()
                                                      if p.is_dir() and not (p / ".harness-run.json").exists()))
        for folder in ("tmp", "images", "fixtures", "cache", "config", "security"):
            (run / folder).mkdir()
        os.environ.update(TMPDIR=str(run / "tmp"), DISKCOVE_BUILD=str(run / "release"),
                          DISKCOVE_DIST=str(run / "dist"), DISKCOVE_TEST_DIR=str(run / "fixtures"),
                          TIDYBEACON_TEST_IMAGES=str(run / "images"),
                          CLANG_MODULE_CACHE_PATH=str(run / "cache/clang"),
                          SWIFTPM_MODULECACHE_OVERRIDE=str(run / "cache/modules"))
        yield run
    finally:
        try:
            for name in ("pkg.log", "frozen.log", "node.log", "pkg.sha", "frozen.sha", "upgrade.log"):
                path = run / name
                if path.is_file() and path.stat().st_size < 8_000_000:
                    shutil.copyfile(path, evidence / name)
        finally:
            require(not mounts(run), f"Inspect mounted resources before cleanup. Retained {run}")
            shutil.rmtree(run)
        with (evidence / "cleanup.log").open("w") as log:
            for command in ("colima list", "limactl disk ls", "hdiutil info", "git worktree list", "df -k ."):
                if shutil.which(command.split()[0]):
                    subprocess.run(command.split(), stdout=log, stderr=subprocess.STDOUT)
        free = shutil.disk_usage(ROOT).free / 2**30
        print(f"CLEANUP: vm=gone disk=gone images=0 worktree=gone tmp=gone rundir=gone free={free:.1f} GiB")


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def captured(run, name, *command):
    preflight()
    print(f"Running {command[0]} ({name}.log)", flush=True)
    with (run / (name + ".log")).open("x") as log:
        subprocess.run(command, check=True, stdout=log, stderr=subprocess.STDOUT)


def inputs(files, tests):
    roots = {"Sources", "Resources", "BrowserExtension"}
    if tests:
        roots.add("Tests")
    return sorted(f"{sha(p)}  {p}" for p in files if p.parts[0] in roots or
                  str(p) in {"Package.swift", "LICENSE", "script/build_and_run.sh"})


def build(run, files):
    (run / "frozen.sha").write_text("\n".join(inputs(files, True)) + "\n")
    captured(run, "frozen", "swift", "test", "--scratch-path", run / "build", "--cache-path", run / "cache",
             "--config-path", run / "config", "--security-path", run / "security", "-j", "6", "-Xswiftc", "-warnings-as-errors")
    captured(run, "node", "node", "--test", "--test-reporter=tap", *sorted(Path("BrowserExtension").glob("*.test.mjs")))
    (run / "pkg.sha").write_text("\n".join(inputs(files, False)) + "\n")
    captured(run, "pkg", "./script/build_and_run.sh", "--universal")


def verify_runs(run, files, archive):
    for path in [archive] + [run / name for name in ("pkg.log", "frozen.log", "node.log", "pkg.sha", "frozen.sha")]:
        require(path.is_file() and not path.is_symlink(), f"Missing or linked input: {path}")
    for stage in ("pkg", "frozen"):
        actual = sorted((run / (stage + ".sha")).read_text().splitlines())
        require(actual == inputs(files, stage == "frozen"), f"Changed or missing {stage} inputs. Rebuild.")
        print(f"Matched {len(actual)} {stage} inputs")
    require(sha(archive) + "  TidyBeacon.zip" in (run / "pkg.log").read_text().splitlines(),
            "App archive differs from universal build output")
    verify_suites((run / "frozen.log").read_text(), (run / "node.log").read_text())


def verify_suites(swift, node):
    tests = re.search(r"Test Suite 'All tests' passed[^\n]*\n\s*Executed (\d+) tests, with 0 failures", swift)
    passed = re.findall(r"^Test Case '.*\]' passed ", swift, re.M)
    require(tests and int(tests[1]) == len(passed) and " failed " not in swift and " skipped (" not in swift,
            "Full XCTest run with no failures or skips required")
    for test in ("testSignedArchiveBindsIdentitySizeDigestAndExpiry", "testRejectsUntrustedKeysModifiedPayloadAndOversizedEnvelopes",
                 "testApprovedLaunchConfirmsActualBuildAndExcludesSecondProcess", "testFailedStartupVerifiesAndLaunchesPreviousCopy",
                 "testInstallPersistsOneRollbackAndRejectsReplayAcrossRestart", "testRollbackCannotOverwriteAnotherCopyAtSamePath",
                 "testSignedDiskImageExchangeAndRecovery"):
        require(test + "]' passed" in swift, f"Required fixture test missing or failed: {test}")
    totals = dict(re.findall(r"^(?:ℹ|#) (tests|pass|fail|skipped|todo|cancelled) (\d+)$", node, re.M))
    require(int(totals.get("tests", 0)) > 0 and totals["tests"] == totals.get("pass")
            and all(totals.get(key) == "0" for key in ("fail", "skipped", "cancelled", "todo")), "Incomplete Node suite")
    print(f"Verified {tests[1]} XCTest cases including signed manifests, interrupted updates and rollback. "
          f"{totals['tests']} extension tests passed.")


def verify_bundle(app):
    contents = app / "Contents"
    resources = contents / "Resources"
    agent = "org.diskcove.app.protection.plist"
    for path, source in ((contents / "Info.plist", "Resources/Info.plist"),
                         (contents / "Library/LaunchAgents" / agent, "Resources/" + agent),
                         (resources / "TidyBeacon.icns", "Resources/TidyBeacon.icns"),
                         (resources / "LICENSE", "LICENSE")):
        require(path.read_bytes() == Path(source).read_bytes(), f"Resource mismatch: {path}")
    helper = contents / "Helpers/TidyBeaconHelper"
    for bundle, binary in ((app, contents / "MacOS/TidyBeacon"), (helper, helper)):
        subprocess.run(["codesign", "--verify", "--strict", "--all-architectures", bundle], check=True)
        require(os.access(binary, os.X_OK) and sorted(output("lipo", "-archs", binary).split()) == ["arm64", "x86_64"],
                f"Expected two executable slices in {binary}")
        for arch in ("arm64", "x86_64"):
            signature = subprocess.check_output(["codesign", "-dvvv", "--arch", arch, bundle], stderr=subprocess.STDOUT)
            require(b"Signature=adhoc" in signature and re.search(rb"flags=[^\n]*\bruntime\b", signature),
                    f"Expected local hardened signing on {bundle}")
            version = output("xcrun", "vtool", "-arch", arch, "-show-build", binary)
            require(re.findall(r"\bminos (\S+)", version) == ["14.0"], f"Unexpected deployment target on {binary}")
    print(f"Verified {app} and helper: arm64, x86_64, macOS 14, strict local signatures")


def release_archives(stage, name, files, commit, run):
    source = stage.parent / (name + "-source.zip")
    subprocess.run(["git", "archive", "--format=zip", "--prefix=" + name + "/", "-o", source, commit], check=True)
    with zipfile.ZipFile(source) as z:
        require(z.comment == commit.encode() and sorted(i.filename for i in z.infolist() if not i.is_dir()) ==
                sorted(f"{name}/{p}" for p in files), "Source archive differs from commit")
        for path in files:
            item = z.getinfo(f"{name}/{path}")
            require(not path.is_symlink() and z.read(item) == path.read_bytes()
                    and item.external_attr >> 16 & 0o111 == path.stat().st_mode & 0o111, f"Uncommitted input: {path}")
    print(f"Matched {len(files)} source files and executable bits at {commit}")

    app = run / "dist" / APP
    archive = stage / "TidyBeacon.zip"
    require(app.is_dir() and not app.is_symlink() and not any(p.is_symlink() for p in app.rglob("*")),
            "App bundle must not contain links")
    shutil.copyfile(run / "dist/TidyBeacon.zip", archive)
    # Check entry names and types before handing the ZIP to the native extractor.
    with zipfile.ZipFile(archive) as z:
        expected = {str(p.relative_to(app.parent)) for p in app.rglob("*") if p.is_file()}
        for item in z.infolist():
            path = Path(item.filename)
            require(path.parts and path.parts[0] == APP and ".." not in path.parts
                    and (item.external_attr >> 16 & 0o170000) in (0o100000, 0o040000),
                    f"Unexpected app ZIP entry: {item.filename}")
        require(sorted(i.filename for i in z.infolist() if not i.is_dir()) == sorted(expected), "ZIP payload mismatch")
    subprocess.run(["ditto", "-x", "-k", archive, stage], check=True)
    subprocess.run(["diff", "-qr", app, stage / APP], check=True)
    verify_bundle(stage / APP)

    extension = stage / APP / "Contents/Resources/BrowserExtension"
    names = "LICENSE README.md manifest.json popup.html popup.css popup.js tabs.mjs cleanup.mjs".split()
    require(sorted(p.name for p in extension.iterdir()) == sorted(names), "Unexpected extension files")
    with zipfile.ZipFile(stage / "BrowserExtension.zip", "x", zipfile.ZIP_DEFLATED) as z:
        for filename in names:
            original = Path("LICENSE") if filename == "LICENSE" else Path("BrowserExtension", filename)
            require((extension / filename).read_bytes() == original.read_bytes(), f"Extension mismatch: {filename}")
            z.write(original, filename)
    with zipfile.ZipFile(stage / "BrowserExtension.zip") as z:
        require(all(z.read(n) == (extension / n).read_bytes() for n in names), "Extension ZIP mismatch")
    print("App ZIP contents and browser extension verified")
    return source


def installer(run, stage, name):
    root = Path(tempfile.mkdtemp(prefix="installer-", dir=run / "images"))
    source, volume = root / "Install", root / "Mount"
    image = root / (name + ".dmg")
    expected = [(str(image), str(volume))]
    try:
        source.mkdir()
        volume.mkdir()
        subprocess.run(["ditto", stage / APP, source / APP], check=True)
        (source / "Applications").symlink_to("/Applications")
        shutil.copyfile("Resources/TidyBeacon.icns", source / ".VolumeIcon.icns")
        subprocess.run(["SetFile", "-a", "C", source], check=True)
        (source / "How to Install.rtf").write_text(r"""{\rtf1\ansi\deff0{\fonttbl{\f0 Helvetica Neue;}}
{\colortbl;\red12\green132\blue154;}\margl680\margr680\margt640
\f0\cf1\fs52\b TidyBeacon\par
\fs28 Free, open source Mac care\cf0\b0\par
\fs26\sb360\b 1    Copy the app\b0\par
\fs24\sb100 Drag TidyBeacon to Applications. If an older copy exists, stop and save a backup before replacing it.\par
\fs26\sb320\b 2    Eject this volume\b0\par
\fs24\sb100 Open TidyBeacon from Applications on macOS 14 or later.\par
\fs26\sb320\b 3    Start with Smart Care\b0\par
\fs24\sb100 Review your results before selecting files. Monitoring and cleanup are separate choices.\par
\fs22\sb400 Local build only. Apple has not notarized this copy. If macOS blocks it, build from the reviewed source.}
""")
        # makehybrid adds Finder metadata to the signed helper, invalidating its seal.
        subprocess.run(["hdiutil", "create", "-fs", "HFS+", "-volname", name,
                        "-srcfolder", source, "-format", "UDZO", image], check=True,
                       env={**os.environ, "TMPDIR": str(root)})
        subprocess.run(["hdiutil", "verify", image], check=True)
        subprocess.run(["hdiutil", "attach", "-readonly", "-noautoopen", "-nobrowse", "-noignorebadchecksums",
                        "-mountpoint", volume, image], check=True)
        require(mounts(root) == expected and os.statvfs(volume).f_flag & os.ST_RDONLY, "Expected one read-only image")
        require(os.readlink(volume / "Applications") == "/Applications", "Invalid installation shortcut")
        require(sorted(p.name for p in volume.iterdir() if not p.name.startswith(".")) ==
                ["Applications", "How to Install.rtf", APP], "Unexpected installer contents")
        for item in (".VolumeIcon.icns", "How to Install.rtf"):
            require(sha(volume / item) == sha(source / item), f"Damaged installer resource: {item}")
        subprocess.run(["diff", "-qr", stage / APP, volume / APP], check=True)
        verify_bundle(volume / APP)
        target = stage / (image.name + ".zip")
        with zipfile.ZipFile(target, "x", zipfile.ZIP_STORED) as z:
            z.write(image, image.name)
        with zipfile.ZipFile(target) as z:
            require(z.namelist() == [image.name] and z.read(image.name) == image.read_bytes(), "DMG ZIP mismatch")
        print(f"Verified compressed installer and Applications link. DMG SHA-256 {sha(image)}")
    finally:
        # Even a failed attach may leave a mount. Never recurse through an uncertain directory.
        if mounts(root) == expected:
            if subprocess.run(["hdiutil", "detach", volume]).returncode and mounts(root) == expected:
                subprocess.run(["hdiutil", "detach", volume, "-force"], check=True)
        require(not mounts(root) and not os.path.ismount(volume), f"Check image before manual cleanup: {root}")
        shutil.rmtree(root)


def prepare(run, reuse):
    require(not output("git", "status", "--porcelain", "--untracked-files=all"), "Commit the reviewed changes first")
    commit = output("git", "rev-parse", "HEAD")
    files = [Path(p) for p in output("git", "ls-files", "-z").split("\0") if p]
    info = plistlib.loads(Path("Resources/Info.plist").read_bytes())
    version, build_id = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    require(re.fullmatch(r"\d+\.\d+\.\d+", version) and re.fullmatch(r"[1-9]\d*", build_id)
            and info["CFBundleIdentifier"] == ID and info["CFBundleExecutable"] == "TidyBeacon"
            and info["LSMinimumSystemVersion"] == "14.0"
            and not any(key.startswith("TBUpdate") for key in info)
            and json.loads(Path("BrowserExtension/manifest.json").read_text())["version"] == version,
            "Expected matching local build and browser versions with no production channel")
    name = "TidyBeacon-" + version
    heading = f"## What’s new in {version}\n"
    highlights = Path("README.md").read_text().partition(heading)[2].split("\n## ", 1)[0].strip()
    require(highlights, f"Add a {heading.strip()} section to README.md before preparing the release")
    destination = run / "ready" if reuse else ROOT.parent
    targets = [destination] if reuse else [destination / name, destination / (name + "-source.zip")]
    require(not any(os.path.lexists(p) for p in targets), f"Refusing to overwrite an existing candidate in {destination}")
    if not reuse:
        build(run, files)
    preflight()
    subprocess.run([sys.executable, "-B", "script/test_release.py"], check=True)
    verify_runs(run, files, run / "dist/TidyBeacon.zip")
    # A handoff must succeed on the first attempt. A later open can hide a missed upgrade.
    with (run / "upgrade.log").open("a") as log:
        subprocess.run([sys.executable, "-B", "script/test_handoff.py", run], check=True,
                       stdout=log, stderr=subprocess.STDOUT)
    print("Disposable one-open upgrade, refusal and concurrent launch checks passed")
    # Repeat with the exact package. A missing test, empty filter or stale binary must fail.
    archive = run / "dist/TidyBeacon.zip"
    check = subprocess.run(["swift", "test", "--scratch-path", run / "build", "--cache-path", run / "cache",
                            "--config-path", run / "config", "--security-path", run / "security",
                            "--skip-build", "--filter", "BeaconReleaseTests.testCandidateManifestAgainstArchive"],
                           env={**os.environ, "TIDYBEACON_CANDIDATE_ZIP": str(archive)},
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    print(check.stdout)
    check.check_returncode()
    require(f"Verified offline candidate {version} build {build_id} SHA-256 {sha(archive)}" in check.stdout,
            "Missing verification of the packaged app ZIP")
    with tempfile.TemporaryDirectory(dir=run) as staging:
        stage = Path(staging) / name
        stage.mkdir()
        source = release_archives(stage, name, files, commit, run)
        installer(run, stage, name)
        sums = "".join(f"{sha(p)}  {os.path.relpath(p, stage)}\n" for p in [*sorted(stage.glob("*.zip")), source])
        (stage / "SHA256SUMS").write_text(sums)
        (stage / "GitHub-release.md").write_text(
            f"# TidyBeacon {version} · Local beta candidate\n\n"
            f"Build {build_id} from commit {commit}. Requires macOS 14 or later on Apple silicon or Intel.\n\n"
            f"{highlights}\n\n"
            "This local build uses ad hoc signatures and has no live update channel or Apple notarization. "
            "Use the reviewed source to build locally if macOS declines to open it.\n\n"
            f"Extract {name}.dmg.zip and open the disk image. Drag TidyBeacon into Applications, "
            "then eject the volume. The standalone app ZIP and optional Chrome extension are packaged separately.\n\n"
            "## SHA-256\n\n" + "".join(f"- {line[66:].split('/')[-1]}  `{line[:64]}`\n"
                                        for line in sums.splitlines()))
        require(output("git", "rev-parse", "HEAD") == commit and not output("git", "status", "--porcelain"),
                "Checkout changed while preparing release")
        if reuse:
            destination.mkdir()
        (destination / name).mkdir()
        with (destination / source.name).open("xb") as saved, source.open("rb") as src:
            shutil.copyfileobj(src, saved)
        subprocess.run(["ditto", stage, destination / name], check=True)
        verify_bundle(destination / name / APP)
        subprocess.run(["shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=destination / name, check=True)
        print(f"Local candidate {destination / name} and {destination / source.name}. No publication.")


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, interrupted)
    preflight()
    reuse = sys.argv[2] if len(sys.argv) == 3 and sys.argv[1] == "--reuse" else None
    require(len(sys.argv) == 1 or reuse, "Run script/prepare_release.sh [--reuse absolute-run-directory]")
    with harness(reuse) as scratch:
        prepare(scratch, reuse)
