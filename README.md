# DiskCove

A free, MIT-licensed macOS utility for finding old files, understanding disk usage and monitoring your Mac. Written in Swift and SwiftUI. No account, subscriptions, analytics, privileged helpers or third-party packages.

![Illustration of a lighthouse overlooking the cove](Resources/Cove.png)

## Get started

Requires macOS 14 or later and a Swift 6 toolchain with the macOS SDK. Run these commands from the source directory.

```sh
swift test
./script/build_and_run.sh
```

The script builds a release app for the current Mac, bundles its resources, signs it ad hoc and opens `dist/DiskCove.app`. You can drag the app to Applications. Use `--package` to build without launching, or `--verify` to check that the new executable stays open. The Codex **Run** action uses the same script.

The bundle is for local use. Public distribution requires a separate signing and notarization process. You can build from source to inspect exactly what runs.

## What you can do

| Tool | How it works |
| --- | --- |
| Quick Cleanup · ⌘R | Review old app cache files, selected log types, and downloaded installers. Expand groups to see individual paths, sizes and dates. |
| Space Explorer · ⌘O | Pick a folder, drill into its largest subfolders or switch to **Largest files**. Use the magnifying glass to locate any item in Finder. This view is read-only. |
| Duplicates · ⇧⌘D | Compare local files in a folder by length, streaming SHA-256 and a final byte comparison. Choose individual copies. One must stay in each group. |
| System Monitor | See a rolling minute of processor and memory estimates, thermal state, time awake, and battery information when available. |
| Activity | See the outcome for every attempted move in the current session. The list clears when you quit. |

## Review before cleanup

1. Start a scan. macOS may ask for access to the folders being inspected. Denied or unreadable locations appear in scan details when detected. You can cancel scanning.
2. Inspect the results and quit affected apps. Eject mounted disk images. Old files can still be useful, and caches may need rebuilding. A scan selects nothing.
3. Check the files you want to move. **Review Selection** lists every selected path, including files hidden by filters, plus the retained path for duplicates.
4. Choose **Move to Trash**. DiskCove rechecks eligibility and file identity and compares each selected duplicate with the retained copy again. If a check fails, that file stays in place. Open **Activity** to see any errors.
5. Use **Open Trash** and Finder’s **Put Back** to restore files while they are still there. Keep a backup. DiskCove never empties Trash. Space is generally reclaimed only after Trash is emptied.

File checks and the macOS Trash call are separate operations. Avoid changing or syncing the files during a move. Duplicate matching compares the main data stream. Tags, extended attributes, resource forks and folder context can differ.

## Scan boundaries

- Quick Cleanup checks regular files in `~/Library/Caches` and log files under `~/Library/Logs` last modified at least 30 days ago. Log types are `.log`, `.log.gz`, `.ips` and `.crash`. It also looks for `.dmg` and `.pkg` files directly inside `~/Downloads` that are at least seven days old.
- Common database extensions and cache directories with recognized store markers are excluded from cache cleanup. These checks are conservative heuristics. Review the file paths before acting.
- Folder tools accept subfolders of your home directory. The scanner excludes hidden entries, symbolic links, hard-linked files, empty files, other owners’ files, immutable files, detected packages, dataless placeholders, nested volumes and directories with a Git marker. It skips directories named Library, Applications, node_modules, DerivedData and vendor. It never schedules directories for removal.
- Storage results use allocated blocks on eligible files. APFS sharing, compression, snapshots and allocation rounding mean totals can differ from Finder or actual recovered space. The overview reads available capacity from the home volume.
- CPU load is the busy share of processor ticks between samples. Memory estimates include resident anonymous pages minus purgeable pages, plus wired and compressed physical pages. They exclude file caches and swap. The monitor samples every two seconds.

## Contributing

File discovery, comparison and move validation live in [CoveCore](Sources/CoveCore). The [macOS app](Sources/DiskCove) owns the interface, permissions prompts and session state. Keep new cleanup rules narrow and add fixture-based tests for both inclusion and rejection. The [tests](Tests/CoveCoreTests) use temporary files and inject a mover. They do not use your Trash.

```sh
swift test -Xswiftc -warnings-as-errors
./script/build_and_run.sh --verify
```

See [artwork provenance](Resources/Artwork.md) and the [MIT license](LICENSE).
