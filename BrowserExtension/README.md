# TidyBeacon Privacy

Optional MIT-licensed extension for desktop Chrome 96 or newer. Use a current browser. TidyBeacon on macOS runs independently. The extension works in the regular profile where you open it. It cannot run in Incognito.

## Load a local copy

1. Extract the ZIP into a permanent folder, or use the `BrowserExtension` directory in the source tree. Review the code before loading it.
2. In the intended Chrome profile, visit `chrome://extensions`, turn on **Developer mode**, choose **Load unpacked** and select the folder containing `manifest.json`. See [Chrome’s installation guide](https://developer.chrome.com/docs/extensions/get-started/tutorial/hello-world#load-unpacked).
3. Open **TidyBeacon Privacy** from the Extensions menu. To uninstall, choose **Remove** on its card at `chrome://extensions`.

## Review before clearing

Choose a time range and categories. The range starts at the cutoff calculated when you choose **Review selection** and includes newer records up to cleanup. All time includes the entire eligible history for each selected category.

- To keep sites, select only cookies or cache. Enter one HTTP or HTTPS address per line, such as `https://mail.example.com`. Use a fully qualified ASCII hostname, omit paths and default ports, and include any custom port. Cache exclusions match the exact origin, so list other hosts and schemes separately. Cookie exclusions cover the registered domain. Sign-in flows can span multiple domains. Clearing cookies may sign you out, and Chrome may restore its sync cookie.
- Browsing and download history cover all sites. Any entered exclusion blocks both options. [Synced history deletions](https://support.google.com/chrome/answer/2392709?co=GENIE.Platform%3DDesktop) can reach your account and other devices. Downloaded files stay in place. Passwords, bookmarks, autofill and offline site databases are outside the selection.

Verify the scope, acknowledge permanent deletion and choose **Clear selected data**. TidyBeacon cannot undo it. Keep the popup open for the result. Closing it may hide the outcome while the browser continues. Check browser settings before retrying an uncertain request.

## Privacy and verification

The only permission is [browsingData](https://developer.chrome.com/docs/extensions/reference/api/browsingData). Chrome handles the request and reports completion without an item count. The extension never reads individual records or sends data to the Mac app. No background task, network access, analytics or saved preferences. Exclusions apply to one request. TidyBeacon’s file ignore rules are separate.

From the source repository, run `node --test BrowserExtension/cleanup.test.mjs` with Node 18 or newer. The tests use a simulated browser API and never clear a profile.
