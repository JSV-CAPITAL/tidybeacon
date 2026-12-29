import AppKit
import Darwin
import Foundation

public struct XcodeStorage: Sendable {
    private let home: URL
    private var root: URL { home.appending(path: "Library/Developer/Xcode/DerivedData", directoryHint: .isDirectory) }
    private static let outputs = [
        "Build/Products": "Build products",
        "Build/Intermediates.noindex": "Build intermediates",
        "Index.noindex": "Index",
        "Logs": "Logs"
    ]
    private static let moduleCache = "ModuleCache.noindex"
    private static let age: TimeInterval = 7 * 86_400

    public init() { self.init(home: FileManager.default.homeDirectoryForCurrentUser) }
    init(home: URL) { self.home = home }

    public static func isBusy() -> Bool {
        if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dt.Xcode").isEmpty { return true }
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        check.arguments = ["-x", "Xcode|xcodebuild|swift-build|swift-test"]
        check.standardOutput = FileHandle.nullDevice
        do {
            try check.run()
            check.waitUntilExit()
            return check.terminationReason != .exit || check.terminationStatus != 1
        } catch { return true }
    }

    public func scan(ignoring ignored: IgnoreList = .init()) throws -> (items: [ToolItem], skipped: Int) {
        try Task.checkCancellation()
        if ignored.contains(root) { return ([], 0) }
        if metadata(root) == nil && errno == ENOENT { return ([], 0) }
        guard safeDirectory(root) else { return ([], 1) }
        let directories = try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [], options: .skipsHiddenFiles)
        let cutoff = Date().addingTimeInterval(-Self.age)
        var items = [ToolItem]()
        var skipped = 0
        for directory in directories {
            try Task.checkCancellation()
            let name = directory.lastPathComponent
            let targets: [(URL, String)]
            if name == Self.moduleCache {
                targets = [(directory, "Module cache")]
            } else {
                guard isProject(directory) else { continue }
                targets = Self.outputs.map { path, label in
                    (directory.appending(path: path, directoryHint: .isDirectory), "\(label) · \(name)")
                }
            }
            for (url, label) in targets {
                if ignored.overlaps(url) { continue }
                guard let info = metadata(url) else {
                    if errno != ENOENT { skipped += 1 }
                    continue
                }
                guard TimeInterval(info.st_mtimespec.tv_sec) <= cutoff.timeIntervalSince1970 else { continue }
                guard permitted(url), let item = try ToolItem.capture(url, label: label) else {
                    skipped += 1
                    continue
                }
                if item.modified <= cutoff && (item.bytes ?? 0) > 0 { items.append(item) }
            }
        }
        return (items.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }, skipped)
    }

    public func clean(_ items: [ToolItem], isBusy: @Sendable () -> Bool) -> [ToolReceipt] {
        clean(items, isBusy: isBusy, move: TrashRecovery.moveToTrash)
    }

    func retryCandidate(_ url: URL, now: Date) throws -> ToolItem? {
        guard permitted(url) else { return nil }
        let relative = url.pathComponents.dropFirst(root.pathComponents.count)
        guard let project = relative.first else { return nil }
        let label = project == Self.moduleCache ? "Module cache" :
            Self.outputs[relative.dropFirst().joined(separator: "/")].map { "\($0) · \(project)" }
        guard let label, let item = try ToolItem.capture(url, label: label),
              item.modified <= now.addingTimeInterval(-Self.age), (item.bytes ?? 0) > 0 else { return nil }
        return item
    }

    func clean(_ items: [ToolItem], isBusy: () -> Bool, move: (URL) throws -> URL?) -> [ToolReceipt] {
        items.map { item in
            guard permitted(item.url), item.modified <= Date().addingTimeInterval(-Self.age),
                  item.isCurrent() else {
                return ToolReceipt(item: item, failure: "Folder changed or is no longer eligible. Scan again.")
            }
            guard !isBusy() else {
                return .held(item, .buildBusy)
            }
            do {
                try FileUseChecks.requireIdle(item.url)
                guard permitted(item.url), item.isCurrent() else { return .held(item, .unverified) }
                guard !isBusy() else { return .held(item, .buildBusy) }
                try FileUseChecks.checkCancellation()
                let receipt = try TrashRecovery.recordFolder(item, home: home, move: move)
                return ToolReceipt(item: item, failure: nil, recovery: receipt)
            } catch let reason as FileUseFailure {
                return .held(item, reason)
            } catch {
                if let reason = FileUseFailure.moving(error) { return .held(item, reason) }
                return ToolReceipt(item: item, failure: error.localizedDescription)
            }
        }
    }

    private func safeDirectory(_ dir: URL) -> Bool {
        guard let info = directoryInfo(dir), info.st_uid == getuid(),
              info.st_flags & UInt32(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE) == 0 else { return false }
        return metadata(dir.appending(path: ".git")) == nil && errno == ENOENT
    }

    private func isProject(_ dir: URL) -> Bool {
        let name = dir.lastPathComponent
        guard !name.hasPrefix("."), name.contains("-"), safeDirectory(dir),
              let marker = metadata(dir.appending(path: "info.plist")) else { return false }
        return (marker.st_mode & S_IFMT) == S_IFREG && marker.st_uid == getuid()
    }

    func isOutputPath(_ url: URL) -> Bool {
        let parts = url.pathComponents
        guard url.isFileURL, parts.starts(with: root.pathComponents) else { return false }
        let relative = parts.dropFirst(root.pathComponents.count)
        if relative.count == 1 { return relative.first == Self.moduleCache }
        guard let project = relative.first, !project.hasPrefix("."), project.contains("-") else { return false }
        return Self.outputs[relative.dropFirst().joined(separator: "/")] != nil
    }

    func validParent(of url: URL) -> Bool {
        guard isOutputPath(url), safeDirectory(root) else { return false }
        let relative = url.pathComponents.dropFirst(root.pathComponents.count)
        if relative.count == 1 { return true }
        guard let project = relative.first, isProject(root.appending(component: project, directoryHint: .isDirectory)) else { return false }
        return relative.count == 2 || safeDirectory(url.deletingLastPathComponent())
    }

    private func permitted(_ url: URL) -> Bool { validParent(of: url) && safeDirectory(url) }
}
