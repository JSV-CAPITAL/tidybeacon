import Darwin
import Foundation

public struct AppComponents: Sendable {
    public struct Entry: Identifiable, Sendable {
        public var id: URL { url }
        public let url: URL
        public let kind: String
    }

    public let entries: [Entry]
    public let partial: Bool

    // A name or a shared vendor ID alone doesn't establish which app a helper belongs to.
    public init(app: InstalledApp, startup: StartupItems, ignoring ignored: IgnoreList) throws {
        let contents = app.url.appending(path: "Contents", directoryHint: .isDirectory)
        guard !ignored.overlaps(app.url), let root = directoryInfo(app.url), Stamp(root) == app.directoryStamp,
              directoryInfo(contents) != nil else { throw CocoaError(.fileReadNoPermission) }
        let report = try startup.scan()
        var partial = report.skipped > 0 || !report.warnings.isEmpty
        var items = [Entry]()
        for helper in report.items {
            guard let program = helper.program, program.hasPrefix(contents.path + "/"),
                  URL(filePath: program).standardizedFileURL.path == program, !ignored.overlaps(helper.url) else { continue }
            items.append(Entry(url: helper.url, kind: helper.source.rawValue))
        }
        for (folder, suffix, kind) in [
            ("Library/LoginItems", "app", "Login helper"), ("Library/LaunchAgents", "plist", "Embedded agent"),
            ("Library/LaunchDaemons", "plist", "Embedded daemon"), ("XPCServices", "xpc", "XPC service"),
            ("PlugIns", "appex", "App extension"), ("Extensions", "appex", "App extension"),
            ("Library/SystemExtensions", "systemextension", "System extension")
        ] {
            try Task.checkCancellation()
            let dir = contents.appending(path: folder)
            guard let info = directoryInfo(dir) else {
                if errno != ENOENT { partial = true }
                continue
            }
            guard info.st_dev == root.st_dev, info.st_flags & UInt32(SF_DATALESS) == 0,
                  let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [],
                                                                           options: .skipsHiddenFiles)
            else { partial = true; continue }
            for url in files where url.pathExtension.lowercased() == suffix {
                try Task.checkCancellation()
                guard let file = metadata(url), file.st_mode & S_IFMT == (suffix == "plist" ? S_IFREG : S_IFDIR),
                      file.st_dev == root.st_dev, file.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0
                else { partial = true; continue }
                items.append(Entry(url: url, kind: kind))
            }
        }
        guard let end = directoryInfo(app.url), Stamp(end) == app.directoryStamp else { throw CocoaError(.fileReadUnknown) }
        self.partial = partial
        entries = items.sorted { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
    }
}
