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
    let issues: [BackgroundIssue]

    // A name or a shared vendor ID alone doesn't establish which app a helper belongs to.
    public init(app: InstalledApp, startup: StartupItems, ignoring ignored: IgnoreList) throws {
        let report = try startup.scan()
        try self.init(app: app, report: report, ignoring: ignored, partial: report.skipped > 0 || !report.warnings.isEmpty)
    }

    init(app: InstalledApp, report: StartupReport, ignoring ignored: IgnoreList, partial: Bool = false) throws {
        let contents = app.url.appending(path: "Contents", directoryHint: .isDirectory)
        guard !ignored.overlaps(app.url), let root = directoryInfo(app.url), Stamp(root) == app.directoryStamp,
              directoryInfo(contents) != nil else { throw CocoaError(.fileReadNoPermission) }
        var issues = [BackgroundIssue]()
        var items = [Entry]()
        for helper in report.items {
            guard let program = helper.program, program.hasPrefix(contents.path + "/"),
                  URL(filePath: program).standardizedFileURL.path == program, !ignored.overlaps(helper.url),
                  let parent = directoryInfo(URL(filePath: program).deletingLastPathComponent()),
                  parent.st_dev == root.st_dev, let binary = metadata(URL(filePath: program)),
                  binary.st_mode & S_IFMT == S_IFREG, binary.st_dev == root.st_dev,
                  binary.st_flags & UInt32(SF_DATALESS) == 0, binary.st_mode & 0o111 != 0 else { continue }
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
                if errno != ENOENT {
                    issues.append(BackgroundIssue(url: dir, reason: "Component folder inaccessible or linked. Check the app’s settings."))
                }
                continue
            }
            guard info.st_dev == root.st_dev, info.st_flags & UInt32(SF_DATALESS) == 0,
                  let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [],
                                                                           options: .skipsHiddenFiles)
            else {
                issues.append(BackgroundIssue(url: dir, reason: "Couldn’t verify a local component folder. Check access and retry."))
                continue
            }
            for url in files where url.pathExtension.lowercased() == suffix {
                try Task.checkCancellation()
                guard let file = metadata(url), file.st_mode & S_IFMT == (suffix == "plist" ? S_IFREG : S_IFDIR),
                      file.st_dev == root.st_dev, file.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0
                else {
                    issues.append(BackgroundIssue(url: url, reason: "Component is hidden, linked, unavailable or has an unexpected type."))
                    continue
                }
                items.append(Entry(url: url, kind: kind))
            }
        }
        guard let end = directoryInfo(app.url), Stamp(end) == app.directoryStamp else { throw CocoaError(.fileReadUnknown) }
        self.partial = partial || !issues.isEmpty
        self.issues = issues
        entries = items.sorted { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
    }
}
