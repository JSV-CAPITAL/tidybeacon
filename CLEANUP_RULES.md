# Contributing a cleanup rule

TidyBeacon compiles [the rule catalog](Sources/CoveCore/CleanupRules.swift) into the app. Additions go through source review. No external rule downloads or shell commands are needed.

## Choose a narrow match

* For a desktop app using the existing Chromium cache format, verify its exact Application Support folder and bundle ID and add one `.init("Example", "org.example.Example")` entry to `desktopApps`. This reserves its folder and bundle name from generic cache and log cleanup. App Manager and Advanced Cleanup share the four generated cache subfolders in `desktopPaths`. Verify exact case, helper IDs, cache markers, signed app ownership, protection of shared data, recovery and changed parent directories with disposable fixtures. Named folders alone must remain inspection-only in manual Leftovers. Keep profiles, sessions, cookies and project data out of scope.
* For a package tool, add a `Rule` with a fixed home-relative root, a kind and a complete filename or directory-name match. Avoid overlapping patterns. Check the expected file type and generated contents in [AdvancedStorage](Sources/CoveCore/AdvancedStorage.swift). Keep incomplete downloads separate from complete packages. A filename alone cannot authorize moving a directory.
* Preserve the 30-day cutoff, ignore list, identity and link checks, active-app exclusions and move-time revalidation. Ensure generic cleanup and recovery respect the same boundaries. If the evidence is ambiguous, keep the item protected without a selection.

## Explain and test

Update the kind’s guidance, confidence and [item details](Sources/CoveCore/ItemInsight.swift). Explain what will be lost, what can be recreated and whether a download or rebuild may be needed. Confidence describes match quality, never permission to delete.

Adding a desktop app also enables a local check of its exact older preference plist during manual Advanced Cleanup. The check is limited to 1 MiB files. Unreadable formats and missing registrations are hints only. These findings stay under Protected and out of Smart Cleanup. Never record preference contents.

Add temporary fixture cases to [CleanupRulesTests](Tests/CoveCoreTests/CleanupRulesTests.swift) for a real layout, a lookalike outside the root, a recent or ignored file and a changed or active item at move time. Use synthetic data. Increment `CleanupRules.revision` when changing the catalog.
