import Darwin
import Foundation

public struct InstalledApp: Identifiable, Sendable {
    public var id: URL { url }
    public let url: URL
    public let name: String
    public let bundleID: String
    public let version: String
    public var bytes: Int64? { bundle?.bytes }
    public fileprivate(set) var blocked: String?
    public fileprivate(set) var extras: [ToolItem] = []
    let directoryStamp: Stamp
    let plistStamp: Stamp
    fileprivate var bundle: ToolItem?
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
        var apps: [InstalledApp] = []
        var skipped = 0
        for root in roots {
            try Task.checkCancellation()
            guard let children = try? candidates(in: root, includeHidden: false) else {
                skipped += 1
                continue
            }
            for url in children {
                try Task.checkCancellation()
                guard let app = inspect(url) else { skipped += 1; continue }
                let id = app.bundleID.lowercased()
                if id == "org.diskcove.app" || id == "com.apple" || id.hasPrefix("com.apple.") { continue }
                apps.append(app)
            }
        }
        return (apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }, skipped)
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

    private func inspect(_ url: URL) -> InstalledApp? {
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
        return InstalledApp(url: url, name: url.deletingPathExtension().lastPathComponent, bundleID: id,
                            version: version, blocked: writable ? nil : "You don’t have permission to move this app.",
                            directoryStamp: Stamp(info), plistStamp: stamp)
    }

    private func stillInstalled(_ app: InstalledApp) -> Bool {
        guard roots.contains(where: { $0.path == app.url.deletingLastPathComponent().path }),
              let current = inspect(app.url), current.blocked == nil else { return false }
        return app.bundleID == current.bundleID && app.directoryStamp == current.directoryStamp
            && app.plistStamp == current.plistStamp
    }

    func shared(_ app: InstalledApp) throws -> Bool {
        // Hidden or broken installations can share preferences and privacy decisions.
        for root in roots {
            try Task.checkCancellation()
            guard let copies = try? candidates(in: root, includeHidden: true) else { return true }
            for url in copies where url != app.url {
                try Task.checkCancellation()
                guard let info = metadata(url) else { return true }
                guard info.st_mode & S_IFMT == S_IFDIR else { continue }
                if info.st_flags & UInt32(SF_DATALESS) != 0 { return true }
                do {
                    if let id = try readPlist(url)?.dict["CFBundleIdentifier"] as? String,
                       id.caseInsensitiveCompare(app.bundleID) == .orderedSame { return true }
                } catch { return true }
            }
        }
        return false
    }

    func related(_ id: String) -> [(URL, String)] {
        let library = home.appending(path: "Library", directoryHint: .isDirectory)
        return [
            (library.appending(path: "Caches/\(id)", directoryHint: .isDirectory), "Cache"),
            (library.appending(path: "Logs/\(id)", directoryHint: .isDirectory), "Logs"),
            (library.appending(path: "Preferences/\(id).plist", directoryHint: .notDirectory), "Preferences")
        ]
    }

    public func prepare(_ app: InstalledApp, ignoring ignored: IgnoreList = .init()) throws -> InstalledApp {
        try Task.checkCancellation()
        var review = app
        guard app.blocked == nil else { return app }
        if ignored.overlaps(app.url) {
            review.blocked = "The app or one of its files is on the Ignore List."
            return review
        }
        guard stillInstalled(app), let bundle = try ToolItem.capture(app.url, label: app.name) else {
            review.blocked = "This app changed or couldn’t be inspected. Scan again."
            return review
        }
        review.bundle = bundle
        review.extras = []
        if try shared(app) { return review }
        for (url, label) in related(app.bundleID) {
            try Task.checkCancellation()
            if ignored.overlaps(url) { continue }
            guard directoryInfo(url.deletingLastPathComponent()) != nil,
                  let info = metadata(url), info.st_uid == getuid(),
                  info.st_mode & S_IFMT == (url.hasDirectoryPath ? S_IFDIR : S_IFREG),
                  FileManager.default.isDeletableFile(atPath: url.path),
                  let item = try ToolItem.capture(url, label: label) else { continue }
            review.extras.append(item)
        }
        return review
    }

    public func uninstall(_ app: InstalledApp, extras: Set<URL>,
                          isRunning: @Sendable (String) -> Bool) -> [ToolReceipt] {
        execute(app, extras: extras, isRunning: isRunning) { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    func execute(_ app: InstalledApp, extras: Set<URL>, isRunning: (String) -> Bool,
                 move: (URL) throws -> Void) -> [ToolReceipt] {
        let bundle = app.bundle ?? ToolItem(url: app.url, bytes: nil, label: app.name)
        let selected = app.extras.filter { extras.contains($0.url) }
        let allowed = Set(related(app.bundleID).map(\.0))
        let stale = "App or selection changed. Scan again."
        let running = "Quit \(app.name) before uninstalling."
        var receipts: [ToolReceipt] = []
        for item in [bundle] + selected {
            let failure: String?
            do {
                if item.url == app.url {
                    if app.bundle == nil || app.blocked != nil || extras.count != selected.count
                        || !extras.isSubset(of: allowed) || !stillInstalled(app) || !bundle.isCurrent() {
                        failure = stale
                    } else if isRunning(app.bundleID) {
                        failure = running
                    } else {
                        try move(app.url)
                        failure = nil
                    }
                } else if receipts.first?.failure != nil || metadata(app.url) != nil || errno != ENOENT {
                    failure = "Couldn’t confirm the app was removed. Related files kept."
                } else if try shared(app) || isRunning(app.bundleID) || !item.isCurrent() {
                    failure = "Related item changed or is in use. Kept in place."
                } else {
                    try move(item.url)
                    failure = nil
                }
            } catch {
                failure = error.localizedDescription
            }
            receipts.append(ToolReceipt(item: item, failure: failure))
        }
        return receipts
    }
}
