# Installing TidyBeacon

TidyBeacon requires macOS 14 or later. The universal app includes Apple silicon and Intel code. See the verification report for the Macs actually tested.

## Choose an artifact

Only use a build you trust. A local beta package has an ad hoc signature. It has no publisher assurance from Apple and has not been notarized. A checksum can catch a corrupt download, but it cannot authenticate a publisher when both files come from the same untrusted source.

- **Source** — Follow [Get started](README.md#get-started) to build the version you reviewed. See [Release preparation](RELEASE.md) for verification.
- **Disk image ZIP** — Expand the ZIP, open the disk image and drag TidyBeacon onto the Applications shortcut. Eject the disk image after copying. Launch the copy in Applications.
- **App ZIP** — Expand the archive and copy TidyBeacon.app into Applications or your own Applications folder.
- **Browser extension** — The separate extension archive is optional. See [Browser Care](README.md#browser-care-for-chrome).

If you have a trusted copy of SHA256SUMS, compare the digest for your chosen file. For example, run `shasum -a 256 TidyBeacon.zip` in Terminal in the archive folder before extracting. Stop if it differs. If macOS blocks the app or reports damage, do not disable Gatekeeper or remove quarantine. Use a trusted source build or wait for a notarized release.

## Upgrade or try the beta

1. Finish active cleanup, recovery or updates. Quit TidyBeacon from its app menu. Closing the window leaves the menu bar app running.
2. Keep a backup of your prior app bundle before replacing it. Leave the DiskCove folder in Application Support in place. It holds history, receipts and recovery information.
3. Open the copied app and check **About TidyBeacon** for the expected version and build. Local builds use manual updates.
4. Try Quick Scan in Smart Care and review the explanations before selecting anything. Start with disposable samples. Files in Trash still take up space.

After an upgrade, review paused scans in Malware Scan. A changed scanner, set of definitions or selection can require a fresh scan. When upgrading from before 0.48.0, review the expanded publisher list in App Updates and re-enable manual and scheduled publisher requests separately if desired. Existing App Store settings stay in place. Rotating through more than 96 eligible App Store purchases on a schedule requires a separate opt-in.

When opening a newer copy alongside an older one, let the old session close normally. If it is still busy after 30 seconds, choose **Keep Waiting** or **Cancel Launch**. Cancelling stops the new launch. It cannot undo a quit request the old copy already accepted.

Versions through 0.40.0 cannot signal that they declined to quit. Finish any pending work there and quit normally while the new copy waits. If you cancelled the launch or the new copy returned you to the old session, reopen the new copy when ready. Check **App Updates → TidyBeacon → Recent launches** for the last startup stage.

To stop testing, disable any optional helper you registered in Protection and check its status before quitting. Restore your saved app bundle if needed. Rolling back an app does not undo file operations or migrate settings. Use **Activity → Recovery Center** for eligible file recovery. Keep receipts and Trash items until you have checked the result.

If you previously enabled Protection after quit, check **Refresh Status** in Malware Scan after the upgrade. The helper moved inside the app in version 0.42.0. A saved preference alone cannot confirm that macOS will run it. Review Login Items if needed. No service is registered by opening the new build. Inbox storage and notices after quitting each require a separate choice in System Monitor.

Version 0.56.0 uses helper record revision 10 to resume large folder measurements. It can import compatible revision 9 history. An older helper cannot write to the new record. If coverage shows an outdated helper, review its status in Protection after quit. Choosing a smaller folder for monitoring after quit needs a fresh coverage test and explicit confirmation. It preserves compatible alerts and history. Launch-job monitoring and checks after quit both start off and require separate opt-ins. No upgrade authorizes network updates. After-quit signature refresh requires a separate confirmation in Protection after quit, an approved helper and the existing ClamAV tools. Per-folder tracking of individual developer resources after quit and remembering Finder removals across restarts are separate opt-ins. Both start off. Existing alert choices and acknowledgements carry over. Saving a week of disk-loss events requires a separate opt-in. Disabling the helper clears any saved disk-loss events. Earlier app and helper versions cannot read the migrated record. Check the last compatible report in **Protection after quit**. If checks remain unavailable after 30 minutes awake and signed in with the app closed, review Login Items and choose **Repair Registration** from the current copy. Repair preserves compatible history and checkpoints. Check approval and wait for a fresh report. Measuring selected folders after quit requires separate consent. Disabling the helper resets its checkpoints and after-quit options. Keep the current build available if you need to read the migrated alerts after a rollback.

## Permissions and reporting

Grant only the permissions needed for the folders and tools you choose. Online update sources, additional folder monitoring and protection after quit require separate choices. ClamAV checks require a configured engine and current definitions. [Protection setup](README.md#malware-scan) explains coverage and limitations.

For a problem, [open an issue](https://github.com/JSV-CAPITAL/tidybeacon/issues/new/choose) with your version, macOS release and steps using sample data. Redact personal details. Never share your home folder, recovery receipts or personal files.
