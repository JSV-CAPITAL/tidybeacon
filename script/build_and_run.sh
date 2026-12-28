#!/bin/bash
set -euo pipefail
mode="${1:-run}"
root="$(cd "$(dirname "$0")/.." && pwd)"
build="${DISKCOVE_BUILD:-$root/.build}"
dist="${DISKCOVE_DIST:-$root/dist}"
case "$mode" in
    run|--debug|--logs|--telemetry|--verify|--package|--universal) ;;
    *) echo "Usage: $0 [run|--debug|--logs|--telemetry|--verify|--package|--universal]" >&2; exit 2 ;;
esac

args=(--package-path "$root" --scratch-path "$build" -c release)
if [[ "$mode" == --universal ]]; then
    args+=(--arch arm64 --arch x86_64)
fi
swift build "${args[@]}" -Xswiftc -warnings-as-errors
bin="$(swift build "${args[@]}" --show-bin-path)"
mkdir -p "$dist"
app="$(cd "$dist" && pwd -P)/TidyBeacon.app"
running_build() {
    local pid
    for pid in $(pgrep -x TidyBeacon || true); do
        if [[ "$(ps -ww -p "$pid" -o comm=)" == "$app/Contents/MacOS/TidyBeacon" ]]; then
            echo "$pid"
        fi
    done
}
stage="$(mktemp -d "$dist/.staging.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
contents="$stage/TidyBeacon.app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
install -m 755 "$bin/TidyBeacon" "$contents/MacOS/TidyBeacon"
mkdir -p "$contents/Helpers" "$contents/Library/LaunchAgents"
install -m 755 "$bin/TidyBeaconHelper" "$contents/Helpers/TidyBeaconHelper"
agent=org.diskcove.app.protection.plist
cp "$root/Resources/$agent" "$contents/Library/LaunchAgents/"
plutil -lint "$contents/Library/LaunchAgents/$agent"
codesign --force --sign - --options runtime --timestamp=none "$contents/Helpers/TidyBeaconHelper"
codesign --verify --strict --all-architectures "$contents/Helpers/TidyBeaconHelper"
cp "$root/Resources/TidyBeacon.icns" "$contents/Resources/"
cp "$root/Resources/Info.plist" "$contents/"
cp "$root/LICENSE" "$contents/Resources/"
extension="$contents/Resources/BrowserExtension"
mkdir "$extension"
cp "$root/BrowserExtension/"{manifest.json,cleanup.mjs,tabs.mjs,popup.html,popup.css,popup.js,README.md} "$extension/"
cp "$root/LICENSE" "$extension/"
codesign --force --sign - --options runtime --timestamp=none "$stage/TidyBeacon.app"
codesign --verify --strict --all-architectures "$stage/TidyBeacon.app"
if [[ "$mode" == --universal ]]; then
    [[ ! -L "$dist/TidyBeacon.zip" && ! -d "$dist/TidyBeacon.zip" ]]
    /usr/bin/ditto -c -k --keepParent --norsrc "$stage/TidyBeacon.app" "$stage/TidyBeacon.zip"
    /usr/bin/ditto -x -k "$stage/TidyBeacon.zip" "$stage/check"
    codesign --verify --strict --all-architectures "$stage/check/TidyBeacon.app"
    codesign --verify --strict --all-architectures "$stage/check/TidyBeacon.app/Contents/Helpers/TidyBeaconHelper"
    for arch in arm64 x86_64; do
        /usr/bin/lipo "$stage/check/TidyBeacon.app/Contents/Helpers/TidyBeaconHelper" -verify_arch "$arch"
        /usr/bin/lipo "$stage/check/TidyBeacon.app/Contents/MacOS/TidyBeacon" -verify_arch "$arch"
    done
    /usr/bin/diff -qr "$stage/TidyBeacon.app" "$stage/check/TidyBeacon.app"
fi
if [[ -e "$app" ]]; then
    [[ ! -L "$app" && -f "$app/Contents/Info.plist" && "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" == org.diskcove.app ]]
    for pid in $(running_build); do
        if [[ "$mode" == --package || "$mode" == --universal ]]; then
            echo "Quit the running copy before replacing $app" >&2
            exit 1
        fi
        swift - "$pid" "$app" <<'SWIFT'
import AppKit
let path = CommandLine.arguments[2]
guard let pid = Int32(CommandLine.arguments[1]), let app = NSRunningApplication(processIdentifier: pid),
      app.bundleIdentifier == "org.diskcove.app", app.bundleURL?.path == path,
      app.executableURL?.path == path + "/Contents/MacOS/TidyBeacon", app.isFinishedLaunching,
      app.terminate() else { exit(1) }
let deadline = ContinuousClock.now + .seconds(4)
while !app.isTerminated && ContinuousClock.now < deadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
}
guard app.isTerminated else {
    print("TidyBeacon is still running. Wait for it to finish and try again.")
    exit(1)
}
SWIFT
    done
    [[ -z "$(running_build)" ]] || exit 1
    mv "$app" "$stage/previous.app"
fi
mv "$stage/TidyBeacon.app" "$app" || { mv "$stage/previous.app" "$app"; exit 1; }
echo "$app"
case "$mode" in
    --universal)
        mv -f "$stage/TidyBeacon.zip" "$dist/TidyBeacon.zip"
        (cd "$dist" && /usr/bin/shasum -a 256 TidyBeacon.zip)
        ;;
    --package) exit 0 ;;
    --debug) lldb -- "$app/Contents/MacOS/TidyBeacon" ;;
    --verify)
        open -n "$app"
        sleep 5
        pids="$(running_build)"
        [[ -n "$pids" ]] || { echo "TidyBeacon failed to stay open" >&2; exit 1; }
        echo "Running TidyBeacon, PID $pids" ;;
    --logs) open -n "$app"; /usr/bin/log stream --info --style compact --predicate 'process == "TidyBeacon"' ;;
    --telemetry) open -n "$app"; /usr/bin/log stream --info --style compact --predicate 'subsystem == "org.diskcove.app"' ;;
    run) open -n "$app" ;;
esac
