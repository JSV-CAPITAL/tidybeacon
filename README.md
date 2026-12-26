# DiskCove

A free, MIT-licensed macOS utility for finding old files, managing apps, cleaning developer storage and monitoring your Mac. Written in Swift and SwiftUI. No account, subscriptions, analytics, privileged helpers or bundled dependencies.

![Illustration of a lighthouse overlooking the cove](Resources/Cove.png)

## Get started

Requires macOS 14 or later and a Swift 6 toolchain with the macOS SDK. Run these commands from the source directory.

```sh
swift test
./script/build_and_run.sh
```

The script builds a release app for the current Mac, bundles its resources, signs it ad hoc and opens `dist/DiskCove.app`. You can drag the app to Applications. Use `--package` to build without launching, or `--verify` to check that the new executable stays open. The Codex **Run** action uses the same script.

The bundle is for local use. Public distribution requires a separate signing and notarization process. You can build from source to inspect exactly what runs.

DiskCove 0.11.0 and later allow one active session per macOS user. A second launch brings the running copy forward, including when its window is closed. A higher build number requests a normal quit from older copies. If the running copy is moving files or saving results, wait for it to finish and launch the newer build again. The small lock file in Application Support is reusable. macOS releases its lock when the app exits.

## Getting around in 0.13.0

The first time DiskCove shows the guide, choose **Next** for a short tour or **Skip Guide** to go straight to work. Reopen it from **Help → DiskCove Guide**. The guide never starts a scan or requests folder access.

Press **⌘1** for Overview. **Recommended next** prioritizes active health alerts, unfinished selections and findings from your latest scans. Each row opens a review. Storage amounts describe files on disk, and different reviews can include the same file.

Expand a group in the sidebar or press **⌘F** and search for a tool. Try “Docker” or “Network” to go directly to those tabs. Return opens the first match and Escape clears the search. Use **View active scan** to return to a scan running in another view. A completion message links to the results.

**Smart Scan** shows the current stage and elapsed time. A partial result identifies checks that were skipped. Scanning never moves files. DiskCove respects Reduce Motion for its scan animation and transitions.

Check the action and selected size before confirming. **Activity** separates completed items from failures. Moving files to Trash does not immediately free disk space. Removing local iCloud downloads keeps the originals in iCloud. Docker reports its own reclaimed space, which can differ from the change in Mac free space.

## What you can do

| Tool | How it works |
| --- | --- |
| Smart Scan · ⇧⌘R | Review 13 checks across Cleanup, Protection, Performance, Applications and Storage. Adjust Scan Options before starting. |
| Assistant | Review recommendations and schedule local checks and maintenance reminders. |
| Advanced Cleanup | Inspect package caches and incomplete installers. Review protected device backups, shared package stores, simulators and Xcode data separately. |
| Downloads · ⌘J | Browse local downloads by type and space used. Filter by size, age or name. Preview files with Quick Look before deciding which to keep. |
| Ignore List | Exclude files and folders from cleanup across launches. Use the crossed-out eye beside a result to protect it or its parent folder. |
| Quick Cleanup · ⌘R | Review old app cache files, selected log types, and downloaded installers. Expand groups to see individual paths, sizes and dates. |
| Space Explorer · ⌘O | Explore a proportional storage map, reveal files in Finder or use **What Grew?** to compare scans. |
| Duplicates · ⇧⌘D | Find exact copies by length, streaming SHA-256 and byte comparison. Preview a file or choose which copies to keep by modification date. |
| Large & Old | Scan Downloads or a folder in your home directory. Combine size, age, file type and path filters. Choose modification or recorded last-use dates. |
| Similar Images | Compare two images side by side. Check resolution, size, date and path, then choose which versions to keep. |
| iCloud Drive | Review sync status and sizes in iCloud Drive. Remove selected local downloads while keeping the originals in iCloud. |
| Browser Cleanup | Inspect web and code caches by browser and profile. Move selected cache folders to Trash after quitting the browser. |
| Mail Downloads | Review old local attachment copies after quitting Apple Mail. Only selected files move to Trash. |
| AI Storage | Review local Hugging Face and LM Studio models by size. See how much space Ollama uses. |
| Trash Review | Measure your Trash by volume, search names and reveal individual items in Finder. |
| App Integrity | Check installed apps for broken signatures or changed files. Expand an app to see signing details and review its privacy declarations. |
| App Privacy | Search by app or permission, open Privacy & Security or reset one eligible permission for one app. |
| Startup Items | Review launch agents and daemons. Change eligible helpers for your account or open Login Items in System Settings. |
| App Updates | Compare versions with a public catalog, visit publishers, open App Store updates or review eligible Homebrew upgrades. |
| Uninstaller | Sort apps by size or last use, filter by age, and inspect matching caches, logs and preferences before removal. |
| Leftovers | Find old caches, logs and preferences possibly left behind by apps removed elsewhere. Review paths individually. |
| Developer → Xcode | Choose old build outputs, logs, indexes and module caches to move to Trash. |
| Developer → Docker | Inspect the local Docker Desktop build cache. Review the estimate before confirming a permanent prune. |
| System Monitor | See a rolling minute of processor and memory estimates, thermal state, time awake, and battery information when available. |
| System Monitor → Running Apps | Sort visible apps by CPU or resident memory. Switch to an app, request a normal quit, or open Login Items and Activity Monitor. |
| System Monitor → Network | See current upload and download rates, recent peaks, a one-minute graph and session totals. Click the transfer rates in the menu bar popover to open this view. |
| System Monitor → Health | Check alerts, battery condition, cycle count and maximum capacity when available. Choose a free-space threshold and optionally enable or snooze macOS notifications. |
| System Monitor → Storage | Chart available space and opt into measuring selected folders. Click the menu bar storage meter to open this view. |
| Menu bar | Click the CPU percentage for the top apps by memory or CPU, free space, network activity, thermal state and battery level. **Open Monitor** brings back the dashboard. |
| Activity | Search recent results across launches, filter failed actions or moves to Trash, and restore eligible files with **Put Back**. |

Closing the window leaves DiskCove running. Toggle **Show CPU load in the menu bar** in System Monitor to hide or restore the item. Use **Quit** to stop monitoring. If a cleanup or update is in progress, wait for Activity and quit again.

## Downloads

Choose **Scan Downloads** to check `~/Downloads` and eligible subfolders. The category buttons show count and allocated space by filename extension. Search and size or age filters update those totals. Click the eye beside a file for Quick Look, or the magnifying glass to reveal it in Finder. Large & Old also supports previews.

Nothing is selected automatically. The review sheet lists every selection, including files hidden by another category or search. Finish active downloads, eject mounted installers and keep any unique originals you need. DiskCove skips recognizable partial downloads, including common browser suffixes and aria2 markers, and checks again before moving a file. Some downloaders write directly to the final name.

## Space Explorer

In **Map**, each tile’s area represents its share of the scanned folder’s allocated space. Hover for the name, size and percentage. Open a folder to drill down, click a file to reveal it in Finder or use the path controls to jump back. In folders with more than 12 entries the last tile groups the smaller items. Click that tile or **List all** to reach every entry, including items too small to draw. The map only counts eligible scanned files and stays read-only.

### What Grew?

In **Space Explorer**, scan a folder, choose **What Grew?** and click **Save Baseline**. After downloading or moving files, rescan the same folder. DiskCove ranks the biggest increases and decreases by allocated space. Click a growing folder to explore its current contents. An item can disappear from the results if it moved, was renamed or no longer qualifies for the scan.

DiskCove saves one baseline on request in `~/Library/Application Support/DiskCove/SpaceBaseline.json`. It includes the folder name, scan time, names and sizes of immediate children, and fingerprints of the folder and Ignore List. Nested files contribute to their parent’s total. File contents stay out of the baseline. Incomplete scans and changes to the folder identity or Ignore List prevent comparisons. **Replace Baseline** and **Forget** both require confirmation and leave the scanned files alone.

## Mail Downloads

Quit Apple Mail and choose **Scan Mail Downloads**. macOS may ask for access. DiskCove checks only `~/Library/Containers/com.apple.mail/Data/Library/Mail Downloads`. It looks for one recognized regular file in an individual UUID folder. Both must be unchanged for at least 30 days. Mixed folders, links and unrecognized file types are skipped. The scan uses file metadata and leaves messages and mailbox attachments alone.

Open files in Finder to check for edits you may need. A downloaded copy can contain your only edits. Back up anything important, close editors, select the copies to remove and choose **Review Selection**. DiskCove rechecks the file and looks for open handles before moving it to Trash. Avoid opening Mail or editing files during cleanup.

## Trash Review and recovery

**Scan Trash** measures eligible items in your home Trash and your account’s Trash on supported local, writable external volumes. Search filters the visible names. Volume totals still include all measured entries. macOS permissions, ignored paths, links, other owners and cloud placeholders can limit the results. Use Finder to review inaccessible items. DiskCove never empties Trash.

For individual files moved by Quick Cleanup, Downloads, Large & Old, Duplicates, Similar Images or Mail Downloads, open **Activity → Moved to Trash**. Select **Put Back** and check both paths. DiskCove needs the exact location returned by macOS and access to the same file in your home Trash. It checks the original folder and file again and refuses to overwrite another item. If the file or folder changed, the name is occupied, or access is restricted, check Trash in Finder. Restoring synced files can affect other devices.

### What Activity saves

Starting with 0.11.0, DiskCove saves the most recent 10,000 results for up to 30 days in `~/Library/Application Support/DiskCove/Activity.json`. Entries expire on launch and when recording new activity. A larger batch shows all its results until the next operation or quit. Earlier versions kept receipts only in memory.

The local, owner-only file can include action names, dates, paths, sizes, app identifiers, permission categories, update versions, outcomes and file identity metadata. Detailed errors remain in memory for the session. The history contains no file contents. **Clear History** removes the records and Put Back options after confirmation and leaves files in place.

History is saved after each completed operation. Check Finder if an operation was interrupted, a save failed, or a receipt is missing. Activity warns when it cannot read or save the archive. Whole-folder removals, app uninstalls, Docker prunes, cloud download removal and settings changes have no DiskCove Put Back action. Emptying Trash also removes the ability to restore those files.

## Ignore List

Choose **Add Files or Folders** to protect paths inside your home folder or app bundles in Applications. You can also ignore a result or its parent folder from a review. Ignored paths stay in local app preferences, match without regard to capitalization and cover descendants. A file moved or renamed elsewhere needs a new rule. A replacement at the same path stays protected.

Rules apply to cleanup in Smart Scan, Advanced Cleanup, file scans, browser caches, Mail Downloads, Trash Review, Put Back, iCloud download removal, AI models, Xcode, Leftovers and Uninstaller. An ignored child protects its entire folder from a whole-folder move. Uninstaller still shows protected apps with a restriction. Ignoring an app bundle does not automatically protect separate files in your Library. Add rules for those paths too. App updates, integrity and privacy checks, startup changes and Docker operations run separately.

Changing the list invalidates affected reviews and can clear selections, including groups that lose their retained copy. **Stop Ignoring** removes just that rule. Rescan to see eligible items again. A rule on a parent folder still applies until you remove it.

## Network activity

DiskCove samples the preferred available Wi-Fi or Ethernet adapter every two seconds using macOS interface counters. The charts show traffic in bytes per second, including local transfers. VPN traffic can appear on the physical adapter. DiskCove counts one adapter at a time to avoid double counting. It sends no speed-test traffic and collects no packet contents, destinations or browsing history.

The network path status comes from macOS. A connected path does not guarantee internet access. Pauses, unsupported adapters, adapter switches and counter resets can leave gaps. Session totals include measured intervals only and reset when DiskCove quits.

## iCloud Drive

Choose **Scan iCloud Drive** or **Choose Folder** for a smaller search. macOS may ask for file-provider access. DiskCove reads metadata under the local iCloud Drive folder without opening file contents or requesting downloads. It sorts by local allocation. The sizes next to cloud-only and protected files are logical sizes. Actual disk savings can differ.

Only current, fully uploaded, unshared files that macOS marks as purgeable can be selected. DiskCove skips protected folders, known pin markers, links, repositories, packages and hidden items. Finder’s **Keep Downloaded** status may not always be visible to other apps. Leave anything you need offline unchecked. Use the magnifying glass to inspect a file in Finder.

After you select files, **Review Downloads** shows the paths. **Remove Downloads** rechecks the file and its sync status, asks macOS to [remove the local copy](https://developer.apple.com/documentation/foundation/filemanager/evictubiquitousitem(at:)) and checks for a cloud-only result. No file goes to Trash. If the result is unconfirmed, check Finder before retrying. To [download a file again](https://support.apple.com/guide/mac-help/mchl1a02d711/mac), open it in Finder with an internet connection. This tool covers iCloud Drive only and cannot delete remote originals.

## Browser Cleanup

DiskCove recognizes standard Chrome, Chromium, Brave, Edge, Vivaldi and Firefox profile caches in `~/Library/Caches`. Quit the browser and rescan to include its profiles. Select only the caches you want to rebuild. After confirmation, DiskCove rechecks each cache folder and the browser’s running state before moving it to Trash. The first page load after cleanup may be slower. Quick Cleanup excludes these browser roots to avoid removing fragments of an indexed cache.

DiskCove leaves sign-ins, history, session data and saved passwords alone. **History & Cookies** points to the browser’s own controls, including [Safari’s website data settings](https://support.apple.com/guide/safari/manage-cookies-sfri11471/mac). Safari cleanup is manual. Clearing cookies may sign you out and deleting synced history can affect other devices.

## AI Storage

Each selection covers a whole model folder, including its revisions and weight variants. DiskCove recognizes linked [Hugging Face cache](https://huggingface.co/docs/hub/en/local-cache) snapshots under `~/.cache/huggingface/hub/models--*` and folders ending in `-GGUF` under `~/.lmstudio/models/{lmstudio-community,bartowski,TheBloke}` containing only unsplit GGUF files. Custom locations, incomplete layouts and mixed folders are excluded. The shared [Ollama](https://docs.ollama.com/faq) store at `~/.ollama/models` is read-only in DiskCove.

Stop downloads, local servers and training, quit LM Studio and rescan. [Imported models](https://lmstudio.ai/docs/app/advanced/import-model) can look like downloads. Keep a backup of any unique weights. Review paths before confirming. DiskCove rechecks the folder, checks for visible open files and skips busy or changed models. A process can still start after these checks. Use Finder’s **Put Back** before emptying Trash if you need to restore a model.

## App Integrity

Choose **Check Signatures** to run an offline macOS signature check on third-party apps directly in `/Applications` and `~/Applications`. Large apps may take time. Cancellation takes effect between app checks. **Needs review** includes unsigned apps, ad hoc builds, unverified signers, invalid signatures and checks macOS couldn’t finish. Expand a result to see the reason and path.

**Verified** means the signature passed validation, matched the bundle identifier and chained to an Apple certificate. This check cannot establish notarization or detect malware. A local build may have an ad hoc signature. An interrupted update can also leave a broken signature. Check again after updates finish and confirm unexpected results with the publisher. DiskCove never launches, repairs or removes apps during this check.

## App Privacy

Search the same Applications folders for reasons developers give for requesting access, across 17 categories. The main `Info.plist` can omit access requests. Open **Privacy & Security** in System Settings to see your actual decisions. Location and Local Network are managed there.

For an eligible app, quit it, rescan and choose **Reset Permission**. Check the category, bundle ID and path. DiskCove rechecks the installation and registration, then asks [Apple’s tccutil](https://developer.apple.com/documentation/xcode/resetting-access-to-protected-resources-in-macos) to forget the current account’s decision for that app and category. Copies with the same bundle ID can share a decision. Activity reports whether macOS accepted the request. The app may ask again, and you can change your choice in System Settings. DiskCove never grants access or reads the privacy database.

## Startup Items

Use search to identify a helper by label or program. DiskCove inspects `~/Library/LaunchAgents`, `/Library/LaunchAgents` and `/Library/LaunchDaemons`. **Enabled** describes the launch configuration. A helper may still be idle or subject to other background permissions. Use [Login Items in Settings](https://support.apple.com/guide/mac-help/mtusr003/mac) to review apps that open at login and background permissions.

**Editable only** shows eligible user agents. Review the executable and property list before choosing **Disable Startup** or **Enable Startup**. The change is limited to the current account’s launch setting. It persists across reboots and leaves the original property list and running processes alone. To reverse a change, reopen Startup Items and choose the opposite action. Disabling a helper may interfere with backups, updates or syncing.

Shared services, protected labels, ambiguous or unverified items and managed Macs are read-only. DiskCove checks enrollment locally, rechecks the file, program and launch settings before changes, and verifies the result afterward. If verification fails, rescan before retrying.

## App Updates

**Check for Updates** downloads the full [Homebrew cask catalog](https://formulae.brew.sh/docs/api/) over HTTPS. DiskCove compares apps directly in `/Applications` and `~/Applications` locally. The request sends no app names or bundle IDs. Smart Scan can check this catalog if you enable online updates in **Scan Options**. Background scans never request it.

A catalog match requires the app filename and bundle identifier to agree with a single listing. DiskCove compares numeric release versions. Catalog versions are advisory and can differ by platform, release channel or rollout. **Not compared** means there wasn't a reliable match. Use the app's own updater, the publisher or **App Store Updates** to confirm and install those releases.

If you already use Homebrew, you can enable **Check Homebrew packages for in-app upgrades**. This runs the local [Homebrew CLI](https://docs.brew.sh/Manpage) and may cause Homebrew to contact its servers for package metadata. Only simple, checksum-backed app bundles from the official cask repository with matching installed records qualify. Pinned, self-updating, complex, ambiguous and third-party packages are excluded. The public catalog alone can never authorize an install.

Save your work, quit the app and choose **Review Update**. Check the app path, package name and versions. **Update with Homebrew** rechecks the package, checksum metadata and installed files, then asks Homebrew to upgrade that one cask without quitting apps or requesting administrator access. Homebrew resolves the final package at installation time. DiskCove verifies the resulting receipt and app version before reporting success. Updates cannot be undone through Trash. If confirmation fails, inspect the installed version and Homebrew before retrying.

## Automated health checks

While DiskCove runs, Overview and the menu bar flag low space, sustained CPU load, serious or critical thermal state, and memory pressure events reported by macOS. Click the health status to see guidance. DiskCove takes no automatic cleanup or process actions.

Free space is refreshed about every 20 seconds. The default warning is below 20 GB and clears at 22 GB. CPU must stay at or above 90% for a minute. It clears at 80% or below. Sleep or a long gap interrupts that minute. **Listening** means no memory pressure event has been observed yet.

macOS notifications are off by default. Enable them under **System Monitor → Health**. Snooze for one hour or switch them off at any time. Each issue is announced once per continuous episode while running, and at most once an hour across launches. Settings and notification times stay on this Mac. Quitting stops all checks until the next launch.

## Assistant and storage history

**Assistant** brings together active alerts and findings from your last Smart Scan. A fresh tool check can differ from the original snapshot. Detailed scan results stay in memory during the session. Preferences and the last scan time are saved locally.

**Background scan** and **Checkup reminder** start off. Set each independently to daily, weekly or every 30 days. DiskCove checks for due work about once a minute while running, including with the window closed. Quitting stops checks. After sleep or relaunch, overdue work waits for the next available check. Cancelling a due scan or an error delays automatic retry by an hour. **Scan in Background** checks now without enabling a schedule. Completed scans reset the scan interval. A manual checkup, opening the background result or dismissing a reminder resets the reminder interval.

Background scans skip Mail and online updates even when enabled for manual scans. They never move files, quit apps or change settings. macOS may request folder access. Background results wait in Assistant without overwriting a manual selection. Foreground checks take priority. Open **System Monitor → Health** to opt into notifications.

**System Monitor → Storage** shows 7, 30 or 90 days of free space on the home volume. DiskCove records hourly totals by default and detects a configurable drop from the highest reading in the last 24 hours. The default is 10 GB. Folder tracking starts off. **Choose Folders** supports Downloads, Movies, Xcode DerivedData and Docker Desktop VM data. Selected folders are measured every six hours, after background scans and on eligible rapid drops. **Measure Now** refreshes the comparison. Protected, ignored, replaced or incomplete folders may lack a comparable reading. Deltas are estimates.

Local history in `~/Library/Application Support/DiskCove/StorageTrends.json` contains timestamps, capacities and optional folder identifiers, identity metadata and allocated totals. No individual filenames or contents are saved there. Turn off **Record history** to pause. **Clear History** removes these readings, forgets folder choices and pauses recording. Activity history is separate.

## Advanced Cleanup

Start **Scan Advanced Storage** manually. DiskCove checks known user locations for Homebrew downloads, npm, Yarn, pnpm metadata, pip HTTP caches and unfinished DMG, PKG and XIP downloads. Only recognized data unchanged for at least 30 days is offered. Files may need downloading again. Close package managers, stop builds and finish downloads first. DiskCove rechecks ownership, age, open files, the Ignore List and selected contents before moving anything to Trash. Restore hidden caches through Finder.

**Protected** lists local iPhone and iPad backups, Xcode archives, device support, shared pnpm stores, unavailable simulators and older simulator runtimes when detected. These can contain the only copy of important data or be shared across projects. They cannot be selected for cleanup. Use Finder’s Manage Backups or Xcode’s Organizer, Devices and Simulators or Settings as indicated. Simulator inventory depends on the selected Xcode installation.

## Smart Scan and file review

**Protection** reviews offline app signatures and enabled user agents with configuration concerns. It cannot rule out malware. **Performance** highlights other enabled user helpers and visible apps using at least 1 GiB of resident memory or 80% of a single core during the sample. A high reading can reflect useful work. **Applications** covers apps last used at least 90 days ago, possible leftovers and optional catalog updates. **Cleanup** and **Storage** cover files, browser caches and developer build output. Mail and online updates are off by default. Enable them under **Scan Options** before a manual scan. Off, unavailable and partial checks are identified separately.

**Smart Scan** starts with nothing selected. **Suggested cleanup** counts each suggested file once. It includes eligible app caches and logs at least 30 days old, plus extra exact copies in Downloads. It keeps the copy with the earliest modification date in each group and skips groups containing recognized installers. Expand a row to review individual paths. Choose the files or categories you want, or use **Select All Suggestions**, then check **Review Selection**. The total measures allocated storage. Actual space recovered can differ.

**All scan results** keeps separate selections for each tool. The same download can appear under several tools, so avoid adding their totals together. Use these reports to review installers, choose different copies to keep, inspect large or old files and review Xcode build folders. Click Overview to revisit the summary. A new Smart Scan clears the previous suggestions and selections. Smart Scan stays local unless you enable online updates. It does not check for malware or prune Docker.

**Duplicates** offers **Smart Selection → Keep Oldest** or **Keep Newest** by modification date. These actions select the extra copies in visible groups and leave groups with existing selections alone. A search matches whole groups, including copies whose names differ. Ties use the first path in alphabetical order. Open a group to preview a file with Quick Look. **Keep Only** retains that file and selects every other member of its group. **Clear All** also clears hidden selections. The estimate excludes the retained copy.

**Large & Old** starts with files occupying at least 100 MB on disk **or** last modified at least 90 days ago. Use **AND** to require both limits. **Any size** and **Any age** turn off their respective limits. Choose a file type or search a path to narrow the results. **Reset** restores the starting filters.

Choose **Last Used** to look up local Spotlight dates for this scan. DiskCove requires a recorded use count or usage history to accept a date. Unknown dates sort last and never satisfy an age condition. A file can still qualify by size with **OR**. Usage records can be incomplete or stale. Rescan to refresh them.

**Select Shown** and **Deselect Shown** affect all matching files in the selected category, including rows below the fold. Changing filters preserves your choices. The footer flags hidden selections and **Review Selection** lists every selected path. Check unique originals carefully. Moving synced files can affect other devices.

**Similar Images** searches for close visual matches such as resized and recompressed images. Click a thumbnail to compare two versions side by side. In larger groups, use the arrow keys to change the right image or hold Option while pressing an arrow key to change the left image. Each side skips the other image. **Select for Trash** updates the gallery, and **Done** returns to it. DiskCove locks the last remaining image in each group and rechecks both files before a move. Color, brightness and aspect ratio can match across different photos, so review the images yourself.

The image scan covers single-frame JPEG, PNG, HEIC, HEIF and WebP files supported by macOS, up to 48 MiB, 64 megapixels and 16,384 pixels per side. Low-detail photos and unreadable files can be skipped. The search limits comparisons in crowded groups. Photos libraries and cloud placeholders are excluded.

## Review before moving files to Trash

1. Start a scan. macOS may ask for access to the folders being inspected. Denied or unreadable locations appear in scan details when detected. You can cancel scanning.
2. Inspect the results and quit affected apps. Eject mounted disk images. Old files can still be useful, and caches may need rebuilding. A scan selects nothing.
3. Check the files you want to move. **Review Selection** lists every selected path, including files hidden by filters, plus the retained path for duplicates and similar images.
4. Choose **Move to Trash**. DiskCove rechecks eligibility and file identity and compares each selected duplicate with the retained copy again. If a check fails, that file stays in place. Open **Activity** to see any errors.
5. Use **Put Back** in Activity when available, or check Trash in Finder. Keep a backup. Space is generally reclaimed only after Trash is emptied.

File checks and the macOS Trash call are separate operations. Avoid changing or syncing the files during a move. Duplicate matching compares the main data stream. Tags, extended attributes, resource forks and folder context can differ.

### Running Apps

Open the menu bar panel to see the three highest readings by **Memory** or **CPU**. Samples update about every two seconds while the panel is visible. CPU needs two samples. Hover over the rows to pause the ranking, click another app to switch to it or choose **Running Apps** for the full list.

Running Apps samples regular GUI apps every three seconds while the view is open. Each row covers the main process only. A CPU reading of 100% means one full core. Resident memory can include shared pages. Helpers, background services and the differences between memory measures explain why these rows need not add up to system totals.

Save your work before requesting a quit. DiskCove checks the process identity again after confirmation and sends an ordinary quit request to eligible third-party apps directly in Applications. Apps can decline. macOS handles login and background item changes in System Settings.

### Uninstaller

DiskCove looks for app bundles directly in `/Applications` and `~/Applications`. It skips Apple bundle IDs and DiskCove itself. **Last used (oldest)** sorts by the local date Spotlight reports. Use **Last used 90+ days ago** to exclude recent and running apps and apps without a known date. Spotlight records can be incomplete or stale. Refresh the list before deciding what to remove.

Select **Largest** to measure bundle sizes on demand. This can take time for large apps. The total covers measured app bundles only. Related files are reviewed separately. Open an app for a fresh inspection. Quit it, check the paths under **Review Uninstall**, then confirm. The app moves first. If that move fails, related files stay in place.

Related items are unchecked by default. Only exact bundle-ID matches in your Library’s Caches, Logs and Preferences folders qualify. DiskCove withholds these items when it detects another copy with the same ID or cannot check the inventory. Copies elsewhere can still share settings. Application Support, containers, helpers and system extensions stay in place. For software with system components, use the vendor’s uninstaller.

### Leftovers

DiskCove looks for the same bundle identifier in at least two of `~/Library/Caches`, `~/Library/Logs` and `~/Library/Preferences`. The matching files and folders must have been unchanged for at least 30 days. The scan checks both Applications folders recursively, skips related installed app families, and checks macOS for registered or running copies. An unreadable app inventory blocks cleanup.

An app on a disconnected disk or outside the scanned locations may still use these files. Preferences can contain settings you want to keep. Nothing is preselected. Inspect the paths before confirming. Each move rechecks ownership evidence and file identity. Application Support and sandbox containers are excluded.

### Xcode

Quit Xcode and finish builds first. Under `~/Library/Developer/Xcode/DerivedData`, DiskCove checks project folders for `Build/Products`, `Build/Intermediates.noindex`, `Index.noindex` and `Logs`, plus the shared `ModuleCache.noindex`. The newest modification in each offered tree must be at least seven days old. Cleanup skips changed folders and stops moving items while Xcode or a recognized build process is detected. Custom build locations, source checkouts, archives and simulators are outside this scan. Subsequent builds can take longer.

### Docker Desktop

**Pruning is permanent and bypasses Trash.** Finish builds before continuing. DiskCove uses the [Docker Engine API v1.47](https://docs.docker.com/reference/api/engine/version/v1.47/) over the current user’s `~/.docker/run/docker.sock`. It requires a running Docker Desktop engine. It ignores CLI contexts, remote hosts and other engines. It never starts Docker or edits virtual disks.

The scan estimates unused, unshared build cache older than seven days. After **Review Prune**, DiskCove rechecks the socket, engine and eligible records. **Prune Build Cache** requests one default build-cache prune with `until=168h`. This applies to the whole eligible category. Docker determines the final set when processing the request. DiskCove never requests an image, volume, network or container prune. Reclaimed space inside Docker can differ from free space gained on macOS. If the result is unconfirmed, rescan before deciding whether to try again.

## Scan boundaries

- Quick Cleanup checks regular files in `~/Library/Caches` and log files under `~/Library/Logs` last modified at least 30 days ago. Log types are `.log`, `.log.gz`, `.ips` and `.crash`. It also looks for `.dmg` and `.pkg` files directly inside `~/Downloads` that are at least seven days old.
- Common database extensions and cache directories with recognized store markers are excluded from cache cleanup. These checks are conservative heuristics. Review the file paths before acting.
- Space Explorer, Duplicates, Large & Old and Similar Images accept subfolders of your home directory. The file scanner excludes hidden entries, symbolic links, hard-linked files, empty files, other owners’ files, immutable files, detected packages, dataless placeholders, nested volumes and directories with a Git marker. It skips directories named Library, Applications, node_modules, DerivedData and vendor. Space Explorer stays read-only. The file cleanup tools move individual files.
- Uninstaller, Leftovers, Browser Cleanup, AI Storage and Xcode can move whole folders. DiskCove checks their metadata again before each move, including hidden entries. It rejects symbolic links at the root, treats links inside the tree as leaves and skips trees with Git markers or unreadable entries.
- Storage results use allocated blocks on eligible files. APFS sharing, compression, snapshots and allocation rounding mean totals can differ from Finder or actual recovered space. The overview reads available capacity from the home volume.
- CPU load is the busy share of processor ticks between samples. Memory estimates include resident anonymous pages minus purgeable pages, plus wired and compressed physical pages. They exclude file caches and swap. The monitor samples every two seconds.

## Contributing

File discovery, comparison and move validation live in [CoveCore](Sources/CoveCore). The [macOS app](Sources/DiskCove) owns the interface, permissions prompts and session state. Keep new cleanup rules narrow and add fixture-based tests for both inclusion and rejection. The [tests](Tests/CoveCoreTests) use temporary files, locally signed test bundles and simulated moves, privacy resets, cloud providers, launch settings, catalogs and Homebrew commands. They leave installed apps, privacy decisions, startup settings, iCloud files and Trash alone.

```sh
swift test -Xswiftc -warnings-as-errors
./script/build_and_run.sh --verify
```

For a larger local check, run `DISKCOVE_BENCHMARK=1 swift test -c release --filter ScanPerformanceTests`. The test creates 10,000 temporary files, checks 100 duplicate pairs and excludes a partial download. It prints elapsed times for Space Explorer, Smart Scan and cancellation during enumeration and comparison. The default test uses 600 files. Timing depends on the Mac and current workload. Cancellation timings start at the scanner’s progress callback and exclude UI latency.

See [artwork provenance](Resources/Artwork.md) and the [MIT license](LICENSE).
