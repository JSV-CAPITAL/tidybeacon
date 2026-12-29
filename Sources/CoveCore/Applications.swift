import AppKit
import Darwin
import Foundation

public struct InstalledApp: Identifiable, Sendable {
    public var id: URL { url }
    public let url: URL
    public let name: String
    public let bundleID: String
    public let version: String
    public let declaresSparkle: Bool
    public var bytes: Int64? { bundle?.bytes ?? readOnlyBytes }
    fileprivate var readOnlyBytes: Int64?
    public fileprivate(set) var blocked: String?
    fileprivate var unavailable = false

    public enum Readiness: String, CaseIterable, Sendable {
        case ready = "Ready", running = "Running", protected = "Protected", unavailable = "Unavailable"
    }

    public func readiness(isRunning: (String) -> Bool) -> Readiness {
        if unavailable { return .unavailable }
        if blocked != nil { return .protected }
        guard removed == nil, bundle != nil else { return .unavailable }
        return self.isRunning(isRunning) ? .running : .ready
    }
    public fileprivate(set) var extras: [ToolItem] = []
    public fileprivate(set) var protectedData: [ToolItem] = []
    public fileprivate(set) var sharedData = false
    public var footprint: Int64? {
        CleanupOutcome.total([bytes] + extras.map(\.bytes) + protectedData.map(\.bytes))
    }
    public var storageBreakdown: [(name: String, bytes: Int64?)] {
        var rows: [(String, Int64?)] = []
        if removed == nil { rows.append(("App", bytes)) }
        for name in ["Caches", "Logs", "Preferences"] {
            let items = extras.filter { item in
                let folder = item.url.deletingLastPathComponent().lastPathComponent
                return name == "Caches" ? !["Logs", "Preferences"].contains(folder) : folder == name
            }
            if !items.isEmpty { rows.append((name, CleanupOutcome.total(items.map(\.bytes)))) }
        }
        if !protectedData.isEmpty { rows.append(("Protected", CleanupOutcome.total(protectedData.map(\.bytes)))) }
        return rows
    }

    public func isRunning(_ check: (String) -> Bool) -> Bool {
        CleanupRules.running(bundleID, check: check)
    }

    static func retryReference(url: URL, bundleID: String, directory: Stamp, plist: Stamp, executable: Stamp? = nil) -> Self {
        Self(url: url, name: url.deletingPathExtension().lastPathComponent, bundleID: bundleID,
             version: "", declaresSparkle: false, directoryStamp: directory, plistStamp: plist, executableStamp: executable)
    }

    public fileprivate(set) var resettable: [ToolItem] = []
    let directoryStamp: Stamp
    let plistStamp: Stamp
    fileprivate(set) var executableStamp: Stamp?
    fileprivate(set) var bundle: ToolItem?
    fileprivate(set) var cacheParents = [URL: (support: Stamp, parent: Stamp)]()
    fileprivate(set) var recoveryOwner: AppRecovery?
    public fileprivate(set) var recoveryPaths = Set<URL>()
    public fileprivate(set) var recoveryIssue: String?
    public fileprivate(set) var removed: AppRemoval?
}

// Protected entries never become InstalledApp values, even in the update and removal pipelines.
public struct ProtectedApp: Identifiable, Sendable {
    public let id: URL
    public let bundleID: String?
    public var reason: String {
        bundleID == nil ? "macOS system alias. The link was left unopened." :
            "iPhone or iPad app. Its Mac background components aren’t inspected."
    }
}

/// Transient, local-only inventory details. Never stored in update or protection history.
public struct AppInventoryCoverage: Sendable {
    public fileprivate(set) var protectedApps = [ProtectedApp]()
    public fileprivate(set) var readOnly = [BackgroundIssue]()
    public fileprivate(set) var excluded = [BackgroundIssue]()
    public fileprivate(set) var issues = [BackgroundIssue]()

    mutating func invalidate(_ url: URL) {
        readOnly.removeAll { $0.url == url }
        issues.append(.init(url: url, reason: "Installation changed or disappeared. Check again after updates finish."))
    }
}

struct AppInventory: Sendable {
    var apps = [InstalledApp]()
    var coverage = AppInventoryCoverage()
    var skipped: Int { coverage.issues.count }
}

public struct Applications: Sendable {
    let home: URL
    let roots: [URL]

    public init() {
        self.init(home: FileManager.default.homeDirectoryForCurrentUser,
                  applications: URL(fileURLWithPath: "/Applications", isDirectory: true))
    }

    init(home: URL, applications: URL) {
        self.home = home
        roots = [applications, home.appending(path: "Applications", directoryHint: .isDirectory)]
    }

    private func candidates(in root: URL, includeHidden: Bool) throws -> [URL] {
        if metadata(root) == nil && errno == ENOENT { return [] }
        guard directoryInfo(root) != nil else { throw CocoaError(.fileReadNoPermission) }
        return try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [], options: includeHidden ? [] : .skipsHiddenFiles
        ).filter { $0.pathExtension.lowercased() == "app" }
    }

    public func scan() throws -> (apps: [InstalledApp], skipped: Int) {
        let inventory = try scan(in: roots)
        return (inventory.apps, inventory.skipped)
    }

    private func vendorFolder(_ url: URL, under base: stat) -> Bool {
        guard url.pathExtension.lowercased() != "app", !url.lastPathComponent.hasPrefix("."),
              let info = metadata(url), info.st_mode & S_IFMT == S_IFDIR, info.st_dev == base.st_dev,
              info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0 else { return false }
        return (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage == false
    }

    private static let vendorReason = "Inside an application subfolder. Use the publisher’s tools to make changes."

    /// A review may observe an updated version in a vendor folder. This never grants mutation eligibility.
    func observedCopy(of app: InstalledApp) -> InstalledApp? {
        let parent = app.url.deletingLastPathComponent()
        let nested = !roots.contains { $0.path == parent.path }
        if nested {
            guard roots.contains(where: { $0.path == parent.deletingLastPathComponent().path }),
                  let base = directoryInfo(parent.deletingLastPathComponent()), vendorFolder(parent, under: base)
            else { return nil }
        }
        guard var current = inspect(app.url), current.bundleID == app.bundleID else { return nil }
        if nested { current.blocked = Self.vendorReason }
        return current
    }

    func unchangedForReview(_ app: InstalledApp) -> Bool {
        guard let current = observedCopy(of: app) else { return false }
        return current.blocked == app.blocked && current.sameInstallation(as: app)
    }

    /// Review only visible local vendor folders. Hidden update staging directories are never installation roots.
    private func vendorLocations(in root: URL, ignoring ignored: IgnoreList,
                                 excluded: inout [BackgroundIssue]) throws -> [URL] {
        if ignored.contains(root) || (metadata(root) == nil && errno == ENOENT) { return [] }
        guard let base = directoryInfo(root) else { throw CocoaError(.fileReadNoPermission) }
        let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [],
                                                                   options: .skipsHiddenFiles)
        var locations = [URL]()
        for url in entries {
            try Task.checkCancellation()
            guard !roots.contains(url), vendorFolder(url, under: base) else { continue }
            if ignored.contains(url) {
                excluded.append(BackgroundIssue(url: url, reason: "Folder on the Ignore List."))
            } else {
                locations.append(url)
            }
        }
        return locations
    }

    /// All review tools share this scope. Mutation and ownership checks keep their own stricter rules.
    func inventory(ignoring ignored: IgnoreList) throws -> AppInventory {
        var locations = roots
        var excluded = [BackgroundIssue]()
        for root in roots {
            // The root read below reports inaccessible locations, even when no subfolder can be listed.
            locations += (try? vendorLocations(in: root, ignoring: ignored, excluded: &excluded)) ?? []
        }
        var result = try scan(in: locations, ignoring: ignored)
        result.coverage.excluded += excluded
        return result
    }

    func scan(in locations: [URL], ignoring ignored: IgnoreList = .init()) throws -> AppInventory {
        var result = AppInventory()
        for root in locations {
            try Task.checkCancellation()
            if ignored.contains(root) {
                result.coverage.excluded.append(.init(url: root, reason: "Folder on the Ignore List."))
                continue
            }
            guard let children = try? candidates(in: root, includeHidden: false) else {
                result.coverage.issues.append(.init(url: root, reason: "Couldn’t safely read this applications folder. Check access and retry."))
                continue
            }
            for url in children {
                try Task.checkCancellation()
                if ignored.overlaps(url) {
                    result.coverage.excluded.append(.init(url: url, reason: "This app or one of its files is on the Ignore List."))
                    continue
                }
                guard var app = inspect(url) else {
                    if let protected = protectedApp(url) {
                        result.coverage.protectedApps.append(protected)
                        continue
                    }
                    let reason: String
                    if let info = metadata(url), info.st_mode & S_IFMT != S_IFDIR {
                        reason = "Linked or non-directory app. Only local app folders are inspected."
                    } else if let info = directoryInfo(url), info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0,
                              (try? readPlist(url)) == nil {
                        reason = "Standard app metadata is missing or unreadable."
                    } else {
                        reason = "Couldn’t verify this app’s bundle, identifier or executable."
                    }
                    result.coverage.issues.append(.init(url: url, reason: reason))
                    continue
                }
                let id = app.bundleID.lowercased()
                if Self.isReserved(id) {
                    result.coverage.excluded.append(.init(url: url, reason: id == "org.diskcove.app" ?
                        "TidyBeacon manages its own updates." : "Reserved Apple identifier."))
                    continue
                }
                if !roots.contains(root) {
                    app.blocked = Self.vendorReason
                }
                if let reason = app.blocked { result.coverage.readOnly.append(.init(url: url, reason: reason)) }
                result.apps.append(app)
            }
        }
        result.apps.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        result.coverage.protectedApps.sort { $0.id.path.localizedStandardCompare($1.id.path) == .orderedAscending }
        return result
    }

    func readPlist(_ url: URL, wrapped: Bool = false) throws -> (dict: [String: Any], stamp: Stamp)? {
        // Read the actual plist again on each check. Bundle can cache an older installation.
        let plist = url.appending(path: wrapped ? "Info.plist" : "Contents/Info.plist")
        let fd = plist.withUnsafeFileSystemRepresentation {
            $0.map { Darwin.open($0, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw CocoaError(.fileReadNoPermission)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var raw = stat()
        guard fstat(fd, &raw) == 0, raw.st_mode & S_IFMT == S_IFREG, raw.st_size > 0, raw.st_size <= 8_388_608,
              let bytes = try handle.read(upToCount: Int(raw.st_size)), bytes.count == raw.st_size,
              let dict = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any]
        else { throw CocoaError(.fileReadCorruptFile) }
        return (dict, Stamp(raw))
    }

    // Ownership needs even a minimal identifier. Excluding a bundle from coverage requires
    // further proof of an actual mobile app below. Never resolve the WrappedBundle shortcut.
    func wrappedBundle(_ url: URL) throws -> (url: URL, dict: [String: Any])? {
        guard let outer = directoryInfo(url), outer.st_flags & UInt32(SF_DATALESS) == 0,
              metadata(url.appending(path: "Contents")) == nil, errno == ENOENT else { return nil }
        let wrapper = url.appending(path: "Wrapper", directoryHint: .isDirectory)
        guard let directory = directoryInfo(wrapper) else {
            if errno == ENOENT { return nil }
            throw CocoaError(.fileReadNoPermission)
        }
        guard directory.st_dev == outer.st_dev, directory.st_flags & UInt32(SF_DATALESS) == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        let bundles = try FileManager.default.contentsOfDirectory(at: wrapper, includingPropertiesForKeys: [])
            .filter { $0.pathExtension.lowercased() == "app" }
        guard bundles.count == 1, let inner = bundles.first,
              let info = directoryInfo(inner), info.st_dev == outer.st_dev, info.st_flags & UInt32(SF_DATALESS) == 0,
              let plist = try readPlist(inner, wrapped: true),
              metadata(inner.appending(path: "Info.plist")).map(Stamp.init) == plist.stamp,
              directoryInfo(inner).map(Stamp.init) == Stamp(info),
              directoryInfo(wrapper).map(Stamp.init) == Stamp(directory),
              directoryInfo(url).map(Stamp.init) == Stamp(outer) else { throw CocoaError(.fileReadCorruptFile) }
        return (inner, plist.dict)
    }

    private func protectedApp(_ url: URL) -> ProtectedApp? {
        guard let info = metadata(url), info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0 else { return nil }
        if info.st_mode & S_IFMT == S_IFLNK {
            guard let raw = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path),
                  Leftovers.systemAlias(url.path, owner: info.st_uid, destination: raw),
                  metadata(url).map(Stamp.init) == Stamp(info) else { return nil }
            return ProtectedApp(id: url, bundleID: nil)
        }
        guard info.st_mode & S_IFMT == S_IFDIR, let inner = try? wrappedBundle(url),
              inner.dict["CFBundlePackageType"] as? String == "APPL",
              inner.dict["CFBundleSupportedPlatforms"] as? [String] == ["iPhoneOS"],
              inner.dict["DTPlatformName"] == nil || inner.dict["DTPlatformName"] as? String == "iphoneos",
              let id = inner.dict["CFBundleIdentifier"] as? String,
              id.wholeMatch(of: /[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+/) != nil,
              let name = inner.dict["CFBundleExecutable"] as? String, !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.utf8.contains(0),
              directoryInfo(inner.url) != nil,
              let binary = metadata(inner.url.appending(component: name, directoryHint: .notDirectory)),
              binary.st_mode & S_IFMT == S_IFREG, binary.st_mode & 0o111 != 0, binary.st_dev == info.st_dev,
              binary.st_flags & UInt32(SF_DATALESS) == 0, directoryInfo(url).map(Stamp.init) == Stamp(info)
        else { return nil }
        return ProtectedApp(id: url, bundleID: id)
    }

    static func isReserved(_ bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        return id == "org.diskcove.app" || id == "com.apple" || id.hasPrefix("com.apple.")
    }

    func inspect(_ url: URL) -> InstalledApp? {
        guard let info = metadata(url), info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0,
              directoryInfo(url) != nil, let (dict, stamp) = try? readPlist(url),
              dict["CFBundlePackageType"] as? String == "APPL",
              let id = dict["CFBundleIdentifier"] as? String,
              id.wholeMatch(of: /[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+/) != nil,
              let binary = dict["CFBundleExecutable"] as? String, !binary.contains("/"),
              directoryInfo(url.appending(path: "Contents/MacOS")) != nil,
              let executable = metadata(url.appending(path: "Contents/MacOS").appending(component: binary)),
              executable.st_mode & S_IFMT == S_IFREG, executable.st_mode & 0o111 != 0 else { return nil }

        let writable = info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) == 0
            && FileManager.default.isDeletableFile(atPath: url.path)
        let version = dict["CFBundleShortVersionString"] as? String ?? dict["CFBundleVersion"] as? String ?? ""
        // A publisher-controlled URL is a hint. Never contact it or load code from the app.
        let feed = (dict["SUFeedURL"] as? String).flatMap { URL(string: $0) }
        return InstalledApp(url: url, name: url.deletingPathExtension().lastPathComponent, bundleID: id,
                            version: version, declaresSparkle: feed?.scheme == "https" && feed?.host?.isEmpty == false,
                            blocked: writable ? nil : "You don’t have permission to move this app.",
                            directoryStamp: Stamp(info), plistStamp: stamp, executableStamp: Stamp(executable))
    }

    func stillInstalled(_ app: InstalledApp) -> Bool {
        guard roots.contains(where: { $0.path == app.url.deletingLastPathComponent().path }),
              let current = inspect(app.url), current.blocked == nil else { return false }
        return app.bundleID == current.bundleID && app.directoryStamp == current.directoryStamp
            && app.plistStamp == current.plistStamp
            && (app.executableStamp == nil || app.executableStamp == current.executableStamp)
    }

    func shared(_ app: InstalledApp) throws -> Bool {
        // Repeat at mutation, independent of the Ignore List. Hidden or broken apps can still own data.
        var locations = roots
        var excluded = [BackgroundIssue]()
        for root in roots {
            try Task.checkCancellation()
            guard let folders = try? vendorLocations(in: root, ignoring: .init(), excluded: &excluded) else { return true }
            locations += folders
        }
        for root in locations {
            try Task.checkCancellation()
            guard let copies = try? candidates(in: root, includeHidden: true) else { return true }
            for url in copies where url != app.url {
                try Task.checkCancellation()
                guard let info = metadata(url) else { return true }
                guard info.st_mode & S_IFMT == S_IFDIR else { continue }
                if info.st_flags & UInt32(SF_DATALESS) != 0 { return true }
                do {
                    let dictionary = try readPlist(url)?.dict ?? wrappedBundle(url)?.dict
                    if let id = dictionary?["CFBundleIdentifier"] as? String,
                       id.caseInsensitiveCompare(app.bundleID) == .orderedSame { return true }
                } catch { return true }
            }
        }
        return false
    }

    func related(_ id: String, includeNamed: Bool = true, sandboxed: Bool = false) -> [(URL, String, reset: Bool)] {
        let library = home.appending(path: "Library", directoryHint: .isDirectory)
        var items: [(URL, String, reset: Bool)] = [
            (library.appending(path: "Caches/\(id)", directoryHint: .isDirectory), "Cache", reset: true),
            (library.appending(path: "Logs/\(id)", directoryHint: .isDirectory), "Logs", reset: false),
            (library.appending(path: "Preferences/\(id).plist", directoryHint: .notDirectory), "Preferences", reset: true)
        ]
        items += CleanupRules.desktopPaths.map { (supportFolder(id).appending(path: $0.0, directoryHint: .isDirectory), $0.1, true) }
        guard includeNamed else { return items }
        let rule = CleanupRules.desktopApp(id)
        if let rule {
            items += rule.caches(in: home).map { ($0.url, $0.label, true) }
        }
        if sandboxed, Leftovers(apps: self).permitted(id) {
            let base = library.appending(path: "Containers/\(id)/Data/Library", directoryHint: .isDirectory)
            var roots = ["Caches", "Caches/\(id)", "Application Support/\(id)"]
            if let rule { roots.append("Application Support/\(rule.folder)") }
            for root in roots {
                for (path, label) in CleanupRules.desktopPaths {
                    items.append((base.appending(path: "\(root)/\(path)", directoryHint: .isDirectory), "Sandbox · \(label)", true))
                }
            }
        }
        return items
    }

    // Inspect names during the existing no-follow walk. Never launch code supplied by the bundle.
    private static func requiresPublisherRemoval(_ url: URL, _ info: stat) -> Bool {
        let name = url.lastPathComponent.lowercased()
        if ["launchdaemons", "privilegedhelpertools", "systemextensions"].contains(name) { return true }
        if name.hasSuffix(".systemextension") || name.hasSuffix(".dext") || name.hasSuffix(".kext") { return true }
        guard name.contains("uninstall") else { return false }
        if name.hasSuffix(".app") || name.hasSuffix(".pkg") { return true }
        guard ["MacOS", "Resources"].contains(url.deletingLastPathComponent().lastPathComponent) else { return false }
        return name == "uninstall" || name == "uninstaller" || name.hasSuffix(".sh") || name.hasSuffix(".command")
            || (info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o111 != 0)
    }

    public func prepare(_ app: InstalledApp, ignoring ignored: IgnoreList = .init()) throws -> InstalledApp {
        try Task.checkCancellation()
        var review = app
        guard app.blocked == nil else { return app }
        if ignored.overlaps(app.url) {
            review.blocked = "The app or one of its files is on the Ignore List."
            return review
        }
        guard stillInstalled(app), let plist = try readPlist(app.url), plist.stamp == app.plistStamp else {
            review.unavailable = true
            review.blocked = "This app changed or couldn’t be inspected. Scan again."
            return review
        }
        var manual = plist.dict["SMPrivilegedExecutables"] != nil
        let bundle = try ToolItem.capture(app.url, label: app.name) { url, info in
            manual = manual || Self.requiresPublisherRemoval(url, info)
            return !manual
        }
        if manual {
            review.blocked = "This app appears to include a system component or an uninstaller. Follow the publisher’s removal instructions."
            return review
        }
        guard let bundle else {
            review.unavailable = true
            review.blocked = "This app changed or couldn’t be inspected. Scan again."
            return review
        }
        review.bundle = bundle
        return try collect(review, ignoring: ignored)
    }

    // Measuring never creates a removal plan or reusable selection.
    func measure(_ app: InstalledApp, ignoring ignored: IgnoreList, bundleSize: Int64? = nil) throws -> InstalledApp {
        guard !ignored.overlaps(app.url), var review = inspect(app.url),
              review.sameInstallation(as: app) else {
            var changed = app
            changed.unavailable = true
            changed.blocked = "This app changed or couldn’t be inspected. Scan again."
            return changed
        }
        review.blocked = app.blocked
        review.readOnlyBytes = try bundleSize ?? ToolItem.allocatedSize(app.url)
        return try collect(review, ignoring: ignored, measureOnly: true)
    }

    public func managerReview(_ app: InstalledApp, ignoring ignored: IgnoreList) throws -> InstalledApp {
        if app.blocked != nil { return try measure(app, ignoring: ignored) }
        return try prepare(app, ignoring: ignored)
    }

    public func managerReviews(_ apps: [InstalledApp], ignoring ignored: IgnoreList) throws -> [InstalledApp] {
        try apps.map { app in
            try Task.checkCancellation()
            do { return try managerReview(app, ignoring: ignored) }
            catch is CancellationError { throw CancellationError() }
            catch {
                var failed = app
                failed.unavailable = true
                failed.blocked = "Couldn’t verify this app. Check access and scan again."
                return failed
            }
        }
    }

    public func prepare(_ removal: AppRemoval, ignoring ignored: IgnoreList) throws -> InstalledApp {
        guard !ignored.overlaps(removal.app.url), !ignored.overlaps(removal.url),
              removal.isCurrent(in: self) else { throw CocoaError(.fileReadNoSuchFile) }
        var review = removal.app
        review.removed = removal
        review.bundle = nil
        return try collect(review, ignoring: ignored)
    }

    func sharesData(_ app: InstalledApp) throws -> Bool {
        let id = app.bundleID.lowercased()
        let inventory = Leftovers(apps: self)
        guard inventory.permitted(id) || CleanupRules.desktopApp(app.bundleID) != nil else { return true }
        let other = try inventory.installedIdentifiers(except: app.url)
        if other.contains(where: { $0 == id || $0.hasPrefix(id + ".") || id.hasPrefix($0 + ".") }) { return true }
        // Isolated inventories must not consult the host's Launch Services database.
        guard home.path == FileManager.default.homeDirectoryForCurrentUser.path else { return false }
        return NSWorkspace.shared.urlsForApplications(withBundleIdentifier: app.bundleID).contains {
            $0.path != app.url.path && $0.path != app.removed?.url.path
                && !AppRemoval(app: app, url: $0).isCurrent(in: self)
        }
    }

    private func collect(_ app: InstalledApp, ignoring ignored: IgnoreList, measureOnly: Bool = false) throws -> InstalledApp {
        var review = app
        review.extras = []
        review.cacheParents = [:]
        review.resettable = []
        review.protectedData = []
        review.recoveryPaths = []
        review.sharedData = measureOnly ? false : (try? sharesData(app)) ?? true
        try Task.checkCancellation()
        if !measureOnly {
            (review.recoveryOwner, review.recoveryIssue) = try AppRecovery.assess(review, in: self)
            if review.recoveryOwner != nil, app.removed == nil { review.recoveryPaths.insert(app.url) }
        }
        let id = app.bundleID
        let library = home.appending(path: "Library", directoryHint: .isDirectory)
        let direct = Leftovers(apps: self).permitted(id)
        let candidates = related(id, sandboxed: review.recoveryOwner?.sandboxed == true)
        for (url, label, resettable) in candidates where !ignored.overlaps(url) {
            let needsOwner = requiresOwner(url, id: id)
            if !measureOnly, !review.sharedData, (needsOwner ? review.recoveryOwner != nil : direct),
               let item = try captureExtra(url, id: id, label: label) {
                if inCacheRoot(url) {
                    guard let support = directoryInfo(supportRoot(of: url)),
                          let parent = directoryInfo(url.deletingLastPathComponent()) else { continue }
                    review.cacheParents[url] = (Stamp(support), Stamp(parent))
                }
                if let owner = review.recoveryOwner, item.recoveryTree != nil,
                   owner.destination(item.url.path, home: home) != nil,
                   directoryInfo(item.url.deletingLastPathComponent())?.st_uid == getuid(),
                   item.url.hasDirectoryPath || metadata(item.url).map(FileItem.eligible) == true {
                    review.recoveryPaths.insert(item.url)
                } else if needsOwner { continue }
                review.extras.append(item)
                if resettable { review.resettable.append(item) }
            } else if !inCacheRoot(url) {
                guard directoryInfo(url.deletingLastPathComponent()) != nil, metadata(url) != nil else {
                    if errno != ENOENT { review.protectedData.append(ToolItem(url: url, bytes: nil, label: label)) }
                    continue
                }
                review.protectedData.append(ToolItem(url: url, bytes: try ToolItem.allocatedSize(url), label: label))
            }
        }
        var protected = [("Application Support/\(id)", "Application Support"),
                         ("Containers/\(id)", "Sandbox container"),
                         ("HTTPStorages/\(id)", "HTTP storage"),
                         ("WebKit/\(id)", "Web data"),
                         ("Saved Application State/\(id).savedState", "Saved state")]
        if let rule = CleanupRules.desktopApp(id) {
            protected.append(("Application Support/\(rule.folder)", "\(rule.folder) · Application Support"))
        }
        for (relative, label) in protected {
            try Task.checkCancellation()
            let url = library.appending(path: relative, directoryHint: .isDirectory)
            guard !ignored.overlaps(url) else { continue }
            guard let info = directoryInfo(url) else {
                if errno != ENOENT { review.protectedData.append(ToolItem(url: url, bytes: nil, label: label)) }
                continue
            }
            var size = info.st_uid == getuid() && info.st_dev == directoryInfo(home)?.st_dev ? try ToolItem.allocatedSize(url) : nil
            if inCacheRoot(url), let total = size {
                let offered = review.extras.filter { inCacheRoot($0.url) && supportRoot(of: $0.url) == url }.reduce(0) { $0 + ($1.bytes ?? 0) }
                size = offered <= total ? total - offered : nil
            }
            review.protectedData.append(ToolItem(url: url, bytes: size, label: label))
        }
        return review
    }

    func extraIdentifier(_ url: URL) -> String {
        if inCacheRoot(url) {
            return url.pathComponents.dropFirst(home.pathComponents.count + 2).first ?? ""
        }
        return url.hasDirectoryPath ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
    }

    private func inContainer(_ url: URL) -> Bool {
        url.pathComponents.starts(with: home.appending(path: "Library/Containers").pathComponents)
    }

    func inCacheRoot(_ url: URL) -> Bool {
        inContainer(url) || url.pathComponents.starts(with: home.appending(path: "Library/Application Support").pathComponents)
    }

    func requiresOwner(_ url: URL, id: String) -> Bool {
        inContainer(url) || (inCacheRoot(url) && extraIdentifier(url) != id)
    }

    func supportFolder(_ id: String) -> URL {
        home.appending(path: "Library/Application Support/\(id)", directoryHint: .isDirectory)
    }

    func supportRoot(of url: URL) -> URL {
        inContainer(url) ? home.appending(path: "Library/Containers/\(extraIdentifier(url))", directoryHint: .isDirectory)
                         : supportFolder(extraIdentifier(url))
    }

    // Finder can rename a cache in Trash. Validate its contents against the original
    // cache kind, and require the same app-specific support folder on return.
    func cacheSupport(_ original: URL, contentsAt url: URL, id: String) -> stat? {
        let support = supportRoot(of: original)
        let parent = original.deletingLastPathComponent()
        let container = inContainer(original)
        guard inCacheRoot(original), related(id, sandboxed: container).contains(where: { $0.0 == original }),
              AdvancedStorage(home: home).safe(parent, privateFolders: container),
              let folder = directoryInfo(url), folder.st_uid == getuid(),
              let owner = directoryInfo(support), owner.st_uid == getuid(), owner.st_dev == folder.st_dev,
              let direct = directoryInfo(parent), direct.st_uid == getuid(), direct.st_dev == folder.st_dev,
              owner.st_mode & 0o022 == 0, direct.st_mode & 0o022 == 0,
              metadata(support.appending(path: ".git")) == nil, errno == ENOENT,
              metadata(parent.appending(path: ".git")) == nil, errno == ENOENT,
              let children = try? FileManager.default.contentsOfDirectory(atPath: url.path),
              children.contains("index") else { return nil }
        // The additional App Manager paths must be eligible for same-volume recovery.
        if container || (extraIdentifier(original) != id && !CleanupRules.desktopApps.contains(where: { $0.bundle == id })) {
            let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
            guard let trash = directoryInfo(bin), trash.st_uid == getuid(), trash.st_dev == folder.st_dev,
                  trash.st_mode & 0o022 == 0, FileManager.default.isWritableFile(atPath: bin.path) else { return nil }
        }
        if original.lastPathComponent == "GPUCache" {
            guard children.contains("data_0"), children.allSatisfy({
                $0.wholeMatch(of: /index|data_[0-3]|f_[a-f0-9]{6}/) != nil
                && metadata(url.appending(component: $0)).map({ $0.st_mode & S_IFMT == S_IFREG }) == true
            }) else { return nil }
        } else {
            let index = url.appending(path: "index-dir", directoryHint: .isDirectory)
            guard directoryInfo(index) != nil,
                  (try? FileManager.default.contentsOfDirectory(atPath: index.path)) == ["the-real-index"],
                  metadata(index.appending(path: "the-real-index")).map({ $0.st_mode & S_IFMT == S_IFREG }) == true,
                  children.allSatisfy({ child in
                      child == "index-dir" || (child.wholeMatch(of: /index|[a-f0-9]{16}_[01s]/) != nil
                          && metadata(url.appending(component: child)).map({ $0.st_mode & S_IFMT == S_IFREG }) == true)
                  }) else { return nil }
        }
        return owner
    }

    func captureExtra(_ url: URL, id: String, label: String) throws -> ToolItem? {
        guard directoryInfo(url.deletingLastPathComponent()) != nil, let info = metadata(url),
              info.st_mode & S_IFMT == (url.hasDirectoryPath ? S_IFDIR : S_IFREG),
              FileManager.default.isDeletableFile(atPath: url.path),
              !inCacheRoot(url) || cacheSupport(url, contentsAt: url, id: id) != nil else { return nil }
        let structured = inCacheRoot(url)
        return try ToolItem.capture(url, label: label) { child, entry in
            guard !structured || entry.st_mode & 0o022 == 0 else { return false }
            if child != url && !structured {
                guard !Kind.protectedCacheEntry(child),
                      !["documents", "keychains", "credentials", "cookies", "login data", "passwords",
                        "local storage", "indexeddb", "web data"].contains(child.lastPathComponent.lowercased()) else { return false }
            }
            let type = entry.st_mode & S_IFMT
            return entry.st_uid == getuid() && (type == S_IFDIR || (type == S_IFREG && entry.st_nlink == 1))
        }
    }

    func validExtra(_ item: ToolItem, app: InstalledApp, isRunning: (String) -> Bool) throws -> Bool {
        guard !app.isRunning(isRunning) else { return false }
        try FileUseChecks.requireIdle(item.url, regularFile: !item.url.hasDirectoryPath)
        guard try !sharesData(app), try captureExtra(item.url, id: app.bundleID, label: item.label) == item else { return false }
        try FileUseChecks.checkCancellation()
        return !app.isRunning(isRunning)
    }

    public func uninstall(_ app: InstalledApp, extras: Set<URL>,
                          isRunning: @Sendable (String) -> Bool, batch: ToolBatch = .init()) -> [ToolReceipt] {
        execute(app, extras: extras, isRunning: isRunning, batch: batch, move: TrashRecovery.moveToTrash)
    }

    func execute(_ app: InstalledApp, extras: Set<URL>, isRunning: (String) -> Bool, batch: ToolBatch = .init(),
                 move: (URL) throws -> URL?) -> [ToolReceipt] {
        let bundle = app.bundle ?? ToolItem(url: app.url, bytes: nil, label: app.name)
        let selected = app.extras.filter { extras.contains($0.url) }
        let allowed = Set(related(app.bundleID, sandboxed: app.recoveryOwner?.sandboxed == true).map(\.0))
        let stale = "App or selection changed. Scan again."
        let running = "Quit \(app.name) before uninstalling."
        var receipts: [ToolReceipt] = []
        for item in [bundle] + selected {
            if batch.shouldStop() { break }
            let failure: String?
            var useFailure: FileUseFailure?
            var recovery: TrashRecovery?
            do {
                if item.url == app.url {
                    if app.bundle == nil || app.blocked != nil || app.removed != nil || extras.count != selected.count
                        || !extras.isSubset(of: allowed) || !stillInstalled(app) || !bundle.isCurrent() {
                        failure = stale
                    } else if app.isRunning(isRunning) {
                        failure = running
                    } else {
                        try FileUseChecks.requireIdle(bundle.url)
                        guard bundle.isCurrent() else { throw CocoaError(.fileReadUnknown) }
                        recovery = try TrashRecovery.recordAppItem(bundle, app: app, home: home, validateApp: {
                            !app.isRunning(isRunning) && stillInstalled(app)
                        }, move: move)
                        failure = nil
                    }
                } else if receipts.first?.failure != nil || metadata(app.url) != nil || errno != ENOENT {
                    failure = "Couldn’t confirm the app was removed. Related files kept."
                } else if try !validExtra(item, app: app, isRunning: isRunning) || metadata(app.url) != nil || errno != ENOENT {
                    failure = "Related item changed or is in use. Kept in place."
                } else {
                    recovery = try TrashRecovery.recordAppItem(item, app: app, home: home, movedApp: receipts.first?.recovery?.trashed, validateApp: {
                        !app.isRunning(isRunning) && metadata(app.url) == nil && errno == ENOENT
                    }, move: move)
                    failure = nil
                }
            } catch {
                failure = error.localizedDescription
                useFailure = error as? FileUseFailure
            }
            let receipt = ToolReceipt(item: item, failure: failure, recovery: recovery, fileUseFailure: useFailure)
            receipts.append(receipt)
            batch.record(receipt)
        }
        return receipts
    }
}
