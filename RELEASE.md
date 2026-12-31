# Preparing a local beta candidate

For installation instructions, see [Install TidyBeacon](INSTALL.md). This guide is for maintainers.

## Build and verify

Use a clean, trusted Git checkout on macOS 14 or later. Select Xcode with Swift 6 and both macOS targets. Install Python 3.9 or later and Node 20 or later. The release script needs at least 60 GiB free on the relevant volumes and uses no external packages.

Use a logged-in graphical session. Both fresh and reused runs open disposable AppKit and SwiftUI fixtures with isolated bundle IDs. Leave the wait prompt alone during the delayed handoff. The check requires dashboard startup on the first open, checks contention and a busy owner, and fails if a fixture is left running.

Update the app version and build number in `Resources/Info.plist` and the matching extension version in `BrowserExtension/manifest.json`. Refresh the `## What’s new in 0.67.0` heading and bullets in the README for the new version. They supply the highlights for the GitHub draft. Commit the reviewed changes. From the project root run

```sh
./script/prepare_release.sh
```

The command creates a private, marked run under `~/.codex/runs`, tests disposable fixtures and builds a universal release. It stops on test failures, skipped tests, changed inputs, an existing output path or an invalid package. It never installs the app, registers services, creates Git tags, uploads assets or publishes anything.

The candidate folder and its matching source archive sit next to the checkout. For version 0.67.0, check all archive hashes together with

```sh
cd ../TidyBeacon-0.67.0
shasum -a 256 -c SHA256SUMS
```

Keep `../TidyBeacon-0.67.0-source.zip` in place for this check. Hashes detect changed files. The hashes and ad hoc signatures alone cannot establish publisher identity.

| Output | Checks performed |
| --- | --- |
| `TidyBeacon.app`, `TidyBeacon.zip` | Compare the extracted bundle to the build, inspect app metadata and resources, verify the app and helper signatures, hardened runtime, arm64 and x86_64 slices and macOS 14 minimum. |
| `TidyBeacon-0.67.0.dmg.zip` | Compress the installation image, verify its checksum, mount it privately read-only, verify the app, Applications link, icon and guide, and compare the wrapped image byte for byte. Finder controls icon placement. |
| `BrowserExtension.zip` | Compare the eight files to both the source and bundled extension. |
| `../TidyBeacon-0.67.0-source.zip` | Compare the Git commit, tracked paths, file contents and executable bits. |
| `SHA256SUMS`, `GitHub-release.md` | Provide local checksums and a draft with commit, version, requirements and installation notes for review. |

The run keeps small test and build logs in `~/.codex/evidence/tidybeacon/<run-id>`. The generated DMG stays inside its ZIP for transport. The cleanup handler ejects only the matching test mount, then removes temporary images and the run directory. If mount ownership is unclear, inspect the reported directory before cleanup. Keep existing candidates and unrelated run directories intact.

## Reuse one active local run

A maintainer already running both full suites and the universal build can avoid rebuilding from the same inputs. Use this only with your own live, private `release-prep` run. The logs are trusted local evidence. Never supply artifacts from another party. Store all inputs inside that run.

| Input | Required contents |
| --- | --- |
| `frozen.sha` and `frozen.log` | The pre-test SHA-256 inventory and complete unfiltered XCTest output with warnings as errors and signed image fixtures enabled via `TIDYBEACON_TEST_IMAGES="$R/images"`. |
| `node.log` | Full Node test output in TAP or default spec format. |
| `pkg.sha` and `pkg.log` | The pre-build SHA-256 inventory and complete output of `./script/build_and_run.sh --universal`, including the app ZIP digest. |
| `build/` | The corresponding debug Swift test products. The script reuses the manifest test with a disposable signing key against the exact packaged ZIP and rejects a one-byte modification. Nothing is sent to a server. |
| `dist/` | Matching universal `TidyBeacon.app` and `TidyBeacon.zip`. |

Set `R` to the absolute path of the marked run. The inventory format is `shasum -a 256` with repository-relative paths for all tracked files under Sources, Resources and BrowserExtension, plus Package.swift, LICENSE and script/build_and_run.sh. Include Tests for `frozen.sha`. Capture each inventory **before** starting its respective command. If the inputs change, repeat the affected checks. Do not regenerate snapshots to match stale binaries.

After successful checks and a clean commit, run

```sh
./script/prepare_release.sh --reuse "$R"
```

Copy verified outputs from `$R/ready/` to fresh destinations before ending the owning run. Its caller owns log retention and final cleanup.

## Measure Smart Care responsiveness

Use an active private release run with the current arm64 debug test products in `$R/build` and a writable `$R/dist`. Use the commands below to prepare v0.65 and v0.66 from their local commits. Both include the debug-only worker exit probe. For a longer comparison, prepare v0.49.0 through v0.57.0 in the corresponding build49 through build57 folders and add `--include-49`. The benchmark rotates the starting build each round and reverses the order with the worker active. Omit `--compare` to measure only the current build. Run the disposable blocker check separately.

```sh
LC_ALL=C python3 -B script/test_care_ui.py "$R" --prepare-baselines
for v in 65 66; do
    df -k ~/.colima ~/.codex /private/tmp | awk 'NR>1 && $4<62914560 { exit 1 }' || exit 1
    swift build --package-path "$R/src$v" --scratch-path "$R/build$v" --cache-path "$R/cache" --config-path "$R/config" --security-path "$R/security" --build-tests -j 6 -Xswiftc -warnings-as-errors || exit 1
done
LC_ALL=C python3 -B script/test_blocker.py "$R"
LC_ALL=C python3 -B script/test_care_ui.py "$R" --compare --repeat 3
LC_ALL=C python3 -B script/test_care_ui.py "$R" --compare --repeat 3 --large
LC_ALL=C python3 -B script/test_care_ui.py "$R" --compare --clicks --repeat 3
LC_ALL=C python3 -B script/test_care_ui.py "$R" --compare --clicks --repeat 3 --large
```

Use `--full --large --compare --repeat 3` for the v0.65 through v0.67 live sheets over the dashboard. The fixture sends five keystrokes, marks a page, advances four pages, scrolls and clicks Stop Scan (Cancel Scan in earlier versions). It holds the final scan step until visible cancellation feedback, then records the detached worker’s exit, the time to clear the busy state after joins, the main thread’s observation delay and sheet dismissal separately. Report median and worst observed timings separately. Compare releaseToExit only after the gate opens. The exitToClear interval includes coordination and main-thread scheduling. Check each sample for the expected four page changes and a completed worker count. Use the ungated click comparisons for ordinary cancellation times.

Run the standalone `--gated`, `--relaunch` and `--queue` fixtures with the current debug build. Check the action timestamp, settled pause and ten repeated interruptions during resume per gated run. Record inventory, filtering and duplicate scan times separately in the completed scan trials. Record the page action and subsequent render separately, including the slowest sample. Capture full output for two independent runs and pass both logs to `python3 -B script/care_timings.py`. It checks paired trials and reports separate action and render medians and maxima for builds 65, 66 and 67. For build 67 record click dispatch, state change and observed paint separately. Build 67 rejects a page action over 250 ms or subsequent render over 500 ms. Inspect any missed action, randomized delay, mark count and stop acknowledgement before rerunning. Keep all failed attempts and compare host load before drawing conclusions. The gated fixture holds the worker during target acquisition. Report those runs separately from the ungated comparisons. Relaunch requires the disposable process to exit with code 73 and a second process to recheck the on-disk draft. Queue review stops before confirmation. Run --panels --repeat 3 with and without --load to check cross-page marks, synthetic image keeper validation, synchronized zoom and pan, navigation, checkbox persistence across a second signed app’s rescan and synthetic cloud review without approving any changes. Check Close during pending autosaves and record dispatch, worker and draft completion separately.

Use `--live --large --repeat 3` for the current build, then repeat with `--load`. Check search, sorting, page controls, scrolling, Close Review, Stop Scan, resumption and fresh file and keeper validation. This fixture deliberately holds the final scan step open. Keep its timings separate from the comparisons.

The blocker fixture runs a locally signed app under the private test home and checks refusal, approved quit, cancellation, reopening and stale identity. No installed app should participate. The cross-version benchmark sets marks and cancels through the model. It times cancellation acknowledgement separately from safe unlock. The current build also checks cancellation during selection revalidation after the timed sequence. It checks active and paused cancellation and preservation of the prior result and selection. Record host load separately for each run with and without the read and hash worker.

Use `--clicks --compare` for v0.65, v0.66 and the current build. It sends mouse events to the fixture’s own window. Each of the first two pages is marked, unmarked and marked again. Each press requires a changed counter image, the expected file identities and the correct count and bytes. All 128 marks must survive the final checks. It exercises Show More, pause and cancellation in both active and paused scans. Report click-to-render feedback separately from the time to safe unlock. A terminal reading means cancellation finished before a Stopping frame was observed. Timings include the local render probe. Keep these results separate from the individual-selection data because the interaction sequences differ.

This native fixture creates 10,000 synthetic Downloads files and 1,024 old logs. It expands the native review and verifies eight viewport changes by displacement and rendered pixels. It checks for 100 duplicate pairs, zero skips, a second page that opens without jumping back to the top, 32 retained choices and rendered changes after selection. It measures time to a stable early review, expansion, selection redraw, scrolling and the whole scan. Use the same fixture for all versions. The test uses local Vision text recognition on its own synthetic footer to locate the Show More button before clicking once. The second-page timer starts at the click. Total scan time includes locating the control. No screen recording or system accessibility permission is needed. Earlier single-log measurements are not comparable. Main event loop gaps include a requested 10 ms polling interval and rendering overhead. Compare the Review window through the first multi-selection redraw as well as the entire scan. Shorter scans can have fewer idle samples after interaction. Keep these results separate from physical pointer latency and scanner-only timings. Run the benchmark without other builds when possible.

The larger case doubles Downloads to 20,000 files with 200 pairs, creates 4,096 old logs and checks 96 retained choices plus 16 successive single-item redraws. Measure the interval to a confirmed pause separately from cancellation. For a separate SwiftUI Instruments recording, use `--profile --large --load` with or without `--baseline` for one fixture at a time. This requires local profiling permissions. Keep traces inside the marked run, retain only small summary evidence, and keep instrumented samples out of the comparisons.

## Before a public beta

- The helper lives at `Contents/MacOS/TidyBeaconHelper` so it can identify its enclosing app. Local checks simulate registration and notification delivery. On an approved installation, verify existing and first-time registration, notification identity and permission revocation, opening the inbox from a notification and disabling delivery. Never register the helper as part of local release preparation.

- Review the release notes, assets and checksums against the exact source commit. Record any remaining limitations. Get approval for publication separately.
- Confirm launch, an upgrade from the previous build and a second launch with only the expected app path, bundle ID, version and PID left running. Keep Intel hardware and older macOS testing distinct from binary inspection.
- The suite covers signed manifests, modified payloads, failed startup, rollback, replay and single-instance safety with disposable keys and fixtures. This local workflow intentionally rejects a live update configuration. A distribution build needs its own approved HTTPS feed, public key and team ID as described in [Updating TidyBeacon](README.md#updating-tidybeacon).
- Production signing, notarization and independent distribution checks are separate. Regenerate checksums for the exact final assets. Verify real protection with a supported engine and explicitly authorized registration on a suitable test Mac.
