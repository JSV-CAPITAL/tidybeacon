# Contributing a cleanup rule

TidyBeacon compiles [the rule catalog](Sources/CoveCore/CleanupRules.swift) into the app. Additions go through source review. No external rule downloads or shell commands are needed.

## Choose a narrow match

Prefer the App Manager-only list in `managerApps` for new named caches. Check the exact case and bundle ID against the app’s packaging metadata. A matching folder must still have a unique, signed installation, a recognized generated layout and a recoverable Trash destination. For sandbox paths, verify the sandbox entitlement and bind both the container and cache parent to the review and recovery receipt. Reject shared, linked, user-created and unknown contents. Test removal, retry and recovery after replacing each owner or directory. Leave other cleanup tools unchanged unless their own checks are verified separately.

* For a desktop app using the existing Chromium cache format, verify its exact Application Support folder and bundle ID and add one `.init("Example", "org.example.Example")` entry to `desktopApps`. This reserves its folder and bundle name from generic cache and log cleanup. App Manager and Advanced Cleanup share the four generated cache subfolders in `desktopPaths`. Verify exact case, helper IDs, cache markers, signed app ownership, protection of shared data, recovery and changed parent directories with disposable fixtures. Named folders alone must remain inspection-only in manual Leftovers. Keep profiles, sessions, cookies and project data out of scope.
* For a package tool, add a `Rule` with a fixed home-relative root, a kind and a complete filename or directory-name match. Avoid overlapping patterns. Check the expected file type and generated contents in [AdvancedStorage](Sources/CoveCore/AdvancedStorage.swift). Keep incomplete downloads separate from complete packages. A filename alone cannot authorize moving a directory.
* Preserve the 30-day cutoff, ignore list, identity and link checks, active-app exclusions and move-time revalidation. Ensure generic cleanup and recovery respect the same boundaries. If the evidence is ambiguous, keep the item protected without a selection.

## Explain and test

Update the kind’s guidance, confidence and [item details](Sources/CoveCore/ItemInsight.swift). Explain what will be lost, what can be recreated and whether a download or rebuild may be needed. Confidence describes match quality, never permission to delete.

Adding a desktop app to the shared `desktopApps` list also enables a local check of its exact older preference plist during manual Advanced Cleanup. The check is limited to 1 MiB files. Unreadable formats and missing registrations are hints only. These findings stay under Protected and out of Smart Cleanup. Never record preference contents.

Add temporary fixture cases to [CleanupRulesTests](Tests/CoveCoreTests/CleanupRulesTests.swift) for a real layout, a lookalike outside the root, a recent or ignored file and a changed or active item at move time. Use synthetic data. Increment `CleanupRules.revision` when changing the catalog.

Revision 6 adds named caches for VSCodium and VSCodium - Insiders from [VSCodium packaging](https://github.com/VSCodium/vscodium/blob/master/prepare_vscode.sh) and Code - OSS from [Code OSS packaging](https://github.com/microsoft/vscode/blob/main/product.json). The catalog uses nameShort and darwinBundleIdentifier. Every generated layout must pass the local checks independently.
