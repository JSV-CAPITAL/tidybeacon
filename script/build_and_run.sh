#!/bin/bash
set -euo pipefail
mode="${1:-run}"
root="$(cd "$(dirname "$0")/.." && pwd)"
build="${DISKCOVE_BUILD:-$root/.build}"
dist="${DISKCOVE_DIST:-$root/dist}"
case "$mode" in
    run|--debug|--logs|--telemetry|--verify|--package) ;;
    *) echo "Usage: $0 [run|--debug|--logs|--telemetry|--verify|--package]" >&2; exit 2 ;;
esac

args=(--package-path "$root" --scratch-path "$build" -c release)
swift build "${args[@]}" --product DiskCove
bin="$(swift build "${args[@]}" --show-bin-path)/DiskCove"
mkdir -p "$dist"
app="$(cd "$dist" && pwd -P)/DiskCove.app"
running_build() {
    local pid
    for pid in $(pgrep -x DiskCove || true); do
        if [[ "$(ps -ww -p "$pid" -o comm=)" == "$app/Contents/MacOS/DiskCove" ]]; then
            echo "$pid"
        fi
    done
}
stage="$(mktemp -d "$dist/.staging.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
contents="$stage/DiskCove.app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
install -m 755 "$bin" "$contents/MacOS/DiskCove"
cp "$root"/Resources/{Cove.png,DiskCove.icns} "$contents/Resources/"
cp "$root/Resources/Info.plist" "$contents/"
cp "$root/LICENSE" "$contents/Resources/"
codesign --force --sign - --timestamp=none "$stage/DiskCove.app"
codesign --verify --strict "$stage/DiskCove.app"
if [[ -e "$app" ]]; then
    [[ ! -L "$app" && -f "$app/Contents/Info.plist" && "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" == org.diskcove.app ]]
    for pid in $(running_build); do
        if [[ "$mode" == --package ]]; then
            echo "Quit the running copy before replacing $app" >&2
            exit 1
        fi
        swift - "$pid" "$app" <<'SWIFT'
import AppKit
let path = CommandLine.arguments[2]
guard let pid = Int32(CommandLine.arguments[1]), let app = NSRunningApplication(processIdentifier: pid),
      app.bundleIdentifier == "org.diskcove.app", app.bundleURL?.path == path,
      app.executableURL?.path == path + "/Contents/MacOS/DiskCove", app.isFinishedLaunching,
      app.terminate() else { exit(1) }
let deadline = ContinuousClock.now + .seconds(4)
while !app.isTerminated && ContinuousClock.now < deadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
}
guard app.isTerminated else {
    print("DiskCove is still running. Wait for it to finish and try again.")
    exit(1)
}
SWIFT
    done
    [[ -z "$(running_build)" ]] || exit 1
    mv "$app" "$stage/previous.app"
fi
mv "$stage/DiskCove.app" "$app" || { mv "$stage/previous.app" "$app"; exit 1; }
echo "$app"
case "$mode" in
    --package) exit 0 ;;
    --debug) lldb -- "$app/Contents/MacOS/DiskCove" ;;
    --verify)
        open -n "$app"
        sleep 5
        pids="$(running_build)"
        [[ -n "$pids" ]] || { echo "DiskCove failed to stay open" >&2; exit 1; }
        echo "Running DiskCove, PID $pids" ;;
    --logs) open -n "$app"; /usr/bin/log stream --info --style compact --predicate 'process == "DiskCove"' ;;
    --telemetry) open -n "$app"; /usr/bin/log stream --info --style compact --predicate 'subsystem == "org.diskcove.app"' ;;
    run) open -n "$app" ;;
esac
