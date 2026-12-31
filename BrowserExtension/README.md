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
- Group by website or window. **Inactive** uses a minimum of 1 to 8,760 hours, initially 24. Chrome 121+ supplies access times when available.
- Save work and check the warning before **Pause** or **Resume**. Resume reloads selected paused tabs and may use data. Counts describe observed tab states. The extension cannot measure memory saved or inspect forms.
- **Close extras** shows a second review for exact address matches. It favors an active, then pinned, protected or recently used open copy. Ties favor the lower ID. Check each pair before confirming. Unsaved changes may be lost.

Active, pinned, audible, highlighted, loading, browser, local and Chrome-protected tabs are ineligible targets. Refresh or change filters to clear selections. Before each close the extension rechecks both identities and the preferred keeper. Missing activity times block closing. Chrome can still change tabs between a check and an action. Keep the popup open and check Chrome before retrying any unconfirmed action.

## Review before clearing

Choose a time range and categories. The range starts at the cutoff calculated when you choose **Review selection** and includes newer records up to cleanup. All time includes the entire eligible history for each selected category.

- To keep sites, select only cookies or cache. Enter one HTTP or HTTPS address per line, such as `https://mail.example.com`. Use a fully qualified ASCII hostname, omit paths and default ports, and include any custom port. Cache exclusions match the exact origin, so list other hosts and schemes separately. Cookie exclusions cover the registered domain. Sign-in flows can span multiple domains. Clearing cookies may sign you out, and Chrome may restore its sync cookie.
- Browsing and download history cover all sites. Any entered exclusion blocks both options. [Synced history deletions](https://support.google.com/chrome/answer/2392709?co=GENIE.Platform%3DDesktop) can reach your account and other devices. Downloaded files stay in place. Passwords, bookmarks, autofill and offline site databases are outside the selection.

Verify the scope, acknowledge permanent deletion and choose **Clear selected data**. TidyBeacon cannot undo it. Keep the popup open for the result. Closing it may hide the outcome while the browser continues. Check browser settings before retrying an uncertain request.

## Privacy and verification

The only required permission is [browsingData](https://developer.chrome.com/docs/extensions/reference/api/browsingData). Chrome handles the request and reports completion without an item count. The extension never reads individual history records. Browser Care reads open tab metadata only when you use that pane with permission. It keeps results in popup memory, discarding them when you leave the pane. There is no background task, network access, analytics or data sharing with the Mac app. Chrome remembers your permission choice. Exclusions apply to one request. TidyBeacon’s file ignore rules are separate.

From the source repository, run `node --test BrowserExtension/*.test.mjs` with Node 18 or newer. The tests use a simulated browser API and never clear a profile or pause real tabs.
