# TidyBeacon

A free, MIT-licensed macOS utility for finding old files, managing apps, cleaning developer storage and monitoring your Mac. Written in Swift and SwiftUI. No account, subscriptions, analytics, privileged helpers or bundled dependencies.

![TidyBeacon lighthouse](Resources/TidyBeacon.png)

## What’s new in 0.51.0

- **Smart Care** prioritizes the first results and visible pages as you scroll. Cancelling keeps the previous results available once checks stop safely.
- **Space Explorer** continues folder reviews beyond 50,000 entries. Save a private seven-day draft and review unchanged files separately when other choices become unavailable.
- **Background Items** compares launch arguments, schedules and executable identities. Optional monitoring includes standalone jobs. Change alerts help you decide what to review.

## Get started

See [Installation and upgrades](INSTALL.md) for local ZIP and disk image packages, update precautions and recovery. Follow [Release preparation](RELEASE.md) to prepare and verify a local beta. A local package does not imply public availability.

Requires macOS 14 or later and a Swift 6 toolchain with the macOS SDK. Run these commands from the source directory.

```sh
mkdir -p .build/fixtures
DISKCOVE_TEST_DIR="$PWD/.build/fixtures" swift test
node --test BrowserExtension/*.test.mjs
./script/build_and_run.sh
```

Use an absolute, local fixture path without symlinks. The launch-item tests reject paths that macOS normalizes to a different location. Node 18 or later is only needed to test the Chrome extension.

The script builds a release app for the current Mac, bundles its resources, signs it ad hoc and opens `dist/TidyBeacon.app`. You can drag the app to Applications. Use `--package` to build without launching, or `--verify` to check that the new executable stays open. The Codex **Run** action uses the same script.

Use `./script/build_and_run.sh --universal` to build both Apple silicon and Intel slices with Xcode installed. It creates `dist/TidyBeacon.app` and `dist/TidyBeacon.zip` without launching, extracts the ZIP, verifies both architectures and ad hoc signatures for the app and its optional helper, compares contents and prints the ZIP’s SHA-256. These hardened runtime builds are for local use. Public distribution requires Developer ID signing and notarization.

TidyBeacon is the new name for DiskCove. Version 0.20.0 retains the bundle ID `org.diskcove.app` and uses the existing `~/Library/Application Support/DiskCove` folder. Leave that folder in place for Activity, recovery, quarantine and storage history. Recheck login and folder access if macOS prompts after the upgrade.

TidyBeacon allows one active session per macOS user. A second launch brings the running copy forward, including when its window is closed. A higher build requests a normal quit and waits for the old session to close. After 30 seconds you can keep waiting or cancel the new launch. If the old session declines to quit, finish your work there and open the new copy again. Leave the reusable locks in Application Support in place. macOS releases them when the app exits.

## Getting around in 0.51.0

Choose **Smart Care** for a checkup or open **Cleanup**, **Protection**, **Performance**, **Applications**, **Storage** or **Developer**. The arrow beside each group shows all its tools. **Activity**, **Ignore List** and **Open Trash** stay at the bottom.

Use **Settings** (⌘,) to choose Night, Day or System appearance and to show or hide the menu bar monitor. Smart Care displays live CPU and memory readings. Its seven-day chart shows the change between available readings once they span an hour. While history is paused or starting, it shows the current percentage free.

The first time TidyBeacon shows the guide, choose **Next** for a short tour or **Skip Guide** to go straight to work. Reopen it from **Help → TidyBeacon Guide**. The guide never starts a scan or requests folder access.

Press **⌘1** for Smart Care. **Recommended next** prioritizes active health alerts, unfinished selections and findings from your latest scans. Each row opens a review. Storage amounts describe files on disk, and different reviews can include the same file.

Expand a group in the sidebar or press **⌘F** and search for a tool. Try “Docker” or “Network” to go directly to those tabs. Return opens the first match and Escape clears the search. Use **View active scan** to return to a scan running in another view. A completion message links to the results.

**Smart Scan** shows the current stage and elapsed time. A partial result identifies checks that were skipped. Scanning never moves files. TidyBeacon respects Reduce Motion for its scan animation and transitions.

Open **Scan Options → Checks** to choose the standard checks for Smart Care. The lightning bolt marks checks available in Quick Scan. Each scan needs at least one enabled check within its scope. Scheduled scans respect these choices and their existing location and permission limits. Startup checks and enabled helpers share an inventory. Large or old files, duplicates and similar images share a folder walk, but you can enable each analysis independently. Retrying checks refreshes only enabled dependencies. **Restore standard checks** leaves optional checks and permissions alone.

By default, **Quick Scan** in Smart Care checks old caches and logs, closed browsers’ caches, startup items, launch agents and running apps locally. You can review the results without scanning personal folders, finding duplicates or going online. **Run Smart Scan** starts the full Deep Scan directly.

During a manual Deep Scan, **Early review** shows eligible items while scanning continues. Open a section to review up to 64 items at a time. Cache and log pages arrive as the scan finds them. Use **Show more** to review later pages without waiting for the folder scan to finish. Browser caches, eligible installers, idle Xcode build outputs and verified extra copies can appear as their checks finish. Check the path of the retained copy before marking an exact duplicate. Similar images stay in their own review.

These lists are provisional. Resuming and finishing a scan rechecks marked items, busy apps and builds, and any retained copies. Exact copies must still match in contents and metadata. No files move while the scan runs. Check your choices against the final results before confirming. A changed file, an exclusion, a protected copy or an overlapping folder can prevent a choice from carrying through. Cancelling discards the draft.

**Pause Deep Scan** stops at the next checkpoint. The current browser, network or scanner request may need to finish first. Keep the app open. **Resume Deep Scan** rechecks marked files and browser eligibility before continuing. The completed report checks choices again before review. Deep Scan yields processing time during high system load, heat, low power mode or slow duplicate reads. It keeps the same file and safety checks. Preview pages for visible categories take priority while scrolling. **Cancel Scan** shows a stopping message while active checks finish. The previous report stays locked until the scan and any selection rechecks have stopped.

**Continue with Deep Scan** checks again using current Scan Options and asks before replacing selections. To go back, choose **Stop & Review Quick Results**. TidyBeacon stops the deeper checks before unlocking the earlier review. After Quick finishes or a manual Deep Scan is interrupted, only a reminder carries across launches. Continuing starts a fresh scan. Selections and approvals never carry over to a new scan.

Check the action and selected size before confirming. **Activity** separates completed items from failures. The latest cleanup shows the observed change in free space separately from the size of processed items. Other apps and system writes may affect this measurement. Moving files to Trash does not immediately free disk space. Removing local iCloud downloads keeps the originals in iCloud. Docker reports its own reclaimed space, which can differ from the change in Mac free space.

### Smart Insights

Click the lightbulb **Explain This Item** in a cleanup or file review. The panel explains what TidyBeacon recognizes, what could happen if you remove the item, and whether to check Recovery Center or Finder. It gives one of three recommendations — **Keep**, **Review first** or **Consider removing**. The confidence label describes the quality of the match. Opening it never changes your selection.

The rules use the scan category and local metadata. A matching app identifier, download label or Spotlight creator field can help identify an app, but cannot prove who created the file. Unknown and personal files get conservative advice. No file is uploaded for analysis. A suggested action is advisory. TidyBeacon checks eligibility again when you act, and only a verified receipt can enable Put Back.

### Cleanup Planner

Choose **Plan Cleanup** in Smart Care, Assistant or System Monitor → Storage. Set how much **additional** free space you want in whole MB or GB. A Health shortfall can fill the amount for you. During a rapid drop above your reserve, you can use the measured loss rounded up to whole MB. Neither suggestion replaces a saved goal automatically. Use **Scan Options** to choose locations and optional checks, including Advanced Cleanup, Mail and online version checks. **Build Unified Plan** runs a fresh Smart Scan and opens a combined review. If tasks are already selected, confirm before replacing them. **Review Last Scan** uses existing results and keeps the selections. **Quick Options** checks common caches, Xcode build data, installers and Trash receipts separately.

**Unified Cleanup** ranks old app caches and logs first, then browser caches and Xcode build data, then Advanced Cleanup and installers, then personal files including extra copies, Mail downloads and large or old files. Only eligible results from enabled checks appear. A busy Xcode build can prevent coverage. Review the scan gaps before relying on the estimate. Each path contributes once, a whole folder covers its descendants and retained duplicate copies are protected.

If the goal is still out of reach, choose **Check Cloud Downloads** in the planner or the unified review. This separate metadata scan looks at recognized sync roots on the home volume. It excludes the unified Trash candidates, their duplicate keepers, existing file selections and ignored paths. It starts with nothing selected. Only eligible iCloud downloads contribute to the download estimate. Review their paths and confirm separately. TidyBeacon checks the goal, sync status and file again before requesting removal of local downloads.

For Google Drive, Dropbox and OneDrive, reveal the file in Finder, verify sync and use the provider’s online-only control if available. Never delete a synced file to free just the local space. Click **Check Space** to measure the change. Provider totals, estimates and requests to remove downloads never count as confirmed progress. See [Cloud Cleanup](#cloud-cleanup) for eligibility and offline access limitations.

The review shows what you selected, what remains recommended, what needs a manual decision and any estimated shortfall. **Check Trash Receipts** verifies outstanding home Trash receipts since the goal began. This runs automatically if Trash was included. **Check Space** refreshes measured progress and any requested receipt check. Trash contents still use storage. APFS sharing and other disk activity can affect the final change. After a cleanup, review the receipts in Activity or continue the goal with a fresh plan.

**Continue Goal** in Smart Care or Activity compares the original free space with a fresh reading on the same volume. The amount, starting reading, time and volume identity survive relaunch. File selections and removal approvals do not. A changed volume or capacity pauses the comparison. Changing the amount starts a fresh goal. **Remove Goal** or **Finish Goal** clears the goal without touching files or history. The goal is separate from your Health threshold. Verified Trash receipts since the start are shown separately. Only measured free space counts. Unrelated writes can increase the shortfall. To plan without a goal, use **Review Tasks → Cleanup** after scanning.

The planner counts each eligible path once and ranks recommended groups first, largest first within each priority. **Select to Goal** adds old cache and log files, largest first, stopping after the first whole file that meets the remaining estimate. **Select Recommended** adds all eligible recommendations if the goal is larger or unset. Your own selections stay in place. Items marked **Review required** need a manual choice. Expand a group for paths and retained copies. Protected data stays outside the plan.

If the recommended files and your selections fall short of a goal, the planner offers up to one eligible browser cache and one stale Xcode output at a time. It favors the smallest folder that covers the remaining estimate, otherwise the largest contribution. The gap assumes you also choose all unselected recommendations. Each option shows its size, path and rebuild cost. **Add … to Plan** adds just that folder for review. The planner recalculates after each choice. Xcode logs, personal files and managed storage are excluded from these offers.

Use **Run Selected** to inspect the full list before confirming. Activity compares the goal to measured free space on this Mac. A move to Trash usually leaves space in use. Activity measures free space before and after the cleanup and again after you put back or delete items through **Review This Cleanup**. Use **Check Space Again** to refresh the result after Finder changes. Other disk activity affects the comparison.

**Scan History** in the planner and Assistant keeps up to eight summaries in local preferences. It stores scan times, totals by category, coverage status and a fingerprint of the scan settings and locations. It saves no file list or reusable selections. Changes refer to net counts or newly represented groups from comparable scans. Partial checks are excluded from affected comparisons. **Clear Summaries** leaves the current review, Activity and storage history untouched.

## What you can do

| Tool | How it works |
| --- | --- |
| Smart Scan · ⇧⌘R | Review 17 checks across Cleanup, Protection, Performance, Applications and Storage. Use Review Tasks to combine cleanup, maintenance and eligible updates. |
| Disk Health | Inspect APFS volumes, drive status and local snapshots. Investigate differences between free space and file totals. |
| Devices | Monitor local external drives and supported accessory batteries. Explore a volume, review its Trash or request ejection. |
| Assistant | Review recommendations and schedule local checks and maintenance reminders. |
| Advanced Cleanup | Inspect package caches and incomplete installers. Review protected device backups, shared package stores, simulators and Xcode data separately. |
| Downloads · ⌘J | Browse downloads by file type or source app. Filter by size, age or name. Preview files with Quick Look before deciding which to keep. |
| Ignore List | Exclude files and folders from cleanup across launches. Use the crossed-out eye beside a result to protect it or its parent folder. |
| Quick Cleanup · ⌘R | Review old app cache files, selected log types, and downloaded installers. Expand groups to see individual paths, sizes and dates. |
| Space Explorer · ⌘O | Scan the startup disk, a local drive or a folder. Select files across folders, preview them and review growth in **What Grew?**. |
| Duplicates · ⇧⌘D | Find exact copies by length, streaming SHA-256 and byte comparison. Preview a file or choose which copies to keep by modification date. |
| Large & Old | Scan Downloads or a folder in your home directory. Combine size, age, file type and path filters. Choose modification or recorded last-use dates. |
| Similar Images | Compare folder images and screenshots, see suggested keepers and review estimated savings before moving files to Trash. |
| Apple Photos | Compare locally available Photos previews on request. Review selected images and the effect on synced devices before requesting removal through Photos. |
| Cloud Cleanup | Inspect storage by account, verify matching contents across cloud and local files and release eligible iCloud downloads. |
| Browser Privacy | Review profile caches, manage site data, inspect recent items and set up Browser Care for Chrome. |
| Mail Downloads | Review old local attachment copies after quitting Apple Mail. Only selected files move to Trash. |
| AI Storage | Compare local models and review old assistant caches. Shared Ollama data, logs and temporary folders stay protected. |
| Trash Review | Sort, preview, restore or permanently delete selected eligible files. |
| Malware Scan | Set up optional ClamAV, update signatures, schedule checks, review protection history and restore quarantined downloads. |
| App Integrity | Check installed apps or opt into local signature and helper change alerts. Expand an app to see signing details and review its privacy declarations. |
| App Privacy | Search by app or permission, open Privacy & Security or reset one eligible permission for one app. |
| Background Items | Trace services and extensions to their apps, inspect CPU and memory use, and manage eligible user agents. |
| App Updates | Check app and macOS versions, read release notes, set reminders and review eligible updates together. |
| App Manager | Rank apps by total footprint, compare installed versions, inspect helpers and extensions, reset selected data or uninstall apps. |
| Leftovers | Find old files from removed apps. Optionally watch for apps moved to Trash while TidyBeacon is running. |
| Developer → Xcode | Choose old build outputs, logs, indexes and module caches to move to Trash. |
| Developer → Docker | Inspect the local Docker Desktop build cache. Review the estimate before confirming a permanent prune. |
| Developer → Environments | Measure local virtual disks, test runs, worktrees or build folders in one project. This view is read-only. |
| System Monitor | Compare 1, 5 or 10 minutes of CPU, memory and swap history. Check thermal state, time awake and battery information. |
| System Monitor → Running Apps | Review performance incidents, rank disk writers, inspect helpers, check responsiveness or request a normal quit. |
| System Monitor → Network | See current upload and download rates, recent peaks, a one-minute graph and session totals. Click the transfer rates in the menu bar popover to open this view. |
| System Monitor → Health | Check alerts, battery condition, cycle count and maximum capacity when available. Choose a free-space threshold and optionally enable or snooze macOS notifications. |
| System Monitor → Alert Inbox | Opt into local summaries of storage, CPU, memory, thermal and app incidents, ClamAV findings, signature changes, coverage gaps and scheduled update checks. |
| System Monitor → Storage | Investigate what uses space now, compare folder growth and track free space. Click the menu bar storage meter to open this view. |
| Menu bar | Click the CPU percentage for the top apps by memory, CPU or disk writes, free space, network activity, thermal state and battery level. **Open Monitor** brings back the dashboard. |
| Activity | Review results by cleanup session, filter failures and use Recovery Center to put back eligible files and folders. |

Closing the window leaves TidyBeacon running. Toggle **Show CPU load in the menu bar** in System Monitor to hide or restore the item. Use **Quit** to stop the main monitor. If you have enabled **Protection after quit**, pause or disable that helper separately in Malware Scan. If a cleanup or update is in progress, wait for Activity and quit again.

## Downloads

Choose **Scan Downloads** to check `~/Downloads` and eligible subfolders. Choose **File Type** or **App** to see counts and allocated space. Grouping by app reads the local download agent label from macOS quarantine metadata. The label may be inaccurate. Missing or unsupported labels appear as **Unknown app**. TidyBeacon does not need browsing history or download URLs. Search and size or age filters update those totals. Click the eye beside a file for Quick Look, or the magnifying glass to reveal it in Finder. Large & Old also supports previews.

Nothing is selected automatically. The review sheet lists every selection, including files hidden by another category or search. Finish active downloads, eject mounted installers and keep any unique originals you need. TidyBeacon skips recognizable partial downloads, including common browser suffixes and aria2 markers, and checks again before moving a file. Some downloaders write directly to the final name.

## Space Explorer

Choose **Scan Startup Disk**, a connected local drive or **Choose Folder** (⌘O). macOS may request access. The map measures allocated blocks without opening file contents. External drives and protected locations are read-only. Links, online-only items, nested volumes and some system locations are excluded. Hard links are counted once. Skipped paths and unaccounted space help explain differences from reported usage. Shared APFS storage and snapshots can also affect totals.

While the scan runs, **Measured so far** shows a partial category map, the file count, allocated bytes and skips. These values come from the same inventory as the final map. The preview has no file actions. Canceling discards it.

Drill into folders on the map or in the list. Open **Categories** to see estimated totals based on paths and file types and go to the relevant review. The largest-files view lists up to 1,000 items. Very large scans keep a summary and let you rescan a folder to see more detail. Scanning the startup disk skips other users’ private homes, selected system databases and common credential folders. Use Quick Look on eligible documents or media, or reveal an item in Finder.

Select the circles on the map, in **List** or under **Largest files** to collect eligible documents, media, archives and installers across folders. The footer shows the total allocation. Open the selection to review individual paths or remove picks. **Review Selection** rechecks the files before asking to move them to Trash. Only unchanged, non-executable files you own in eligible local home folders qualify. Folders cannot be selected for removal. Rescanning clears the selection.

### Review a folder

Use **Review Folder…** while viewing an eligible local folder in Map, List or Largest files. **What Grew? → Review Files** opens the same review for a changed folder. It reads the folder and its subfolders again, independently of the largest 1,000 files. A batch examines up to 50,000 directory entries. **Continue Scanning** brings in the next batch and keeps your filters and marks. The visible list covers one batch. The totals above it accumulate across batches, with protected, ignored and inaccessible entries shown separately. Hidden names count toward the batch limit but stay out of these totals. These readings reflect when each batch was scanned. A changed folder can require **Restart and Recheck Marks**. Hidden items, protected locations, archives, installers and executables are excluded from bulk selection. Managed disks, virtual machines, Codex runs, worktrees, external volumes and storage incident investigations remain inspection-only.

Filter eligible documents and media by type, size, last modification and path. **Select Page** marks only the displayed page of up to 100 matches. Choices on other pages or behind a filter require an explicit decision. **Add to Selection** rechecks the choices before merging them with your existing selections. Cancelling the sheet leaves the prior selection intact.

Choose **Review Selection** to check all paths again. No folder is ever moved as a unit. Confirm each batch before moving files to Trash. The limit of 4,096 saved items is shared with other pending cleanups. Use **Pause Cleanup** and **Activity → Review Remaining** for a fresh check of untouched files and **Recovery Center** for verified receipts. Changed, protected or inaccessible files are listed separately. Review the remaining eligible paths and choose whether to keep them. Use Review Selection again before confirming. Busy and uncertain items stay in place.

**Save Draft…** is optional. Confirm to save a single folder review on this Mac for seven days. A draft includes your search text, filters, batch position, earlier totals and up to 4,096 marked paths and file identities. It stores no file contents or approval. Saving again requires confirmation to replace the previous draft. Use **Resume Draft…** in Space Explorer to recheck the folder, reread the saved batch and review surviving marks. If the position or ignore settings no longer match, discovery starts over with fresh totals. A missing or replaced root cannot be resumed. Use **Forget Draft** to remove a saved review even if the folder is gone. TidyBeacon checks for expiry on launch and when reading the draft. Ordinary unsaved selections clear when you rescan.

### What Grew?

Open **What Grew?** and choose **Save Baseline**. Rescan the same location and select a saved date to compare top-level folders and files. Enable **Include nested folder names and sizes** when saving to compare changes within those folders later. The optional list includes up to 4,096 of the largest folders through eight levels. It can include hidden names. A folder missing from a capped list may simply have fallen below the cutoff. Nested totals overlap, so only the top level counts toward net change. A rename, move or change in eligibility can appear as a removal and an addition. Select an eligible changed file directly, or use **Review Files** on an eligible changed folder to filter documents and media. The size increase alone does not indicate how much you can recover.

TidyBeacon keeps up to eight saved dates per location, with a limit of 32 across folder scans. Each drive with a stable volume identifier has separate history. Files named `SpaceBaseline*.json` in `~/Library/Application Support/DiskCove` store the location name, scan date, immediate child names and allocated sizes, optional nested folder names and sizes, plus fingerprints of identity and coverage. No file contents are included. Changes to identity, access or the Ignore List can prevent comparison. Folder scans need complete coverage. Drives can be compared when the recorded exclusions match. Existing single baselines remain readable. If coverage differs, save a fresh scan. **Forget** can remove the selected date or the location’s history without changing scanned files.

## Mail Downloads

Quit Apple Mail and choose **Scan Mail Downloads**. macOS may ask for access. TidyBeacon checks only `~/Library/Containers/com.apple.mail/Data/Library/Mail Downloads`. It looks for one recognized regular file in an individual UUID folder. Both must be unchanged for at least 30 days. Mixed folders, links and unrecognized file types are skipped. The scan uses file metadata and leaves messages and mailbox attachments alone.

Open files in Finder to check for edits you may need. A downloaded copy can contain your only edits. Back up anything important, close editors, select the copies to remove and choose **Review Selection**. TidyBeacon rechecks the file and looks for open handles before moving it to Trash. Avoid opening Mail or editing files during cleanup.

## Trash Review and recovery

After moving items to Trash, **Activity → Review This Cleanup** checks only that cleanup’s saved receipts in your home Trash. Choose **Keep in Trash**, review a **Put Back** or select eligible files for **Review Deletion**. Changed, ignored and unverified items stay out of this list. Folders are never eligible for permanent deletion here. Use **Recovery Center → Review Trash** to revisit one cleanup later. Keeping items in Trash leaves them available to Finder and does not schedule deletion.

**Scan Trash** measures your home Trash and your account’s Trash on supported local, writable external volumes. Search by name or sort by size, modification date, file type or name. Modification time is the file’s timestamp, which may predate its move to Trash. Use Quick Look or reveal an item in Finder. Permissions, ignored paths, links, other owners and cloud placeholders can limit the results.

**Select Shown** applies to eligible files matching the current filter. Changing the search retains earlier selections. Check the count outside the search and review all paths before acting. **Put Back** requires a verified TidyBeacon receipt and an available destination. Use Finder for items without receipts.

**Review Deletion** is separate from Smart Scan. It requires typing `DELETE` and permanently removes only selected eligible files, one at a time. There is no undo. Folders, links, executables and files that fail identity or open-file checks are ineligible. TidyBeacon checks each file again in a private staging folder inside Trash. Avoid moving or editing files during this operation. After an interruption, look for a **TidyBeacon Review** folder in Trash. Check Activity for failures. On supported APFS volumes with macOS 26 and a compatible build, TidyBeacon checks open files in bulk and asks macOS to refuse removal of busy files. Older versions and other volumes use individual checks. If verification times out the affected files stay in Trash. Measured file sizes and the change in free space can differ.

### Recovery Center

Open **Activity → Recovery Center** to see cleanup sessions across launches. **Undo Cleanup** previews all eligible items in a session. You can also select individual items and choose **Review Put Back**. Check the paths in Trash and the original destinations before confirming. If several versions share a destination, choose one. **Recheck** clears the selection and refreshes availability.

For **Uninstall** and **Reset App**, check the recovery label beside each path before confirming. **Review App and Files** previews one app and its eligible related files. **Undo Cleanup** can include multiple apps. For individual selections include the app before restoring its data. TidyBeacon restores bundles first, leaves them closed and checks each item separately. A conflict can leave a partial result. Review Activity and recheck remaining items before retrying.

App recovery is limited to directly installed, user-owned apps in `/Applications` or `~/Applications` with verified signatures or valid local ad hoc seals and unambiguous ownership. An ad hoc seal does not establish publisher trust. Standard relative links inside a signed framework under `Contents/Frameworks` are eligible only when they point through `Versions/Current` to the expected local binary or recognized framework directories. Other links, shared files and ambiguous ownership can require manual recovery.

The original app must still match before its preferences, direct caches or logs can return. Four recognized layouts under the bundle identifier’s or an eligible app’s named Application Support folder can also qualify — `GPUCache`, `Cache/Cache_Data`, `Code Cache/js` and `Code Cache/wasm`. The support and parent directories must be the ones reviewed. Recreated settings, reinstallation, a running app, changed signatures or altered cache layouts can prevent recovery. After a partial restore, use **Review Remaining App Data** for the remaining verified items. Check unresolved files in Finder. App receipts use the same local Activity retention as other moves. They contain no preference contents. Clearing Activity or emptying Trash ends in-app recovery.

Recovery still supports earlier verified file receipts. Starting with v0.22.0, eligible folders can also receive receipts. Those folders include recognized browser caches, eligible Xcode build outputs and recognized app caches in Advanced Cleanup. Quit the affected apps and finish builds first. Folder receipts use a fingerprint of descendant paths and file metadata. Linked or shared files, changed contents, open files, a changed original parent, an occupied destination or restricted access can prevent recovery. TidyBeacon never merges folders or overwrites an existing item. Check unavailable items in Finder. Restoring synced files can affect other devices.

### Pause and review remaining cleanup

**Pause Cleanup** stops a supported multi-item Trash operation at a safe boundary. An in-progress check can stop, and a move already in progress can finish. TidyBeacon attempts at most 100 items in each of these confirmations. A file-use timeout stops the batch early. Items already moved stay in Trash. For a Smart Care selection with more than 100 cleanup items, review updates and maintenance separately.

Open **Activity → Review Remaining** to see what moved, what was blocked, what is uncertain and what is untouched. Expand a group to check saved paths or forget an individual reminder. **Forget Selection** discards that selection without touching files or recovery receipts. **Review** checks at most 100 untouched items in one category. Inspect the fresh list, acknowledge the review and confirm again. Changed files, different parents, missing keepers or exclusions can reduce the list. Forget stale paths and rescan in the original tool. File-use checks run again for each move. No previous consent, idle result or approval to quit an app carries over.

The local review covers supported regular-file and exact-copy selections, browser caches, Xcode outputs, AI Storage, Advanced Cleanup, Mail downloads and eligible Smart Care cleanup. Eligible Space Explorer files also support Review Remaining. Similar images, dependent leftovers, app management, restores, cloud actions, permanent deletion, quarantine and updates retain separate workflows. A blocked attempt may appear in **Retry Skipped Items**. An interrupted move requires reconciliation and stays out of Review Remaining even if it cannot be verified. Check uncertain items in Finder.

TidyBeacon keeps up to 4,096 untouched identities across selections for up to seven days. Paths, metadata and keeper identities stay with your private activity records. If the selection cannot be saved, choose fewer items or finish or forget older selections. Activity prioritizes recovery receipts when storage is tight. Check its warning before quitting. Clear History removes saved selections too.

### When a file-use check stops cleanup

**Stop Checking** cancels a pending open-file check. Completed work stays in effect. An open file, denied access, an inconclusive result or a timeout keeps the affected item in place. After a 25-second timeout TidyBeacon skips further open-file checks and their associated moves in that confirmation. Related model and lock folders share a probe. A new operation never relies on an earlier idle result. Another process can still open a file after the check.

In **Activity → Retry Skipped Items**, choose one item or a group. Each row explains the last check. When TidyBeacon can verify an app holding a file open, it names the app for that operation only. You decide whether to close it. Eligible groups include Advanced Cleanup, AI Storage, Mail Downloads, leftovers, app data, Put Back and supported Smart Scan tasks. A browser reopening, a new Xcode build, an unfinished transfer or a temporary Trash error can also leave a reminder for a selected item. Initial scan omissions stay in Scan Coverage. Close the app using the files or wait for a quieter Mac. TidyBeacon compares the original skipped selection with current ownership, eligibility, file identities and exclusions. Changed or unavailable items drop out. Check the new list and confirm again. Applicable open-file checks run again at confirmation. Completed moves are never replayed.

For a single skipped file or supported tool item, **Review** can offer **Quit and Move to Trash**. Save your work and check the app path. Both review and quit approval start unchecked. TidyBeacon rechecks the original selection and sole holder, then asks the same signed, eligible foreground app to quit normally. Local signatures identify the installed build and do not establish publisher trust. Groups, active builds, app management and Put Back never request this quit. Close other holders manually. Protected apps, changed signatures, multiple instances and ambiguous results cannot authorize a quit.

TidyBeacon waits up to ten seconds for an approved quit. If it can’t confirm the exit, it skips the retry. If the app quits later, reopen it yourself. Once a quit is confirmed, TidyBeacon attempts to reopen the same unchanged installation even if the move fails or you stop the retry. Reopening cannot guarantee recovery of windows or unsaved edits. A crash or interrupted session may require a manual relaunch. No quit approval is saved.

**Review** checks only the selected reminders. A direct retry requires the original file, parent and scan root to match. Exact copies also require the original retained file and fresh comparisons of contents and metadata. For a changed regular file, **Rescan Paths** checks those locations again and opens a partial inventory with nothing selected. Use **Open** to return to the original tool, including for a new duplicate comparison. Changing a Smart Scan folder or an exclusion can make an item ineligible. Similar images, cloud actions, Space Explorer, Docker pruning, quarantine and permanent deletion keep their separate reviews.

After an uninstall, retrying related files requires the original app to remain in Trash. A verified signed app can support recovery of eligible related items after you put that app back. Check the recovery label before confirming. Permanent deletion requires a separate Trash review. Quarantine stays separate. Up to 500 skipped items survive unrelated cleanups and relaunches for seven days. Dismiss an item or a group to remove the reminder. This keeps the original history entry. Successful actions retire matching reminders. Skipped items contribute no recovered bytes and their unsuccessful records remain visible in Activity.

### What Activity saves

Starting with 0.11.0, TidyBeacon saves the most recent 10,000 results for up to 30 days in `~/Library/Application Support/DiskCove/Activity.json`. Entries expire on launch and when recording new activity. A larger batch shows all its results until the next operation or quit. Earlier versions kept receipts only in memory.

The local, owner-only file can include action names, dates, paths, sizes, app identifiers, permission categories, update versions, outcomes and file identity metadata. Retry entries include a reason, identity checks and a link to the failed result. They expire on launch or when recording activity and are unavailable after seven days. No approval, open-file verdict, process ID or blocking app name is saved for reuse. Detailed errors remain in memory for the session. The history contains no file contents. **Clear History** removes the records and Put Back options after confirmation and leaves files in place.

Before each supported, recoverable move to Trash, TidyBeacon saves the original path and identity metadata to the private local log `Cleanup.jsonl`. It syncs this record before proceeding. The log stores completed results as the batch progresses and is removed after Activity saves. A failed write or the 16 MiB log limit can stop a large batch early.

After an interruption, open **Activity**. If the last result was never saved, TidyBeacon checks the original and home Trash. A unique verified match can recover its receipt even if Finder changed the name. If the original is still there, no receipt is created. If access, identity, ownership, contents, the Ignore List or destination conflicts prevent verification, review the original location and Trash in Finder before dismissing the notice. A missing or unverifiable Trash location can leave the move uncertain.

Nothing moves automatically. Use **Review in Recovery Center** to check a recovered receipt and confirm a restore separately. Use Review Remaining for untouched selections or rescan in the original tool. This recovery covers eligible files, folders and apps. It cannot undo permanent deletion, update replacements or actions without recovery support.

Batch progress includes a time estimate when enough items have finished. Individual tasks can take very different amounts of time. Check Finder if an operation was interrupted, a save failed, or a receipt is missing. Activity warns when it cannot read or save the archive. Unsupported folders, unverified app removals, Docker prunes, cloud download removal and changes to system settings have no TidyBeacon Put Back action. Emptying Trash also removes the ability to restore those files.

## Ignore List

Choose **Add Files or Folders** to protect paths inside your home folder or app bundles in Applications. You can also ignore a result or its parent folder from a review. Ignored paths stay in local app preferences, match without regard to capitalization and cover descendants. A file moved or renamed elsewhere needs a new rule. A replacement at the same path stays protected.

Rules apply to cleanup in Smart Scan, Advanced Cleanup, file scans, browser caches, Mail Downloads, Trash Review, Put Back, iCloud download removal, AI models, Xcode, Leftovers and App Manager. An ignored child protects its entire folder from a whole-folder move. App Manager still shows protected apps with a restriction. Ignoring an app bundle does not automatically protect separate files in your Library. Add rules for those paths too. App updates, integrity and privacy checks, startup changes and Docker operations run separately.

Changing the list invalidates affected reviews and can clear selections, including groups that lose their retained copy. **Stop Ignoring** removes just that rule. Rescan to see eligible items again. A rule on a parent folder still applies until you remove it.

## Network activity

TidyBeacon samples the preferred available Wi-Fi or Ethernet adapter every two seconds using macOS interface counters. The charts show traffic in bytes per second, including local transfers. VPN traffic can appear on the physical adapter. TidyBeacon counts one adapter at a time to avoid double counting. It sends no speed-test traffic and collects no packet contents, destinations or browsing history.

The network path status comes from macOS. A connected path does not guarantee internet access. Pauses, unsupported adapters, adapter switches and counter resets can leave gaps. Session totals include measured intervals only and reset when TidyBeacon quits.

## Cloud Cleanup

**Scan Cloud Storage** looks for iCloud Drive and recognized Google Drive, Dropbox and OneDrive folders in `~/Library/CloudStorage`. **Choose Folder** narrows the scan to one subtree. The **Account** picker separates each recognized sync root, including multiple accounts with the same provider. Empty or fully ignored contents contribute zero measured bytes. Custom locations outside these roots are excluded. macOS may request access. The initial scan reads metadata. TidyBeacon never asks for your cloud account credentials.

Select a provider to compare **local** allocated bytes with **total** logical file sizes in this scan. Shared blocks, missing permissions and online-only folders can make these differ from actual savings or provider quota. Space Explorer also groups recognized cloud paths. Filter for local files of at least 100 MB, files last modified 90 or more days ago, or possible copies. **Possible local copies** share a name and logical size. Their contents can differ. **Online-only suggestions** highlights complete, large or old local files to review for offline access. Check upload and sync status with the provider first.

**Compare Copies** rescans the current scope and clears the selection. Choose **Compare Cloud Files** or **Include Local Folder** to add an ordinary folder in your home directory. This reads eligible local contents, even when names differ. A matching SHA-256 digest is followed by a byte comparison. **Verified copies** groups include at least one cloud file. They describe the moment of comparison. Tags, permissions and later edits may differ. This scan leaves ordinary local files and third-party cloud files read-only.

TidyBeacon blocks materialization of online-only files on the comparison thread. If macOS cannot apply that restriction, comparison stops. The scan skips placeholders, incomplete downloads, protected iCloud items and ineligible paths. Selecting a provider, account or filter changes the visible list only. No copy is selected automatically.

For [Google Drive](https://support.google.com/drive/answer/12178485), [Dropbox](https://help.dropbox.com/sync/make-files-online-only) and [OneDrive](https://support.microsoft.com/en-us/onedrive/save-disk-space-with-onedrive-files-on-demand-for-mac), reveal the file in Finder. Check that sync is complete and use the provider’s online-only control if available. Deleting a synced file can delete it everywhere. TidyBeacon has no removal action for these providers.

### iCloud Drive

Only current, fully uploaded, unshared files that macOS marks as purgeable can be selected. TidyBeacon skips protected folders, known pin markers, links, repositories, packages and hidden items. Finder’s **Keep Downloaded** status may not always be visible to other apps. Leave anything you need offline unchecked. Use the magnifying glass to inspect a file in Finder.

After you select files, **Review Downloads** shows the paths. **Remove Downloads** rechecks the file and its sync status, asks macOS to [remove the local copy](https://developer.apple.com/documentation/foundation/filemanager/evictubiquitousitem(at:)) and checks for a cloud-only result. No file goes to Trash. If the result is unconfirmed, check Finder before retrying. To [download a file again](https://support.apple.com/guide/mac-help/mchl1a02d711/mac), open it in Finder with an internet connection. TidyBeacon never requests deletion of a cloud original.

## Browser Privacy

TidyBeacon recognizes standard Chrome, Chromium, Brave, Edge, Vivaldi and Firefox profile caches in `~/Library/Caches`. Quit the browser and rescan to include its profiles. Select only the caches you want to rebuild. After confirmation, TidyBeacon rechecks each cache folder and the browser’s running state before moving it to Trash. The first page load after cleanup may be slower. Quick Cleanup excludes these browser roots to avoid removing fragments of an indexed cache.

**Browser Data → Measure Storage** checks allocated sizes of known website stores, cookies, history and download lists on request. Coverage varies by browser and profile. Some files combine data such as Firefox history and bookmarks. TidyBeacon reads metadata without querying the databases or collecting visited URLs. Use the browser’s own controls for removal, including [Safari’s website data settings](https://support.apple.com/guide/safari/manage-cookies-sfri11471/mac). Clearing cookies may sign you out. Removing synced history can affect other devices.

### Browser Care for Chrome

Choose **Browser Privacy → Browser Care → Show Extension in Finder**. Copy the BrowserExtension folder to a permanent location outside the app. In the intended profile, open `chrome://extensions`, enable Developer mode and use **Load unpacked** on your copy. The source archive also includes this folder.

Choose **TidyBeacon Privacy → Browser Care → Allow tab access**. You can search titles and URLs across regular windows in this profile, review exact duplicate web addresses or find background tabs inactive for 24 hours or longer on Chrome 121+. Save drafts before pausing selected pages. They stay open and reload on return. Active, pinned, audible, loading and other protected tabs are skipped. Tab metadata stays in the popup. Revoke permission with **Remove tab access**.

The optional [TidyBeacon Privacy extension](BrowserExtension/README.md) runs separately in a regular desktop Chrome profile. Choose a time range, review the requested categories and acknowledge permanent deletion before clearing anything. Site exclusions apply to cache and cookies. Browsing and download history affect all sites in the selected range. Downloaded files stay on disk. Installing TidyBeacon never installs the extension.

**Recent Items → Check Spotlight** reviews available last-use dates for visible top-level Documents files or supported applications within 1, 7 or 30 days. These dates can be missing and differ from Apple menu → Recent Items. Use that menu to clear system shortcuts. TidyBeacon keeps no history of this review.

## AI Storage

Each selection covers a whole model folder, including its revisions and weight variants. TidyBeacon recognizes linked [Hugging Face cache](https://huggingface.co/docs/hub/en/local-cache) snapshots under `~/.cache/huggingface/hub/models--*` and folders ending in `-GGUF` under `~/.lmstudio/models/{lmstudio-community,bartowski,TheBloke}` containing only unsplit GGUF files. Custom locations, incomplete layouts and mixed folders are excluded. The shared [Ollama](https://docs.ollama.com/faq) store at `~/.ollama/models` is read-only in TidyBeacon.

Stop downloads, local servers and training, quit LM Studio and rescan. [Imported models](https://lmstudio.ai/docs/app/advanced/import-model) can look like downloads. Keep a backup of any unique weights. Review paths before confirming. TidyBeacon rechecks the folder, checks for visible open files and skips busy or changed models. A process can still start after these checks. Use Finder’s **Put Back** before emptying Trash if you need to restore a model.

**Compare Models** compares the model family and lengths of weight files. TidyBeacon also flags matching Hugging Face weight identifiers and sizes across model folders, including formats such as TFLite, GGML and MessagePack. A match can be a single shared component. Possible copies may have different contents. TidyBeacon never preselects a model based on this comparison. Only recognized Ollama manifests with matching local weight sizes are included. Multiple tags can share one blob.

**AI Assistants** recognizes generated caches for Codex, Claude, Cursor and Gemini. Close the app first. Only known layouts unchanged for 30 days qualify for Trash. Logs and temporary folders can contain conversation history and are for inspection only.

## Malware Scan

### Monitoring coverage

Open **Protection → Malware Scan → Monitoring coverage** to see the last completed check, the next expected check while open and any access, event or scanner problems for each enabled location. **Rescan** checks eligible older files too. Monitoring settings, folder identity, the Ignore List and scan limits still apply. It does not move files or advance the watch checkpoint. **Recheck** compares app signatures and helpers separately. An integrity check cannot determine whether a file contains malware.

**Recent checks on this Mac** shows up to 12 results each from TidyBeacon and the optional helper within 31 days. Diagnostics retain scope identifiers, dates, counts and status without paths, filenames or threat names. **Clear Diagnostics** leaves alerts, schedules, Protection History, signatures, comparison data and quarantine intact.

### Protection after quit

**Protection → Malware Scan → Enable Helper** is off by default. Review the scope and choose **Allow Helper** to register the bundled per-user [background item](https://developer.apple.com/documentation/servicemanagement/smappservice/agent%28plistname%3A%29). This is independent of opening the app at login. macOS may require approval in Login Items. Use **Refresh Status** to check registration. If macOS has no service record yet, a verified bundle can still offer the initial request. Checks stay off if registration fails or remains unknown. **Pause Helper** keeps registration and stops checks. **Disable Helper** switches off checks and requests removal of the registration. If either part fails, review the status before quitting.

The app upgrades older helper records under a writer lock, keeping alert acknowledgements, snoozes and existing consent. Older builds cannot write or read the upgraded record. If the last report is incompatible or remains missing after 30 minutes awake and signed in with TidyBeacon closed, check Login Items and review **Protection after quit**. Choose **Repair Registration** from the current copy and confirm to pause checks and request a replacement registration. Repair retains compatible alerts, checkpoints and history. It ends the current monitoring interval. When macOS approves immediately, a previously enabled helper can resume. If approval is pending or repair fails, check Login Items and resume explicitly. Wait for a fresh compatible report before relying on coverage. **Disable Helper** resets checkpoints, saved drops and after-quit delivery. Registration always requires your approval.

While you are signed in and the main app is closed, macOS can start one pass about every 15 minutes. Sleep, permissions and system load can delay checks. The helper samples free space and thermal warnings. If enabled separately, it checks app integrity daily against the app’s saved comparison, watches selected locations for changes and runs due Quick Scans. Integrity changes alone cannot identify malware. Malware checks need an existing ClamAV installation and current signatures. The helper never launches apps, removes files or quarantines anything.

**Refresh signatures after quit** is off by default. With an approved helper, a scheduled Quick Scan or an enabled watch, and an existing ClamAV installation including freshclam, choose **Allow Signature Updates** to let the helper contact ClamAV while TidyBeacon is closed. This is separate from automatic updates while open. The two schedules share attempt times. A helper check can refresh roughly every 12 hours, with retry delays of 1, 2, 4, 8 and then 12 hours after failures. Only one scan or update can use the engine at a time. Pausing the helper suspends updates. Turning the option off or disabling the helper revokes permission.

Check **Protection after quit** for a warning in the final day before the seven-day freshness limit. Missing, unreadable or expired signatures block malware checks. A successful refresh lets the helper resume overdue work from the last reliable checkpoint. It cannot establish whether a file appeared and disappeared between checks. Network failures, interrupted passes, permissions and missing tools can leave gaps. Use **Monitoring coverage** for details and recheck the affected locations.

The helper yields when TidyBeacon opens. A pass requests cancellation after ten minutes. Review the last attempt, incomplete coverage and outstanding alerts here when you reopen the app. The helper stores consent, checkpoints, counts and dates in the private local file `BackgroundProtection.json` without file paths or threat names. It stays silent unless you enable delivery separately in Alert Inbox. The menu bar shows the latest coverage count and opens Malware Scan. Up to 12 recent alert records retain scope fingerprints and review status locally. In **Helper alerts**, **Review Now** checks eligible files of all ages within the still-enabled location. Choose **Continue** for remaining manual batches. A confirmed finding requires a fresh detection. Resolution requires a complete, reliable, nonempty recheck with matching location and exclusion rules and no findings across batches. Missing access, empty checks and changed coverage cannot establish resolution. Earlier alerts without location information need manual review. **Review Integrity** opens the separate signature check.

**Acknowledge Helper Alerts** dismisses outstanding alerts without marking a location clean. It never moves files. Existing protection history, quarantine and the main app’s own checks remain separate.

### Set up ClamAV

1. Go to **Protection → Malware Scan**. Choose **Get ClamAV** and install the [macOS package](https://www.clamav.net/downloads), or run `brew install clamav`. Choose **Check Again** to detect `clamscan` and `freshclam` in the standard ClamAV and Homebrew locations.
2. Open **Protection → Malware Scan → Update Signatures**. This contacts ClamAV’s database service and stores definitions in `~/Library/Application Support/DiskCove/Definitions`. Refresh manually or enable automatic updates every 12 hours while TidyBeacon is running. Failed updates retry after 1, 2, 4, 8 and then 12 hours when automation is enabled. Missing, unreadable or stale definitions prevent a scan. Files stay on this Mac.
3. Choose **Run Self-Test** to scan one harmless temporary text file. This checks whether the engine returns a clean result for that exact file. It cannot measure detection effectiveness. Open **Health Settings** to check alert preferences.
4. Choose **Quick Scan** for Downloads and your LaunchAgents, **Full Home Scan** for visible files in your home folder plus LaunchAgents, or **Choose File or Folder** for a selection within your home folder. The separate **Scan Options** toggle adds Quick Scan to manual Smart Scan.
5. Optionally schedule daily, weekly or 30-day Quick Scans, watch completed files directly in Downloads or check new and updated apps in `/Applications` and `~/Applications`, including vendor folders. File events trigger a check after a short settling delay. A change inside an existing bundle can trigger a fresh scan of that app. Each item must still pass the scanner’s eligibility checks.
6. Turn on **Open TidyBeacon at login** to resume checks after signing in. If macOS requests approval, choose **Open Login Items**. Enable notifications in **System Monitor → Health** for alerts. The menu bar shows the current status and opens Malware Scan.

Setup distinguishes missing tools, inaccessible folders, invalid database headers and stale signatures. Choose **Retry Update** after correcting a refresh failure. **Retry Background Checks** reconnects enabled watches and checks for pending work. A recorded gap stays visible until a complete catch-up. For a manual scan, use **Pause Scan** to stop between results. Completed batches survive an interruption.

### Resume a manual scan

Open **Protection → Malware Scan** and choose **Resume Scan**, or reselect the same file or folder for a custom scan. Manual Quick, Full Home and custom scans continue in batches of up to 25,000 entries or 4,096 files, with a target of 1 GiB of input per batch. The last file can take a batch over that target. Progress counts checked, skipped and flagged items across completed batches. The current batch repeats after an interruption. If no batch finished, use **Retry** or **Choose Again** to start over.

One local checkpoint holds counts, positions of flagged items and metadata fingerprints, without filenames, paths or threat names. It expires 24 hours after the scan started. A checkpoint can hold up to 4,096 flagged positions and 64 KiB. Resuming checks the location, previous entries, exclusions, scanner and definitions. Earlier findings need another scan before review. Confirm any eligible quarantine separately. If the selection or previously checked data changed, choose **Discard Progress…** and start a new scan. Discarding never removes files, clears findings or changes quarantine.

### Folder monitoring

**Include Downloads subfolders** is a separate opt-in. Existing direct Downloads watches keep their original scope. **Add Folder** accepts up to five non-overlapping local folders in your home. Choose folders outside Downloads, Applications, Library, cloud storage, repositories, hidden locations and ignored paths. New and changed files in selected folders and their subfolders are alert-only. **Stop Watching** forgets the location without changing its contents. Replacing a selected folder at the same path requires a new selection.

TidyBeacon saves selected folder paths, directory identities and scan checkpoints locally. It checks for missed changes on relaunch and wake. While idle, it checks file dates about once a minute for Downloads and apps and every 15 minutes for extra folders. Application checks include bundle dates, `Contents/Info.plist` and immediate files in `Contents/MacOS`. Reduced event coverage can miss changes inside app bundles. Folder scans reconcile missed events within their normal limits. Watch status shows queued work, check totals and retry information. An unfinished download is skipped until complete. Repeated alerts for unchanged detections are suppressed during the session.

Downloads and each additional folder have separate progress. A batch can visit up to 25,000 new entries and check up to 4,096 files or 1 GiB of input. Individual files still have a 100 MiB limit. **More batches to check** means coverage is partial. Scheduled checks continue while idle. The app and optional helper save independent progress between passes. An interruption can repeat work from the last saved batch. For a manual **Rescan**, choose **Continue** for each further batch in the same session.

Saved positions use directory identities, fingerprints and counts, without names or paths. The app keeps its positions in local preferences. Resuming reopens the active directories and verifies their entries up to the saved position. Changes to the directory, scope or Ignore List can cause a restart. Very deep or wide trees (over 96 active directory levels or a million names to recheck), frequent changes or access problems can prevent completion. Review the location status and choose a smaller folder if needed. A failed or unreliable check does not advance the completed coverage date. Quick Scan, Applications and other manual scans have separate limits. Signatures older than seven days block scanning.

Open a threat notification to review Malware Scan. Only eligible direct downloads can be quarantined manually. No background check moves or restores files. Scans can finish after a file has already been opened.

**Protection History** keeps the last 60 scan summaries, signature updates and quarantine or restore actions locally without file names or paths. Clearing the history preserves the separate quarantine receipts, files and schedule.

A scan can miss threats. TidyBeacon does not continuously intercept opened files or scan the whole system. Home scans check eligible files you own on the local home volume. The separate app check can also read system-owned files inside eligible bundles on that volume. App findings are review-only. Exclusions include ignored and hidden paths, other Library data, recognized cloud folders, common credential files, links, placeholders, unfinished downloads and files over 100 MiB. Single-pass checks outside manual scans and watched-folder batches stop at 100,000 files or 250,000 entries. Each engine run is limited to 16 MB of input paths and one hour. Encrypted and over-limit archive alerts count as skipped. Review the coverage and date of each result.

**Quarantine** requires confirmation for each unchanged, eligible file directly inside Downloads. Other findings are review-only. TidyBeacon moves the file to a private folder in its Application Support directory, removes execute permissions and keeps a local receipt with the original name, signature and file identity. **Restore** checks the file and original folder identity and never overwrites a name. Restored files stay owner-only and may still be dangerous. Check any interrupted move before retrying. Ordinary findings stay in memory for this session.

## App Integrity

Choose **Check Signatures** to run an offline macOS signature check on third-party apps in `/Applications`, `~/Applications` and one level of local vendor folders. Large apps may take time. Cancellation takes effect between app checks. **Needs review** includes unsigned apps, ad hoc builds, unverified signers, invalid signatures and checks macOS couldn’t finish. Expand a result to see the reason and path.

**Verified** means the signature passed validation, matched the bundle identifier and chained to an Apple certificate. This check cannot establish notarization or detect malware. A local build may have an ad hoc signature. An interrupted update can also leave a broken signature. Check again after updates finish and confirm unexpected results with the publisher. TidyBeacon never launches, repairs or removes apps during this check.

**Monitor app integrity** is a separate opt-in. It works without ClamAV. The initial check records a local comparison and flags invalid signatures. While TidyBeacon runs, file events queue affected apps for the next idle check, normally within a minute. The monitor revisits the inventory and eligible background components every 15 minutes and performs full signature checks on launch and daily. Use **Refresh Monitor** to request a full pass. Some checks may wait for other work. Missing permissions, updates in progress or unavailable events can limit coverage.

**History** shows newly observed apps, app identifier and signer changes, signature status changes and new or changed associated helpers. Updates and moves can explain a change. Review unexpected findings with the publisher. This is a read-only integrity check. It cannot identify malware or prevent an app from opening. Optional alerts use Health notification settings. Monitoring never launches, quarantines or removes an app.

Comparison fingerprints, bundle and signing information, and the last 60 notices including app names and helper labels are kept in local preferences. Turning monitoring off keeps the history. **Forget History** asks for confirmation, stops monitoring and clears its comparison and notices. Your separate Background Items baseline stays in place.

## App Privacy

Search the same Applications folders for reasons developers give for requesting access, across 17 categories. The main `Info.plist` can omit access requests. Open **Privacy & Security** in System Settings to see your actual decisions. Location and Local Network are managed there.

For an eligible app, quit it, rescan and choose **Reset Permission**. Check the category, bundle ID and path. TidyBeacon rechecks the installation and registration, then asks [Apple’s tccutil](https://developer.apple.com/documentation/xcode/resetting-access-to-protected-resources-in-macos) to forget the current account’s decision for that app and category. Copies with the same bundle ID can share a decision. Activity reports whether macOS accepted the request. The app may ask again, and you can change your choice in System Settings. TidyBeacon never grants access or reads the privacy database.

## Background Items

Open **Background Items** directly or use **Review Background Items** in an app profile to filter by owner. Search by app, label or program. Review embedded login helpers, XPC services, extensions and launch items alongside system and user startup entries. **Observed running** shows CPU and memory samples only for uniquely matched executables in your account. Missing readings can also mean the process is idle, recently launched or could not be identified. **Missing programs** flags possible leftovers for investigation. An unmounted volume can make a valid program look missing.

TidyBeacon inspects `~/Library/LaunchAgents`, `/Library/LaunchAgents` and `/Library/LaunchDaemons`. **Enabled** describes the launch configuration. A helper may still be idle or subject to other background permissions. Use [Login Items in Settings](https://support.apple.com/guide/mac-help/mtusr003/mac) to review apps that open at login and background permissions.

**Review Coverage** separates launch gaps, incomplete app checks, protected apps and empty placeholders. App Manager and Background Items show recognized macOS aliases and verified iPhone or iPad wrappers as read-only. TidyBeacon checks the exact root-owned alias destination without opening it. It uses the mobile app’s local identifier to protect shared data. These protected entries stay out of app removal, reset, background edits and update targets. Inspect the reason for each gap, review Login Items in System Settings or retry the scan. A stable, trusted empty property list has no launch label and stays read-only. An unreadable or malformed agent can conceal a conflicting label, so changes stay locked until the agent inventory can be verified.

Choose **Save Baseline** after a complete review. With complete launch coverage and gaps in app coverage, **Save Verified Baseline** includes launch records and the apps that could be verified. **Save Launch Baseline** remains available when only the launch records can be saved. Partial scans cannot replace a complete comparison or drop previously verified apps from a partial one. Only comparable app components count as new or changed. **First verified** identifies newly readable components or components whose app identity can’t be matched to the saved comparison. Older snapshots lack per-app verification, so review them again for full comparisons. TidyBeacon remembers the date and local fingerprints of the startup paths, labels, executable paths and embedded components for the full scan, including filtered results. After a rescan, **Only new or changed** highlights differences in labels, targets, launch arguments, schedules and verifiable executable metadata. Fingerprints of arguments and triggers stay local. The comparison stores neither raw arguments nor environment values. An in-place change that preserves all checked file metadata may go undetected. Grouping uses the app path when available. Descriptions use labels and cannot verify a publisher. **Mark All Reviewed** replaces the comparison. **Forget** removes it without changing startup settings.

**Monitor launch jobs** is off by default. Choose **Allow Monitoring** to compare launch agents and daemons, including standalone services with no recognized app, about every 15 minutes while TidyBeacon is open and idle. Use **Check Now** for a fresh comparison. Coverage is limited to the three launch folders above, at most 2,000 jobs, and readable property lists up to 1 MiB. Unverified executable metadata is reported separately. App Integrity, ClamAV and checks after quit have separate controls. For checks while TidyBeacon is closed, an enabled and approved helper also needs **Malware Scan → Protection after quit → Check launch jobs after quit** and your confirmation. Sleep, system load and permissions may delay or limit these checks.

**Review Alert** summarizes the most recent change or gap. With Alert Inbox enabled, choose **Review Background Items…** to open a fresh inventory. The monitor keeps local fingerprints and counts. No launch arguments or commands are shown in notifications. First verified means the earlier check lacked comparable evidence. Incomplete inventories keep the last reliable comparison. A change alone cannot establish malware or identify a publisher. TidyBeacon never disables, removes or quarantines a job automatically. **Stop and Forget** clears the automatic comparison separately from the manual baseline and general inbox history.

**Editable agents** shows eligible user agents. Review the executable and property list before choosing **Disable…** or **Enable…**. The change is limited to the current account’s launch setting. It persists across reboots and leaves the original property list and running processes alone. To reverse a change, reopen Background Items and choose the opposite action. Disabling a helper may interfere with backups, updates or syncing.

Shared services, protected labels, ambiguous or unverified items and managed Macs are read-only. TidyBeacon checks enrollment locally, rechecks the file, program and launch settings before changes, and verifies the result afterward. If verification fails, rescan before retrying.

## Updating TidyBeacon

Open **TidyBeacon → Check for TidyBeacon Updates** or **App Updates → TidyBeacon**. Local builds have no configured release channel and send no self-update requests. Build the next version from trusted source and open it to upgrade.

Expand **Recent launches** here to review up to 18 local entries with times, build numbers and progress through dashboard startup. **Clear Launch History** removes these entries independently of Activity.

A configured distribution build offers manual checks and optional daily checks while running. Review release notes and confirm before replacement. Installation needs a writable, user-owned TidyBeacon.app directly in Applications or ~/Applications and a private recovery folder on the same volume. TidyBeacon verifies the signed release, download, system compatibility, both architectures, bundle identity, Developer ID team and Gatekeeper assessment before exchanging the bundles. **Install and Reopen** and **Restore and Reopen** require confirmation. Unsaved selections close during restart. A temporary process from the displaced, verified bundle checks the saved identities before the current app quits. It waits for the old session to end and starts the exact replacement. No service or login item is installed.

A failed post-install check attempts to reverse the exchange if both copies still match. **Restore** rechecks the most recent saved copy and asks before exchanging it back. **Show Backups** opens the retained copies under `~/Library/Application Support/DiskCove/Updates`. Older copies can use disk space. Rollback changes the app, leaving your saved data in place.

Startup confirmation requires a response from the expected build when its dashboard opens and the session lock is held. A failed start or abnormal early exit can trigger one verified return to the previous copy. A failed manual restore never automatically switches back to the newer build. If another session owns the lock, the app is slow or verification is inconclusive, TidyBeacon leaves both copies in place. It does not force quit the process. An interrupted exchange can be reconciled when you next open the installed copy. Check **Update History** for the last 12 events. If a restart cannot be arranged or the next build cannot open after an interruption, manual recovery may be necessary. Check the saved copies in Finder before changing anything.

For maintainers, the distribution app must embed the HTTPS URL `TBUpdateFeed`, base64 Ed25519 public key `TBUpdateKey` and Developer ID team `TBUpdateTeam` before signing. The next app must retain all three. The [release verifier](Sources/CoveCore/BeaconRelease.swift) expects a JSON envelope of at most 64 KiB with base64 `payload` and `signature` fields. Sign the exact payload bytes. The [fixture tests](Tests/CoveCoreTests/BeaconReleaseTests.swift) show the JSON fields and generate temporary keys in memory. Use a same-host HTTPS ZIP of at most 128 MiB with no redirects, exact byte count and lowercase SHA-256. The release must expire within 30 days and increase both the three-part version and the build number. Keep private keys outside the project.

## App Updates

**Check for Updates** downloads the full [Homebrew cask catalog](https://formulae.brew.sh/docs/api/) over HTTPS. TidyBeacon compares versions locally, including apps one level inside vendor folders. The request sends no app names or bundle IDs. Smart Scan can check this catalog if you enable online updates in **Scan Options**. Background scans never request it.

A catalog match requires the app filename and bundle identifier to agree with a single listing. TidyBeacon compares numeric release versions. Catalog versions are advisory and can differ by platform, release channel or rollout. **Not compared** means there wasn't a reliable match. Use the app's own updater, the publisher or **App Store Updates** to confirm and install those releases.

**Online version checks** in Assistant or App Updates starts off. Select daily, weekly or every 30 days to check the public catalog while TidyBeacon is open. Under **Sources & Coverage**, opt into **Publishers** and **Mac App Store** individually. The publisher requests can reveal which supported apps you have. Apple receives up to 96 eligible app identifiers per check. To cover larger libraries, enable **Rotate through all eligible purchases** separately. Scheduled checks then advance through up to 96 identifiers at a time. A failed page gets one retry before advancing. The saved position is a number. Installing or removing apps can shift the order. Manual choices never enable scheduled requests. Turning the schedule off forgets its additional source choices.

Each source shows its own coverage and next check. Failed requests retry once after an hour. A missing listing or a request cap alone does not trigger a retry. Earlier comparisons can appear with their original times when a different source is retried. Open **Review Latest Check** to switch from a review in progress. A scheduled check never runs brew or installs anything. To install an eligible release, run a fresh manual check with its source enabled and review the update. With Alert Inbox enabled, available updates or failed checks appear as a local summary. The optional after-quit helper never performs online version checks or sends these alerts.

Open **Coverage** for a breakdown of the visible report before filtering or searching. It separates eligible publisher ZIPs, signed disk images and Homebrew updates from manual updates, incompatible releases, inconclusive checks and comparisons that found no newer version. Hidden rows and inaccessible entries stay outside these totals. App discovery lists read-only, protected, excluded and skipped entries separately. An inspection-only copy can match the downloaded catalog. It never becomes an installation target or expands requests to the App Store or individual publishers.

Open an app’s details to see the source, installed version, release notes and known compatibility requirements. When you open the publisher or App Store from an update, TidyBeacon rechecks the original installation locally when you return and every 15 seconds for up to ten minutes. Only a matching bundle ID at the same path qualifies. **Recheck Installed Version** refreshes that row immediately. If a manual installation changed the path, use **Check Again**.

Use the **•••** menu to skip that release, get a reminder tomorrow or in a week, or ignore all updates for the bundle ID. A different release can appear immediately. Decisions are saved locally. Due reminders appear in App Updates while TidyBeacon runs. Notifications follow the Health setting. **Hidden** lets you reverse these choices. File cleanup exclusions are separate.

Open **Sources** to opt into extra checks for manual App Updates and manual Smart Scans with online updates enabled. Turn on **Remember my choices on this Mac** to retain those settings across launches. Turning it off forgets saved choices. Scheduled lookups have their own opt-ins under **Sources & Coverage**. When the built-in publisher list changes, review it and opt back in separately for manual and scheduled publisher requests.

- **Mac App Store** sends up to 96 distinct bundle identifiers for receipt-bearing apps to Apple using your Mac’s region. Listings can differ from your account. In a manual report, use **Continue Checking** for the next 96 or **Retry Failed** for unsuccessful requests. Check the status and time on each row. A missing listing is different from a failed request. Start a fresh check after changing sources or region or installing new apps.
- **Supported publishers and Sparkle feeds** requests release information for installed copies of Firefox, Google Chrome, Visual Studio Code, Rectangle, IINA, iTerm2, AppCleaner, Sloth, Latest, Itsycal, KeyboardCleanTool, CodexBar, Ice, Transmission, VLC, Cyberduck, Stats, MonitorControl, HandBrake, OBS, RepoBar and Trimmy. Requests to publishers or GitHub can reveal which apps you have. TidyBeacon uses built-in endpoints and ignores arbitrary feeds declared by installed apps.
- **Check macOS** runs Apple’s `softwareupdate --list` separately on request. Review and install Apple updates in System Settings. A failed check or an unexpected response leaves availability unknown.

If you use Homebrew, enable **Check Homebrew for in-app updates** under Sources. Manual checks here and manual Smart Scans with online updates enabled run the [Homebrew CLI](https://docs.brew.sh/Manpage), which can request package metadata online. Only simple, checksum-backed app bundles from the official cask repository with matching installed records qualify. TidyBeacon checks supported minimum macOS and processor requirements at review and again at installation. Unsupported requirements, pinned versions, self-updating apps, complex packages, ambiguous matches and third-party packages are excluded. The public catalog alone cannot authorize installation.

Save work before updating. Choose **Review Update**, **Update Selected** or **Update All Eligible**. A search or filter limits the batch to matching rows. Verify the sources, versions and paths before confirming **Install Updates**. TidyBeacon processes one app at a time and shows each result. It skips running apps by default. When offered, **Quit and Update** asks the marked apps to quit normally. Only the exact running copies reviewed can receive this request. If an app stays open, TidyBeacon skips it.

- Homebrew updates recheck package identity, checksum metadata, installed files and running state. Homebrew resolves the final package at installation time. TidyBeacon verifies the resulting receipt and app version before reporting success.
- Direct publisher installation supports eligible, user-owned stable copies of iTerm2 (`iTerm.app`), AppCleaner, Sloth, Latest, Itsycal, KeyboardCleanTool, CodexBar, Ice, Rectangle, IINA, MonitorControl, RepoBar and Trimmy (Apple silicon only for Trimmy). The app must be in `~/Applications` or directly in `/Applications` with the expected name. The latter requires a trusted system directory writable by the current account. TidyBeacon does not request administrator access. Shared, unverified and protected copies remain ineligible. TidyBeacon rechecks release metadata, verifies the archive against a pinned signing key, checks the processor architecture, macOS compatibility and developer signature, and requests a macOS Gatekeeper assessment before swapping the bundles. It checks the installed copy again and attempts to restore the previous copy if verification fails. On success the previous copy goes to Trash. CodexBar, Ice, RepoBar and Trimmy also require an increasing numeric build and the exact GitHub release ZIP with one HTTPS redirect to the expected repository’s GitHub asset path. Homebrew eligibility is checked separately.
- [Rectangle](https://rectangleapp.com/downloads/updates.xml), [IINA](https://www.iina.io/appcast.xml) and [MonitorControl](https://monitorcontrol.app/appcast2.xml) can use a signed disk image. All three require an increasing numeric build, an exact publisher download location and a full release with supported metadata. IINA uses the pinned direct mirror for its portal URL. TidyBeacon checks the archive length and Ed25519 signature before mounting it read-only in private staging. It copies only the expected app from one volume, ignores the Applications shortcut and Finder decoration, and runs no installer. The image must detach and the staged bundle must pass the same publisher, version, system, processor and Gatekeeper checks before the exchange. Changed layouts, unverified publishers and unsupported packages stay manual. If staging or ejection is uncertain, inspect the reported location before retrying.

If a direct replacement was interrupted, open **App Updates → Interrupted publisher update → Review…**. Quit the affected app before confirming. Nothing resumes automatically.

- Before extraction, TidyBeacon records the original app, intended version and private staging folder. For disk images it also records the sealed file before mounting and the verified volume before copying. **Eject Verified Volume** rechecks the mount and ejects only that volume. Review again to move the detached image to Trash. **Verify and Clear** removes only verified empty staging folders and the record.
- Once the staged app passes publisher checks, the same record tracks both copies through the exchange. Keep the installed copy or restore the previous one after an exchange. The unused verified app goes to Trash.
- Partial extractions, changed files, unknown contents and mounts without a complete identity require manual inspection. TidyBeacon leaves them untouched. It never searches for unrecorded folders by name.

Open **Guided** to group all visible manual updates by App Store, publisher and in-app instructions. Check the reason shown for each installation. Choose **Track** to remember a manual target locally. Opening a source never installs a package through TidyBeacon. Use **Check Tracked Versions** to check locally and restart the ten-minute checks. A manual target clears only after the same bundle identifier at the same path reaches the requested version or later, or when you stop tracking or forget it. A different release requires fresh review. A manual target never becomes an automatic installation.

**Stop After Current App** lets the active operation finish and skips the rest. A publisher failure or unconfirmed Homebrew install also stops the queue. Check **Activity → Updates** for each result, inspect any recovery paths and recheck installed versions before retrying. There is no automatic retry or general undo for updates.

App Updates saves remaining app paths, bundle IDs, sources and version pairs on this Mac. After a stop or restart, use **Recheck & Review** to check enabled sources again. Only matching eligible versions return for confirmation. Changed offers and hidden apps stay pending until resolved or forgotten. **Remaining updates → Forget Queue** clears the list without modifying any apps.

## Automated health checks

While TidyBeacon runs, Smart Care and the menu bar flag low space, sustained CPU load, serious or critical thermal state, and memory pressure events reported by macOS. Click the health status to see guidance. TidyBeacon takes no automatic cleanup or process actions.

**Mac Health** ranks current issues across Smart Care and the menu bar, with urgent drive, malware and thermal warnings first. Open **Health** for evidence and the relevant review. The summary uses existing readings and scan results. It distinguishes limited, unavailable and expired evidence from a check that completed without alerts. Optional checks that are off or have never run do not lower your standing.

Live readings expire in 10–45 seconds depending on the source. Device conditions and scan results expire after 24 hours. A confirmed improvement can appear for 15 minutes in the current session when comparable readings show that an alert cleared. It does not establish what caused the change.

Free space is refreshed about every 20 seconds. The default warning is below 20 GB and clears at 22 GB. Choose **Free space target** under **System Monitor → Health** to use decimal GB or binary GiB. Existing GB settings keep their value. A 60 GiB reserve means 64,424,509,440 bytes. This target warns you without setting space aside. CPU must stay at or above 90% for a minute. It clears at 80% or below. Sleep or a long gap interrupts that minute. **Listening** means no memory pressure event has been observed yet.

macOS notifications are off by default. Enable them under **System Monitor → Health**. Snooze for one hour or switch them off at any time. Each issue is announced once per continuous episode while running, and at most once an hour across launches. Settings and notification times stay on this Mac. Quitting stops these notifications and main-app checks until the next launch. The optional protection helper has separate controls.

### Alert Inbox

In **System Monitor → Alert Inbox**, turn on **Keep alerts on this Mac** to retain one summary per category. This is optional and does not enable monitoring or register a helper. Each summary contains its category, time, source and review state. File paths, app names and threat details stay out of the inbox. Choose a warning’s action to review current readings or run the relevant check. A signature change by itself cannot identify malware.

You can keep local alerts with macOS notifications off. Live rapid free-space loss and unusual growth use Storage history. CPU, memory and app incidents use readings while TidyBeacon is open. Automatic response checks require a separate opt-in and existing Accessibility permission. Two timeouts are a reason to investigate. They do not prove the app has stopped responding.

**Snooze 1 hr** pauses that category. **Acknowledge** dismisses the summary without resolving a protection finding. An escalation can reopen a warning once during the same episode. A new detection can require review again. An ended warning records when the condition was last checked and no longer observed. It cannot establish the cause. Turn off the inbox and confirm to clear its summaries and disable delivery after quit. Original findings, scan settings, ordinary health notifications and quarantine remain independent.

**Warn about rapid disk loss after quit** is off by default. With the helper approved, enable it separately for a local warning when free space falls at least 2 GiB at an average of 100 MB/min or more. The helper still checks the Health reserve, including 60 GiB. It compares two checks 10–30 minutes apart on the same volume with matching capacity and reserve. By default this warning keeps the latest comparison and a local volume fingerprint alongside the helper status. Missing readings, longer gaps or changed settings need a new baseline. Sleep or scheduler delays may hide short drops. There is no time-to-full prediction after quit. Use **Review Current Storage** if the original interval isn’t available.

**Keep seven days of background disk loss** in Alert Inbox is a separate opt-in. The next helper reading starts a fresh baseline. Up to 32 events include times, capacity, a local volume fingerprint, the reserve and free space before, at the lowest sample and at the latest check. TidyBeacon filters out expired events and prunes them on app or helper use. **Clear History** forgets those intervals without clearing other alerts. Disabling this history, the warning or the helper clears the intervals.

Open an alert’s **Investigate** action or **Saved drops**. TidyBeacon uses aligned folder measurements when available. Without matching coverage the amount left unexplained is unknown. A recent change is only a lead. VMs, managed disks, Codex runs and worktrees remain inspection-only. With a fresh reading on the same volume, **Plan Cleanup** can use the current reserve shortfall rounded up to whole MB. Space in Trash still counts as used.

Choose **Test Monitoring Coverage** to try one read-only measurement before enabling the helper. You can also test a smaller local folder within Downloads or Movies. Testing does not register a service, save a baseline or change the folders monitored after quit. For custom folders while the app is open, use **Storage → Add Folder**.

For each enabled folder, check the last attempt and most recent complete reading in the past seven days. Review any access or size limit, then test again. A successful test cannot fill in missing readings from a past alert or confirm that the helper can run unattended.

To investigate drops while the app is closed, turn on **Measure folders after quit** for up to three non-overlapping preset folders in Alert Inbox. This requires an approved helper, rapid-loss warnings and seven-day history. Selections are separate from live tracking. Each reading stores local folder identifiers, directory identities, times and allocated totals. No filenames, contents or individual file lists are saved by this check. Removing a folder clears its saved totals.

For Docker Desktop, Colima, Lima, Codex runs or worktrees, you can also enable **Track individual changes after quit** for each selected folder. This starts off, independently of live tracking. Each pass keeps local identity fingerprints and allocated sizes for up to 16 of the largest observed resources per folder for seven days. The helper saves no resource names. Turn this switch off and confirm to clear just these details for that folder.

Open a saved drop to compare the same resources at the start and lowest free-space reading. **Identify Current Names** checks current identities on request. A replacement, inaccessible item or changed exclusion can leave a name unavailable. Links are never followed. A partial reading may still identify growth, even if the whole folder could not be measured. Individual changes overlap folder totals, so TidyBeacon never adds them to the total or counts them as recoverable space. No VM, disk image, run or worktree can be removed from this review.

The helper checks up to 50,000 entries per folder with a four-second cooperative limit and 20 seconds for aligned readings. Missing access, replacement, sleep, exclusions and limits can leave gaps. The alert ranks comparable changes between the start and lowest reading. Incomplete coverage leaves unexplained loss unknown. Shared storage and unrelated writes can affect the difference. Folder growth alone cannot prove what caused a drop or how much can be freed.

**Notify me after quitting TidyBeacon** is a separate opt-in. It requires an enabled, approved protection helper and notification permission in Health and macOS. While signed in, an eligible background pass can send one generic notice linking back to the inbox. Notices are limited to once per category per hour. Open the inbox for incomplete coverage or delivery warnings. A quiet inbox cannot establish that a check ran or that your Mac is clean.

## Assistant and storage history

In **System Monitor → Storage**, choose **Set Up Timeline** to record rapid warnings and significant drops while storage history is on. This optional timeline keeps up to 32 events locally for seven days. Compare the starting, lowest and latest free space. A gap in readings, restart or volume change can leave recovery unknown.

Select **Measure tracked folders during fast drops** for adaptive checks. This starts off. With previously measured folders selected, free space is sampled about every 10 seconds while the app runs. A drop of at least 16 MB at a rate of at least 100 MB/min can trigger a measurement. A follow-up may capture a new low when the decline stops. Extra checks are at least a minute apart, with at most four in a rolling 15-minute window per session. They use the existing folder history and skip changed folder identities. Pausing history, clearing the timeline or removing all tracked folders turns this option off.

**Confirmed folder changes** ranks comparable readings by signed change and shows both sizes and timestamps. Each reading must be within a quarter of the event duration or 20 seconds of its endpoint, whichever is shorter. **Possible contributors** includes other intervals and coincident activity. Those never count toward the estimate. Short drops, slow measurements or missing baselines can leave the amount unknown. Open a folder’s review to check current cleanup eligibility. Managed disks, VMs, worktrees and Codex runs stay inspection-only.

**Coverage gaps** explains which tracked folders lacked a comparable pair and why. New readings include the start and end of the measurement. Older readings only recorded the end. Open **Investigate Loss** and choose a folder on the home volume or the startup disk. Review or clear an existing Space Explorer selection first.

The read-only investigation opens **What Grew?** with the drop interval. It prefers the latest compatible size baseline saved before the drop. The comparison can span a longer period. Save a baseline for next time if none matches. Names and sizes are saved only when you confirm. **Recent changes** shows up to 32 eligible local files created or modified during the drop, ranked by current allocation. These dates and current sizes do not establish how many bytes a file added. Files moved, modified again or removed since then may be missing. Neither this list nor the baseline comparison changes the unexplained amount. Choose **Close Investigation** to discard the investigation results.

The timeline estimates the unexplained difference only when comparable tracked folders have readings close to both ends of the drop. Folder sizes and changes in free space can differ. Nearby disk writes and APFS snapshots provide context only. Managed disks, worktrees and Codex runs remain inspection-only. You can clear the timeline independently. Clearing all storage history also clears the timeline.

**Assistant** brings together active alerts and findings from your last Smart Scan. A fresh tool check can differ from the original snapshot. Detailed scan results stay in memory during the session. Preferences and the last scan time are saved locally.

**Background scan** and **Checkup reminder** start off. Set each independently to daily, weekly or every 30 days. TidyBeacon checks for due work about once a minute while running, including with the window closed. Quitting stops these checkups and reminders. After sleep or relaunch, overdue work waits for the next available check. Cancelling a due scan or an error delays automatic retry by an hour. **Scan in Background** checks now without enabling a schedule. Completed scans reset the scan interval. A manual checkup, opening the background result or dismissing a reminder resets the reminder interval.

Background Smart Scans skip Advanced Cleanup, Mail, Trash, ClamAV, similar images and online updates. Personal file checks in the background cover only Downloads, and only if selected. Malware Scan has its own schedule. They never move files, quit apps or change settings. macOS may request folder access. Background results wait in Assistant without overwriting a manual selection. Foreground checks take priority. Open **System Monitor → Health** to opt into notifications.

**Remind me about past cleanups in Trash** is off by default. When enabled, Assistant checks saved receipts about every six hours while TidyBeacon is running. It reminds you when at least 1 GB of verified items from previous cleanups has remained in Trash for a day. It skips ignored items. Optional notifications are limited to once a week. Nothing is automatically removed.

**System Monitor → Storage** shows 7, 30 or 90 days of free space on the home volume. TidyBeacon records hourly totals by default and detects a configurable drop from the highest reading in the last 24 hours. The default is 10 GB. Folder tracking starts off. **Choose Folders** supports Downloads, Movies, Xcode DerivedData, Docker Desktop, Lima, Colima, Codex worktrees and runs, local model stores and selected app caches. **Add Folder** can track up to eight additional eligible local folders inside your home directory. The largest measured increases appear first. Selected folders are measured every six hours, after background scans and on eligible rapid drops. **Measure Now** refreshes the comparison. Protected, ignored, replaced or incomplete folders may lack a comparable reading. Deltas are estimates.

With storage history on, a separate rapid warning uses 1–3 minutes of live readings while TidyBeacon is open. At least three falling intervals and a sustained rate of at least 100 MB per minute must put the selected reserve within an hour. The warning becomes urgent within 15 minutes. A pause in recording, recovery in free space, a long gap or a change of volume or target resets the estimate. The short sample window stays in memory. Open **Investigate storage** to see the estimate, inspect available disk writers and measured folder changes, or choose **Plan Cleanup**. Writes alone do not identify what used the space. Cleanup always requires your confirmation.

**Track individual disks, runs and worktrees** starts off. Choose one or more managed folders here or in **Developer → Environments**, enable individual tracking and measure again after a change. **What Grew?** shows earlier and current allocated sizes, ranked changes and any difference outside the comparison. The tracked Docker location is the default VM 0 data directory. Colima and Lima include profile base and difference disks and named data disks. Codex runs and worktrees are measured by top-level directory. Identity follows a rename within the tracked folder. A replacement at the same path has no trusted delta. A missing or partial reading can limit comparisons, including on alerts.

The optional details stay local for up to seven days, 32 readings and 2,048 entries per tracked folder. A reading retains at most the 512 largest eligible resources. **Stop and Clear Details** removes saved names, identities and sizes while preserving folder totals. No contents or paths inside runs and worktrees are saved. **Inspect** rechecks the current resource before revealing it in Finder. This view never removes, prunes, mounts or stops managed resources. Individual sizes are already included in folder totals.

Choose **Investigate Now** even if history or folder tracking is off. This one-time scan prioritizes folders with eligible candidates and measured growth. Switch to **Largest first** to rank by current allocation. It never enables tracking. If recording is already on, it refreshes readings for the folders you chose to track. A change requires an earlier reading of the same tracked folder within the chosen period. Estimates use the relevant tool’s checks for old installers, Xcode build output, closed Chrome caches, eligible Slack and VS Code caches, Codex, Cursor, Claude and Gemini caches, and supported LM Studio and Hugging Face model data. Measurements may overlap or include older items. Changed, unavailable or unverified candidates can have no estimate. Each destination rechecks eligibility before cleanup. Managed environments such as VM disks, worktrees and test runs stay inspection-only. The last cleanup’s free-space change includes other activity on the disk. Files in Trash usually still occupy space.

**Investigate spikes in tracked folders** starts off. Enable it with history recording and selected folders to investigate rapid warnings as well as significant free-space drops and tracked folder growth. The shared cooldown is at least 15 minutes. **Recent rapid checks** keeps up to eight summaries locally for seven days. Summaries record free space before and after the drop, timestamps, comparison counts and the largest measured increase by general category, without file paths or process names. Folder measurements may cover a longer interval than the warning. **Clear Rapid Checks** clears only these summaries. Automatic investigations compare only previously measured tracked locations with matching folder identities. An incomplete investigation can retry twice with increasing delays. Pausing history or removing all tracked folders turns off automatic investigations. No files are selected or removed automatically.

**Rapid storage growth** highlights drops from the past hour’s peak and can flag a spike in one tracked folder even if space was freed elsewhere. Repeated growth requires a net increase of at least your threshold across 3–7 comparable days, including at least a tenth of the threshold on each of three days. Open the alert to review matching folders, follow links to the appropriate tools and see how much of a drop remains unexplained. Samples can cover different intervals. TidyBeacon estimates when free space might reach your Health target or run out using the median daily loss over three to seven comparable days. It needs an overall decline and losses on at least two thirds of the days. You can choose a 60 GB target. Nothing is cleaned automatically.

**Compare APFS volumes** is optional and requires history recording and a home folder on the startup Data volume. Choose **Measure Volumes** for another reading. Automatic checks run hourly or every 15 minutes during a drop. The comparison breaks down the change in allocated space by volume role and container overhead. These totals can overlap tracked folders and cover a different interval from an alert. The last 48 readings within 24 hours stay in memory until you switch off comparison, pause recording or quit.

Local history in `~/Library/Application Support/DiskCove/StorageTrends.json` contains timestamps, capacities and optional folder identifiers, custom folder paths relative to your home directory, identity metadata and allocated totals. With individual tracking enabled it also stores the limited resource details described above. Turn off **Record history** to pause. **Clear History** removes these readings, forgets folder choices and pauses recording. Activity history is separate.

## Disk Health and Devices

Open **System Monitor → Disk Health** for a read-only snapshot of the startup APFS container. **Refresh** reads the current volumes, shared free space, allocation and physical drive SMART status using macOS disk tools. Available space for important files is a separate estimate that may include purgeable data. Volume totals and file sizes can differ because of shared blocks, protected data, metadata and snapshots. Scan the startup disk in **Space Explorer** for a file-level comparison, or check **Storage** for recent changes.

Expand **Local snapshots** entries for Time Machine and other snapshots on Data and System. A purgeable flag describes eligibility, not a number of recoverable bytes. TidyBeacon never deletes snapshots or repairs volumes. Unsupported or unavailable SMART readings provide no health verdict.

Open **System Monitor → Devices** or the Devices row in the menu bar. Local external volumes refresh on mount changes, wake and every 30 seconds. Use **Explore** for a read-only map or **Review Trash** to inspect only your own bin on a writable drive. Reconnect a missing volume and select it again. **Eject** asks for confirmation before macOS attempts to unmount all partitions on the disk. Save your work and wait for transfers and backups to finish. Busy disks are never forcibly unmounted.

Accessory readings come from the macOS input-device registry for supported USB and Bluetooth devices. Battery readings may be unavailable. Both device alerts default to off and require Health notifications. The space alert applies to writable volumes with less than 10% free and less than 20 GB available. The battery alert triggers at 20% or below.

## Advanced Cleanup

Start **Scan Advanced Storage** manually. TidyBeacon checks known user locations for Homebrew downloads, npm, Yarn, pnpm metadata, pip HTTP caches, Go build caches, Cargo crates, Gradle builds and temporary downloads, dated diagnostic reports and unfinished DMG, PKG and XIP downloads. It also checks dated npm debug logs, incomplete Homebrew and Rustup downloads and generated caches for Slack, Visual Studio Code, VS Code Insiders, Discord, Obsidian, Figma, Notion, Postman and GitHub Desktop while those apps are closed. Only recognized data unchanged for at least 30 days is offered. Files may need downloading again. Close package managers, stop builds and finish downloads first. TidyBeacon rechecks ownership, age, open files, the Ignore List and selected contents before moving anything to Trash. Restore hidden caches through Finder.

Open **Cleanup Rules** to inspect coverage before scanning. Manual Advanced Cleanup also checks the nine supported apps’ exact preference filenames in `~/Library/Preferences` when the app is closed. Settings files up to 1 MiB older than 30 days may appear under **Protected** if macOS cannot parse the file or locate the app. Neither finding proves the settings are obsolete. Preference contents stay local. These files cannot be selected here and the preference check is excluded from Smart Scan.

To include eligible items in a manual Smart Scan, choose **Scan Options → Optional checks → Include Advanced Cleanup**. Enable Downloads to include unfinished installers. Inspect **Review Tasks** and select specific items, then acknowledge the effects before running. Protected inventory stays in the dedicated tools.

**Protected** lists local iPhone and iPad backups, Xcode archives, device support, shared pnpm stores, unavailable simulators and older simulator runtimes when detected. These can contain the only copy of important data or be shared across projects. They cannot be selected for cleanup. Use Finder’s Manage Backups or Xcode’s Organizer, Devices and Simulators or Settings as indicated. Simulator inventory depends on the selected Xcode installation.

## Smart Scan and file review

Smart Scan shows completed checks as results arrive, including partial and unavailable checks. Counts can overlap, so the preview does not add their estimates together. You can mark eligible items early. Wait for final review before confirming any action. Canceling discards the preview. A targeted retry shows only the checks being refreshed and preserves the prior report if canceled.

Open **Scan Coverage** from the Smart Scan results or Assistant. Incomplete checks come first. Expand **Folder coverage** to distinguish confirmed denials from ignored, unavailable and excluded content. Review permissions in System Settings only if needed. You can also finish without granting access. The guide links to the same settings.

**Retry** refreshes one check and lists any related checks that share its inventory. Folder comparisons run together and refresh Advanced Cleanup when enabled. Startup checks and enabled helpers share one scan. **Retry Online** uses the same enabled update sources. A retry keeps the full scan date and marks the time of each refreshed check. Cancelling a retry keeps the previous report. File selections carry over only when the item, its category and any retained copy still match. Refreshing helpers or app updates clears those task selections for review. Use a fresh Smart Scan to apply changed options or include a disabled check.

Open **Scan Options → File locations** to choose Downloads (the default), Desktop, Documents, Movies, Pictures or additional local home folders. The choices are saved on this Mac. Manual scans use the enabled file checks across these folders. Enable **Also compare similar images** for visual groups. Open **Storage → Folder coverage** in the results to see what was scanned, excluded, ignored or skipped. Overlapping folders are counted once. Deselecting Downloads also skips its installer check in Smart Scan. An independently enabled ClamAV Quick Scan still checks Downloads and LaunchAgents.

**Protection** reviews offline app signatures, optional ClamAV findings and enabled user agents with configuration concerns. **Performance** highlights other enabled user helpers and app activity that persists across readings. **Running apps** uses the current monitor timeline plus a short fresh sample. CPU at or above 80% of one core or resident memory of at least 1 GiB must persist for 60 seconds. Repeated disk writes need three or more intervals of at least 10 MiB/s spanning at least 10 seconds in the last minute, with a recent high reading. Write counters include overwrites and other disks. A high reading can reflect useful work. **Applications** covers apps last used at least 90 days ago, possible leftovers and optional catalog updates. **Cleanup** and **Storage** cover files, browser caches and developer build output. Mail, Trash and online updates are off by default. Enable them under **Scan Options** before a manual scan. Off, unavailable and partial checks are identified separately.

Use **Observations** to inspect brief spikes and short histories without counting them as findings. Gaps over 10 seconds restart the timeline. If there’s little history, keep TidyBeacon open and retry the running apps check after a minute. **Review** gives the duration, recent Mac CPU and memory pressure where available, plus advice for each app. **Live Details** checks the original process identity again before opening its timeline. Smart Scan never quits an app. Quit requests in the monitor still require confirmation.

Choose **Review Tasks** after a manual Smart Scan. Only your rechecked choices from **Early review** can arrive selected. **Select Recommended** chooses eligible app caches and logs at least 30 days old. Choose browser caches, installers, Xcode data, Mail downloads and personal files individually. Review the retained copy before selecting exact duplicates. For similar images, compare the separate file report and keep at least one image per group.

Under **Maintenance**, choose eligible user startup helpers to disable or refresh ClamAV signatures if configured. A refresh goes online. Disabling a helper changes its future launch setting and can interrupt backups or syncing. Reverse it in Background Items. Under **Updates**, select eligible Homebrew and publisher upgrades together. Save work and quit affected apps first. Other channels stay in App Updates.

**Run Selected** shows all tasks before confirmation. Cleanup-only batches can offer **Pause Cleanup** and **Review Remaining**. Advanced Cleanup, personal files and app replacements require additional acknowledgement. TidyBeacon rechecks eligibility as it works. **Stop After Current Item** skips remaining tasks and leaves completed work in place. Review completed, failed and skipped tasks in the results and Activity. Moving files to Trash does not immediately free their storage. The change in available space can also reflect other activity on the Mac. Permanent deletion, quarantine and Docker pruning each require their own separate review.

If a comparison is incomplete, open **Why some copies couldn’t be checked**. Folder gaps appear separately from changed, missing, inaccessible or unreadable files and groups with unavailable metadata. Example paths stay in the current review. **Retry Comparisons** reads the folders again and checks affected file sizes and every known group, including retained copies. Changed inventories, incomplete folder scans or different exclusions require a full comparison. **Rescan** also starts fresh. Review any carried selections again. A change to a selected file or its retained copy clears that selection. Moving anything still requires confirmation and fresh checks.

In **Duplicates**, choose **Keep** and then **Oldest copy**, **Newest copy** or **Prefer folder…**. The same preference is available in **Smart Scan → Scan Options → File locations**. A preferred folder includes subfolders and never expands the scan. The oldest copy there wins, falling back to the oldest overall. Each suggestion explains the choice. Changes apply on the next Smart Scan. **Smart Select** chooses extra copies in visible groups and leaves existing choices alone. A search matches whole groups, including copies whose names differ. Ties use the first path in alphabetical order. Open a group to preview a file with Quick Look. **Keep Only** retains that file and selects every other member of its group. **Clear All** also clears hidden selections. The estimate excludes the retained copy.

A group with different permissions, group ownership, file flags or visible extended attributes (including Finder tags and resource forks) stays protected in Duplicates and unified cleanup. Unreadable or unusually large metadata is protected too. Each comparison reads at most 256 attributes with 64 KiB of names and 1 MiB of values per file. Contents and metadata are compared again before moving a copy. Attribute contents are never saved. Check file locations, access control lists and application references yourself before removing anything.

**Large & Old** starts with files occupying at least 100 MB on disk **or** last modified at least 90 days ago. Use **AND** to require both limits. **Any size** and **Any age** turn off their respective limits. Choose a file type or search a path to narrow the results. **Reset** restores the starting filters.

Choose **Last Used** to look up local Spotlight dates for this scan. TidyBeacon requires a recorded use count or usage history to accept a date. Unknown dates sort last and never satisfy an age condition. A file can still qualify by size with **OR**. Usage records can be incomplete or stale. Rescan to refresh them.

**Select Shown** and **Deselect Shown** affect all matching files in the selected category, including rows below the fold. Changing filters preserves your choices. The footer flags hidden selections and **Review Selection** lists every selected path. Check unique originals carefully. Moving synced files can affect other devices.

### Similar images and screenshots

**Similar Images** searches for close visual matches such as resized and recompressed images. Click a thumbnail to compare two versions side by side. In larger groups, use the arrow keys to change the right image or hold Option while pressing an arrow key to change the left image. Each side skips the other image. **Select for Trash** updates the gallery, and **Done** returns to it. TidyBeacon locks the last remaining image in each group and rechecks both files before a move. Color, brightness and aspect ratio can match across different photos, so review the images yourself.

The image scan covers single-frame JPEG, PNG, HEIC, HEIF and WebP files supported by macOS, up to 48 MiB, 64 megapixels and 16,384 pixels per side. Low-detail photos and unreadable files can be skipped. The search limits comparisons in crowded groups. Folder scans skip Photos libraries and cloud placeholders. Use the separate **Apple Photos** tool for library images.

**Prefer** chooses which image to suggest keeping in each group. **Best balance** weighs pixel count and edge detail in comparable previews. You can also prefer the most pixels, strongest edges, oldest or newest date. Edge contrast can favor text or noise. Enlargement can add pixels without real detail. Dates reflect file modification in folder scans and creation in Photos. Check the actual previews before deciding.

**Screenshots only** filters similar screenshot groups. TidyBeacon uses Photos metadata, Spotlight or common screenshot filename prefixes. **Select Extras** selects the other eligible images in visible groups you haven’t started. Switching preferences won’t replace existing choices. The review includes selections hidden by a filter. Group estimates use allocated bytes for local files. Moving them to Trash leaves that space occupied.

### Screen Captures

Open **Storage → Screen Captures** or switch to **Screen Captures** in **Large & Old**. Choose a local folder to review individual screenshots and screen recordings, including files without a similar copy. Filter by modification date, search paths or show only recordings using at least 100 MB on disk. Both dates are included.

**Capture tag** and **Name match** explain how a file was identified. Common English filename patterns are a fallback and can miss renamed or localized captures or match an unrelated file. Preview files before selecting them. The regular file review, confirmation and recoverable Trash rules apply.

### Apple Photos

Choose **Storage → Apple Photos → Scan Apple Photos**. This is a separate, manual PhotoKit request. Smart Scan and background checks never ask for Photos access. If access is denied, review **System Settings → Privacy & Security → Photos** or choose a folder in Similar Images.

Choose all dates or an inclusive creation date range. Undated images appear only with all dates. Each batch covers up to 10,000 accessible images, newest first. **Scan Older** continues through the same library snapshot. It compares the next batch against up to 20,000 rechecked earlier images. The session keeps fingerprints and review metadata in memory. Crowded preview searches consider up to 128 recent candidates per bucket. Changed or inaccessible earlier images exclude their entire group. Coverage shows cumulative progress, skipped previews, excluded groups and images outside the index. Matches can be missed after older candidates leave the index. TidyBeacon asks for confirmation before dropping matched groups from review or clearing selections. **Rescan** starts over.

Similar matches use local previews. Within those groups, **exact** matches require identical local original bytes. The scan requests no iCloud downloads. It limits original checks to 32 MiB per image, 512 requests and a conservative 512 MiB budget per batch. Missing or unchecked originals cannot establish an exact match. **Select Extras** skips unchecked library originals. Coverage separates current groups from cumulative original checks. Low-detail or unavailable previews can be skipped. Favorites, edits, bursts, Live Photos and unsupported formats cannot be selected for removal. Each exact set must keep a copy, even in a group that includes similar images. Media sizes do not predict space freed on this Mac.

**Review Removal** shows images to keep and remove together. You must acknowledge the sync warning before choosing **Remove from Photos**. TidyBeacon rechecks affected images, permissions and retained matches before submitting a change to Photos. It never edits the library package. With iCloud Photos, removals can affect every synced device. Check **Recently Deleted** in Photos for recovery. TidyBeacon’s Trash and Recovery Center cannot restore library photos. Successful requests record a count in Activity without photo names or library identifiers.

## Review before moving files to Trash

1. Start a scan. macOS may ask for access to the folders being inspected. Denied or unreadable locations appear in scan details when detected. You can cancel scanning.
2. Inspect the results and quit affected apps. Eject mounted disk images. Old files can still be useful, and caches may need rebuilding. A scan selects nothing.
3. Check the files you want to move. **Review Selection** lists every selected path, including files hidden by filters, plus the retained path for duplicates and similar images.
4. Choose **Move to Trash**. TidyBeacon rechecks eligibility and file identity and compares each selected duplicate with the retained copy again. If a check fails, that file stays in place. Open **Activity** to see any errors.
5. Use **Put Back** in Activity when available, or check Trash in Finder. Keep a backup. Space is generally reclaimed only after Trash is emptied.

File checks and the macOS Trash call are separate operations. Avoid changing or syncing the files during a move. Duplicate matching compares the main data stream. Tags, extended attributes, resource forks and folder context can differ.

### Performance Timeline

Open **System Monitor → System → Set Up Timeline…**. Recording is off by default. When enabled, **View Timeline…** compares the start, peak and latest or recovery readings for each event. CPU load starts an event at 90% or above for a minute and recovers at 80% or below. Memory pressure warnings, serious or critical thermal load and flagged background groups have their own events.

Compare swap, free space, worker counts and observed write rates at those times. Worker and write samples can lag by ten seconds and free space by 25 seconds. Missing or partial readings are labeled. Sleep, restarts or missed readings can leave recovery unknown. Overlap alone cannot identify a cause. Writes can span disks and overwrite existing data. The review buttons open Running Apps or Storage. No process is stopped.

Local preferences hold up to 128 events for seven days from onset. Old readings expire during sampling and on reopening. The timeline omits app names, paths and process identifiers. Clearing it or turning recording off requires confirmation and leaves the separate app summaries and storage history in place.

### Running Apps

**Background Groups** shows two or more background processes running the same executable with the same verified direct parent. Matched app helpers stay with their apps. Each group shows CPU, resident memory, writes and member PIDs. These figures already count toward Background totals. Shared pages can inflate memory totals. Pressure and swap describe the whole Mac. Missing data, new processes and gaps can limit comparisons.

Smart Scan and Running Apps highlight a minute at 80% of one core, 1 GiB of memory or 16 workers, a doubling to at least 8 workers within a minute, or repeated writes at 10 MiB/s over at least three intervals spanning ten seconds. Builds can legitimately cross these thresholds. Inspect the parent and its work before acting. Groups are read-only. TidyBeacon collects no command arguments. Optional 7-Day History can record a daily background warning for an identified parent app without saving worker names, PIDs or paths.

Open the menu bar panel to see the three highest readings by **Memory**, **CPU** or **Writes**. Process samples update about every four seconds while TidyBeacon is running. CPU needs two samples. Hover over the rows to pause the ranking, click another app to switch to it or choose **Running Apps** for the full list.

TidyBeacon groups helpers when the parent chain and executable location both match an app. Other readable processes for your account appear under **Background**. A CPU reading of 100% means one full core. Shared memory can appear in more than one process. A minute at or above 80% of a core can trigger an app recommendation. Short-lived or inaccessible processes may have incomplete readings.
Select an app’s name to review its helpers and the last 1, 5 or 10 minutes of CPU and resident memory readings for this launch. Up to 200 samples stay in memory. **Sustained load** shows apps using at least 80% of a CPU core or 1 GiB of resident memory for a minute. Check what an app is doing before deciding to quit it.

**Writes** ranks the latest observed bytes per second. The app detail shows the total observed during the selected window. A drop in free space under **Storage** also lists up to four recent writers with a link to inspect each one. These are partial measurements from live processes over at most ten minutes. Writes include all disks and can overwrite existing files, so the numbers cannot establish how much space an app consumed.

Open **Incidents** for active issues and the last 40 ended incidents this session. Compare the first and latest readings or see when sampling stopped. A confirmed quit can add a separate whole-Mac comparison. CPU alerts require a minute of sustained use. App memory alerts also require a macOS memory pressure warning. A notification opens the matching app instance or the incident record if it has ended. **Clear ended** leaves current issues intact.

With notifications enabled, an app with a bundle ID can notify at most once per hour. Use **App alerts** in its detail to snooze for one hour or mute that app. Resume notifications from **Incidents** even if the app has quit. Bundle IDs and notification preferences are local. Live incident cards and raw readings remain in memory for the current session.

#### Optional seven-day history

Choose **7-Day History** in Running Apps or Smart Scan’s Performance results. Recording starts only when you turn on **Keep daily summaries on this Mac**. For identifiable foreground-capable apps in the system and user Applications folders, TidyBeacon stores the app name, bundle ID, version, observed day and warning types in local preferences. It checks the running executable and installation metadata to reduce mistaken version matches. Missing metadata, brief launches and gaps can limit coverage.

The review shows how many observed days included sustained CPU load, high memory use during system pressure, repeated high disk writes or repeated response timeouts. Each signal counts at most once per app version per day. Timeouts need the separately enabled automatic response checks and macOS Accessibility access. Compare observed versions before drawing conclusions. Writes can overwrite existing data and a version change alone cannot establish why performance changed. History never quits an app.

The current day and six preceding days are kept, up to 1,024 app-version days. Older observations expire during sampling and on reopening. **Clear History** here clears only these summaries after confirmation and keeps recording enabled. Turning recording off also clears them after confirmation. Live incidents, notification choices and Activity are separate.

**Automatically check app responsiveness** in Incidents is optional. TidyBeacon rotates through running apps one at a time while enabled and authorized. **Check response** uses existing Accessibility permission and requests only the app role. Two timeouts suggest an app may be unresponsive. Unsupported checks and missing permission are shown separately. TidyBeacon never force-quits an app.

Save your work before requesting a quit. TidyBeacon checks the process identity again after confirmation and sends an ordinary quit request to eligible third-party apps directly in Applications. Apps can decline. After a confirmed quit, TidyBeacon compares CPU and memory across the whole Mac when it has enough recent samples. Other work can affect both readings. macOS handles login and background item changes in System Settings.

### App Manager

App Manager, Background Items, App Integrity, Smart Scan and App Updates use the same discovery rules. **App coverage…** explains which entries are read-only, protected, excluded or skipped. Check the path and reason before retrying an incomplete scan. Hidden entries, linked folders and embedded apps are outside the discovery scope. Smart Scan reuses the inventory across its app checks.

App Manager lists app bundles in `/Applications`, `~/Applications` and one level of vendor subfolders. Vendor subfolder apps are for inspection only. Apple bundle IDs and TidyBeacon are skipped. **Copies** filters the list to apps with matching bundle IDs for comparison. **Older copy** is relative to other installed copies with comparable numeric versions. Open the app to compare paths and versions. A matching update from an existing App Updates check links to its review.

**Last used (oldest)** sorts by Spotlight dates. **Unused 90d** excludes recent and running apps and apps without a known date. Local App Store and Homebrew receipts can suggest an installation source. Dates may be incomplete and receipts do not establish publisher authenticity. Expand **Background helpers and extensions** for associated launch entries, embedded services, login helpers and extensions. Presence alone cannot tell you whether a helper is active.

**Outdated** uses the last visible version check for each matching installation. Open **Leftovers** to find data from removed apps or **Installers** to review Downloads. App names appear before storage measurements finish. TidyBeacon can reuse local bundle sizes for up to 24 hours when the app and its metadata appear unchanged. Choose **Refresh** to remeasure. Library sizes and cleanup reviews are always checked again.

Select **App size** to measure bundles or **Total footprint** to include identifiable Library data. Open a row for a fresh breakdown of optional files and protected data such as Application Support, containers, HTTP storage, WebKit and saved state. The list counts only the app bundle for duplicate installations. Individual reviews can still show the same protected data. Cache sizes are subtracted from their parent folder when shown separately. A footprint can be incomplete and is never a promise of recoverable space. Only confirmed selections enter the Trash estimate.

Quit affected apps first. Check apps in the list to review a batch or open one for **Uninstall** or **Reset App**. Review all paths before confirming. Uninstall moves each app first and leaves its related files alone if that move fails. Reset keeps the app installed and moves only the selected eligible caches and preferences to Trash. Settings can be lost or recreated by macOS. Before emptying Trash, use [Recovery Center](#recovery-center) for eligible items or review them in Finder.

Related items start unchecked. TidyBeacon checks for exact bundle-ID paths, other copies, related app identifiers and changes to the reviewed data. It withholds cleanup when it cannot establish ownership. Eligible items include caches, logs, preferences and recognized graphics or code caches in Application Support. Whole containers, shared group data, documents and system components remain protected. Use the vendor’s uninstaller for software with privileged helpers or extensions.

App Manager, Advanced Cleanup, Smart Scan and Leftovers share a catalog of named Application Support folders for Slack, Visual Studio Code, Code Insiders, Discord, Obsidian, Figma, Notion, Postman and GitHub Desktop. App Manager requires the exact bundle ID, a verified signed installation, a matching cache layout and unambiguous ownership for those caches. A recognizable folder name alone grants no access. Quit related helpers too. Advanced Cleanup and Smart Scan apply their age, content and file-use checks. Manual Leftovers can show named matches for inspection only.

App Manager also recognizes named caches for Signal, Element, Zulip and Insomnia. For a signed sandboxed app, it checks the sandbox entitlement and exact container identity before offering a recognized generated cache inside the app’s private Library. Only folders eligible for in-app recovery qualify under these new rules. A signature check binds the review to that installation. A local ad hoc signature cannot establish the publisher’s identity. Leave unrecognized data in place.

### Leftovers

A manual scan shows single-location matches for inspection only. Cleanup requires matching bundle identifiers in at least two distinct Library locations among Caches, Logs, Preferences and recognized caches under Application Support. Matching data must be unchanged for at least 30 days. TidyBeacon checks both Applications folders recursively and excludes related installed families and registered or running apps. An unreadable inventory blocks cleanup.

Enable **Watch for apps moved to Trash** to check for removals about every 20 seconds while TidyBeacon runs. It starts off. The app must first be observed in Applications, then identified in your home Trash. Access to Trash is required. The prompt opens a separate review of matching data without the manual scan’s 30-day delay. Nothing moves automatically. Dismiss the prompt or switch monitoring off at any time. An app on a disconnected disk can still share settings. Check every path before confirming.

In **Leftovers**, **Remember Finder removals for seven days** is a separate opt-in when the watch is on. It keeps app names, bundle IDs, timestamps and file identities for up to 512 eligible installations and 64 reviews in local preferences. It saves no cleanup selections. On reopening, TidyBeacon compares the last saved inventory with Applications and your home Trash. Only apps previously seen at their original location and still verifiable in Trash qualify. The app checks again when access returns. No service is needed for this check at launch.

Select a recently removed app to review it. Choose **Snooze 24h**, **Show Snoozed** or **Dismiss** to manage the list. **Clear Saved Reviews** stops remembering and clears the saved inventory and queue. Turning the watch off also clears this information. Entries expire after seven days and are pruned when checked. If you restore or reinstall an app, check the current review again. Unknown ownership, replacements and files in use remain protected. Confirm any removal separately.

### Xcode

Quit Xcode and finish builds first. Under `~/Library/Developer/Xcode/DerivedData`, TidyBeacon checks project folders for `Build/Products`, `Build/Intermediates.noindex`, `Index.noindex` and `Logs`, plus the shared `ModuleCache.noindex`. The newest modification in each offered tree must be at least seven days old. Cleanup skips changed folders and stops moving items while Xcode or a recognized build process is detected. Custom build locations, source checkouts, archives and simulators are outside this scan. Subsequent builds can take longer.

### Developer environments

**Developer → Environments** measures allocated disk space for Docker Desktop, Colima and Lima disks, Codex test runs and worktrees. Choose a project to inspect top-level build products, dependencies, virtual environments and test results. Local harness markers are checked for matching run, host, owner and start information. An owner is flagged for review only for runs at least two hours old when the PID is absent. A reused PID leaves ownership unverified. A missing owner process does not mean work is safe to delete. This inventory never starts a VM, prunes a disk or removes a worktree.

### Docker Desktop

**Pruning is permanent and bypasses Trash.** Finish builds before continuing. TidyBeacon uses the [Docker Engine API v1.47](https://docs.docker.com/reference/api/engine/version/v1.47/) over the current user’s `~/.docker/run/docker.sock`. It requires a running Docker Desktop engine. It ignores CLI contexts, remote hosts and other engines. It never starts Docker or edits virtual disks.

The scan estimates unused, unshared build cache older than seven days. After **Review Prune**, TidyBeacon rechecks the socket, engine and eligible records. **Prune Build Cache** requests one default build-cache prune with `until=168h`. This applies to the whole eligible category. Docker determines the final set when processing the request. TidyBeacon never requests an image, volume, network or container prune. Reclaimed space inside Docker can differ from free space gained on macOS. If the result is unconfirmed, rescan before deciding whether to try again.

## Scan boundaries

- Quick Cleanup checks regular files in `~/Library/Caches` and log files under `~/Library/Logs` last modified at least 30 days ago. Log types are `.log`, `.log.gz`, `.ips` and `.crash`. It also looks for `.dmg` and `.pkg` files directly inside `~/Downloads` that are at least seven days old.
- Quick Cleanup skips the catalog’s desktop app folders and bundle IDs, folders identified by running apps’ bundle IDs, known key and document types, common database extensions and caches with recognized store markers. These checks are conservative heuristics. Review the file paths before acting.
- Duplicates, Large & Old and Similar Images accept subfolders of your home directory. The file scanner excludes hidden entries, symbolic links, hard-linked files, empty files, other owners’ files, immutable files, detected packages, dataless placeholders, nested volumes and directories with a Git marker. It skips directories named Library, Applications, node_modules, DerivedData and vendor. Space Explorer allows individual files from eligible local home folders to enter review. External volumes stay read-only.
- App Manager, Leftovers, Browser Privacy, AI Storage, Advanced Cleanup and Xcode can move whole folders. TidyBeacon checks their metadata again before each move, including hidden entries. It rejects symbolic links at the root, treats links inside the tree as leaves and skips trees with Git markers or unreadable entries.
- Storage results use allocated blocks on eligible files. APFS sharing, compression, snapshots and allocation rounding mean totals can differ from Finder or actual recovered space. Smart Care reads available capacity from the home volume.
- CPU load is the busy share of processor ticks between samples. Memory estimates include resident anonymous pages minus purgeable pages, plus wired and compressed physical pages. They exclude file caches and swap. The monitor samples every two seconds.

## Contributing

[Report a problem or suggest an improvement](https://github.com/JSV-CAPITAL/tidybeacon/issues/new/choose) using fictional examples and redacted diagnostics.

File discovery, comparison and move validation live in [CoveCore](Sources/CoveCore). The [macOS app](Sources/DiskCove) owns the interface, permissions prompts and session state. Follow the [cleanup rule guide](CLEANUP_RULES.md) and add fixture-based tests for both inclusion and rejection. The [tests](Tests/CoveCoreTests) use temporary files, locally signed test bundles and simulated moves, photo metadata and thumbnail checks, privacy resets, cloud providers, launch settings, catalogs and Homebrew commands. They leave installed apps, privacy decisions, startup settings, iCloud files and Trash alone.

```sh
swift test -Xswiftc -warnings-as-errors
./script/build_and_run.sh --verify
```

For a larger local check, run `DISKCOVE_BENCHMARK=1 swift test -c release --filter ScanPerformanceTests`. The test creates 10,000 temporary files and checks 100 duplicate pairs. The read-only map also measures a partial download, which Smart Scan excludes from file review. The test times the first preview and completion of Space Explorer and the offline Smart Scan workflow, plus cancellation during enumeration and comparison. The default test uses 600 files. Timing depends on the Mac and current workload. Cancellation timings start at the scanner’s progress callback and exclude UI latency.

See [artwork provenance](Resources/Artwork.md) and the [MIT license](LICENSE).
