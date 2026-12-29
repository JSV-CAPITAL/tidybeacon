import Darwin
import Foundation

public struct AppPlan: Sendable {
    public let apps: [InstalledApp]
    public let isReset: Bool
    public let items: [ToolItem]
    public var isLeftovers: Bool { apps.first?.removed != nil }

    public static func ready(_ apps: [InstalledApp], extras: Set<URL>, isRunning: (String) -> Bool) -> Self? {
        let eligible = apps.filter { $0.readiness(isRunning: isRunning) == .ready }
        let optional = eligible.flatMap(\.extras).map(\.url)
        return AppPlan(eligible, extras: extras.intersection(optional))
    }

    public init?(_ apps: [InstalledApp], extras: Set<URL>, reset: Bool = false) {
        guard !apps.isEmpty, Set(apps.map(\.url)).count == apps.count else { return nil }
        var selected = [ToolItem]()
        for app in apps {
            guard app.blocked == nil else { return nil }
            if app.removed != nil {
                guard apps.count == 1, !reset else { return nil }
            } else {
                guard let bundle = app.bundle else { return nil }
                if reset {
                    guard apps.count == 1 else { return nil }
                } else { selected.append(bundle) }
            }
            selected += (reset ? app.resettable : app.extras).filter { extras.contains($0.url) }
        }
        let bundleCount = reset || apps.first?.removed != nil ? 0 : apps.count
        guard !selected.isEmpty, Set(selected.map(\.url)).count == selected.count,
              selected.count == extras.count + bundleCount
        else { return nil }
        self.apps = apps
        isReset = reset
        items = selected
    }

    public func conflicts(with ignored: IgnoreList) -> Bool {
        apps.contains { ignored.overlaps($0.url) || $0.removed.map { ignored.overlaps($0.url) } == true }
            || items.contains { ignored.overlaps($0.url) }
    }
}

extension Applications {
    public func execute(_ plan: AppPlan, isRunning: @Sendable (String) -> Bool, batch: ToolBatch = .init()) -> [ToolReceipt] {
        execute(plan, isRunning: isRunning, batch: batch, move: TrashRecovery.moveToTrash)
    }

    func execute(_ plan: AppPlan, isRunning: (String) -> Bool, batch: ToolBatch = .init(),
                 move: (URL) throws -> URL?) -> [ToolReceipt] {
        if !plan.isReset && !plan.isLeftovers {
            let picked = Set(plan.items.map(\.url))
            return plan.apps.flatMap { app in
                let extras = Set(app.extras.map(\.url)).intersection(picked)
                return execute(app, extras: extras, isRunning: isRunning, batch: batch, move: move)
            }
        }
        let app = plan.apps[0]
        let allowed = Set(related(app.bundleID, sandboxed: app.recoveryOwner?.sandboxed == true).map(\.0))
        return batch.process(plan.items) { item in
            do {
                guard allowed.contains(item.url),
                      try validExtra(item, app: app, isRunning: isRunning),
                      app.removed?.isCurrent(in: self) ?? (stillInstalled(app) && app.bundle?.isCurrent() == true),
                      !app.isRunning(isRunning), item.isCurrent() else {
                    return ToolReceipt(item: item, failure: "App, ownership or files changed or in use. Kept in place.")
                }
                let recovery = try TrashRecovery.recordAppItem(item, app: app, home: home, validateApp: {
                    !app.isRunning(isRunning) && (app.removed?.isCurrent(in: self) ?? stillInstalled(app))
                }, move: move)
                return ToolReceipt(item: item, failure: nil, recovery: recovery)
            } catch let reason as FileUseFailure {
                return .held(item, reason)
            } catch {
                return ToolReceipt(item: item, failure: error.localizedDescription)
            }
        }
    }
}

// A disappearance from Applications is not evidence of a move to Trash.
public final class AppRemoval: Identifiable, Sendable {
    public let app: InstalledApp
    public let url: URL
    public let id: UUID

    init(app: InstalledApp, url: URL, id: UUID = UUID()) {
        self.app = app
        self.url = url
        self.id = id
    }

    public func isCurrent(in apps: Applications) -> Bool {
        let trash = apps.home.appending(path: ".Trash", directoryHint: .isDirectory)
        guard apps.roots.contains(where: { $0.path == app.url.deletingLastPathComponent().path }),
              directoryInfo(app.url.deletingLastPathComponent()) != nil,
              url.deletingLastPathComponent().path == trash.path,
              let bin = directoryInfo(trash), bin.st_uid == getuid(),
              metadata(app.url) == nil, errno == ENOENT,
              let owner = directoryInfo(url), owner.st_uid == getuid(),
              let trashed = apps.inspect(url), trashed.blocked == nil, trashed.bundleID == app.bundleID,
              trashed.plistStamp == app.plistStamp,
              app.executableStamp == nil || trashed.executableStamp == app.executableStamp else { return false }
        let old = app.directoryStamp
        let current = trashed.directoryStamp
        return current.inode == old.inode && current.device == old.device &&
            current.birth == old.birth && current.birthNanos == old.birthNanos
    }
}

extension Applications {
    func removals(since previous: [InstalledApp], current: [InstalledApp],
                         ignoring ignored: IgnoreList) throws -> [AppRemoval] {
        let installed = Set(current.map { $0.bundleID.lowercased() })
        let missing = previous.filter {
            $0.blocked == nil && !installed.contains($0.bundleID.lowercased()) && !ignored.overlaps($0.url)
        }
        guard !missing.isEmpty else { return [] }
        let trash = home.appending(path: ".Trash", directoryHint: .isDirectory)
        guard !ignored.contains(trash) else { return [] }
        guard let info = directoryInfo(trash), info.st_uid == getuid() else { throw CocoaError(.fileReadNoPermission) }
        let files = try FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: [])
        var found = [AppRemoval]()
        for url in files where url.pathExtension.lowercased() == "app" && !ignored.overlaps(url) {
            try Task.checkCancellation()
            guard let info = metadata(url) else {
                if errno == ENOENT { continue }
                throw CocoaError(.fileReadNoPermission)
            }
            guard let app = missing.first(where: { $0.directoryStamp.inode == info.st_ino && $0.directoryStamp.device == info.st_dev })
            else { continue }
            let removal = AppRemoval(app: app, url: url)
            if removal.isCurrent(in: self) { found.append(removal) }
            else if info.st_mode & S_IFMT == S_IFDIR, inspect(url) == nil { throw CocoaError(.fileReadNoPermission) }
        }
        return found
    }
}
