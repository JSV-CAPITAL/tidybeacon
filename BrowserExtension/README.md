# TidyBeacon Privacy

Optional MIT-licensed extension for desktop Chrome 96 or newer. Use a current browser. TidyBeacon on macOS runs independently. The extension works in the regular profile where you open it. It cannot run in Incognito.

## Load a local copy

1. Extract the ZIP into a permanent folder, or use the `BrowserExtension` directory in the source tree. Review the code before loading it.
2. In the intended Chrome profile, visit `chrome://extensions`, turn on **Developer mode**, choose **Load unpacked** and select the folder containing `manifest.json`. See [Chrome’s installation guide](https://developer.chrome.com/docs/extensions/get-started/tutorial/hello-world#load-unpacked).
3. Open **TidyBeacon Privacy** from the Extensions menu. To uninstall, choose **Remove** on its card at `chrome://extensions`.

## Browser Care

Choose **Browser Care → Allow tab access** to enable [Chrome’s optional tabs permission](https://developer.chrome.com/docs/extensions/reference/api/tabs). Denying it leaves Privacy available. To revoke it later, choose **Remove tab access**.

- Search titles and addresses in this profile. Choose **Show** to switch to a result.
- **Duplicates** groups identical HTTP or HTTPS addresses across windows, including the query and fragment. Identical addresses can still have different drafts.
- **Inactive 24h+** shows background tabs last accessed at least 24 hours ago, oldest first. This requires Chrome 121 or newer and a known access time.
- Select individual tabs, save your work and acknowledge the warning before choosing **Pause**. Pausing leaves a tab on the tab strip and reloads it when you return. Unsaved changes can be lost. The extension cannot inspect forms. It never closes tabs or pauses them automatically.

Active, pinned, audible, highlighted, already paused, loading, browser, local and Chrome-protected tabs are ineligible. The list is a snapshot. Changing the filter or search or choosing **Refresh** clears selections. Each selected tab is checked again just before pausing. Chrome can still change a tab between the check and the request. Keep the popup open for the result. Check Chrome before retrying anything unconfirmed.

## Review before clearing

Choose a time range and categories. The range starts at the cutoff calculated when you choose **Review selection** and includes newer records up to cleanup. All time includes the entire eligible history for each selected category.

- To keep sites, select only cookies or cache. Enter one HTTP or HTTPS address per line, such as `https://mail.example.com`. Use a fully qualified ASCII hostname, omit paths and default ports, and include any custom port. Cache exclusions match the exact origin, so list other hosts and schemes separately. Cookie exclusions cover the registered domain. Sign-in flows can span multiple domains. Clearing cookies may sign you out, and Chrome may restore its sync cookie.
- Browsing and download history cover all sites. Any entered exclusion blocks both options. [Synced history deletions](https://support.google.com/chrome/answer/2392709?co=GENIE.Platform%3DDesktop) can reach your account and other devices. Downloaded files stay in place. Passwords, bookmarks, autofill and offline site databases are outside the selection.

Verify the scope, acknowledge permanent deletion and choose **Clear selected data**. TidyBeacon cannot undo it. Keep the popup open for the result. Closing it may hide the outcome while the browser continues. Check browser settings before retrying an uncertain request.

## Privacy and verification

The only required permission is [browsingData](https://developer.chrome.com/docs/extensions/reference/api/browsingData). Chrome handles the request and reports completion without an item count. The extension never reads individual history records. Browser Care reads open tab metadata only when you use that pane with permission. It keeps results in popup memory, discarding them when you leave the pane. There is no background task, network access, analytics or data sharing with the Mac app. Chrome remembers your permission choice. Exclusions apply to one request. TidyBeacon’s file ignore rules are separate.

From the source repository, run `node --test BrowserExtension/*.test.mjs` with Node 18 or newer. The tests use a simulated browser API and never clear a profile or pause real tabs.
