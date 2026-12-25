#!/bin/bash
set -euo pipefail
mode="${1:-run}"
root="$(cd "$(dirname "$0")/.." && pwd)"
build="${DISKCOVE_BUILD:-$root/.build}"
dist="${DISKCOVE_DIST:-$root/dist}"
app="$dist/DiskCove.app"
case "$mode" in
    run|--debug|--logs|--telemetry|--verify|--package) ;;
    *) echo "Usage: $0 [run|--debug|--logs|--telemetry|--verify|--package]" >&2; exit 2 ;;
esac

running_build() {
    local pid
    for pid in $(pgrep -x DiskCove || true); do
        if [[ "$(ps -ww -p "$pid" -o command=)" == "$app/Contents/MacOS/DiskCove" ]]; then
            echo "$pid"
        fi
    done
}
if [[ "$mode" != --package ]]; then
    for pid in $(running_build); do kill "$pid"; done
fi
args=(--package-path "$root" --scratch-path "$build" -c release)
swift build "${args[@]}" --product DiskCove
bin="$(swift build "${args[@]}" --show-bin-path)/DiskCove"
mkdir -p "$dist"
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
    mv "$app" "$stage/previous.app"
fi
mv "$stage/DiskCove.app" "$app" || { mv "$stage/previous.app" "$app"; exit 1; }
echo "$app"
case "$mode" in
    --package) exit 0 ;;
    --debug) lldb -- "$app/Contents/MacOS/DiskCove" ;;
    --verify)
        open -n "$app"
        sleep 2
        pids="$(running_build)"
        [[ -n "$pids" ]] || { echo "DiskCove failed to stay open" >&2; exit 1; }
        echo "Running DiskCove, PID $pids" ;;
    --logs) open -n "$app"; /usr/bin/log stream --info --style compact --predicate 'process == "DiskCove"' ;;
    --telemetry) open -n "$app"; /usr/bin/log stream --info --style compact --predicate 'subsystem == "org.diskcove.app"' ;;
    run) open -n "$app" ;;
esac
