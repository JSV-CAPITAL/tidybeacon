import CryptoKit
import Darwin
import Foundation

public struct BackgroundItems: Sendable {
    public struct Entry: Identifiable, Sendable {
        public let id: URL
        public let owner: URL?
        public let label: String
        public let kind: String
        public let agent: StartupItem?
        public let missing: Bool
        let binary: String?
        fileprivate var verifiedOwner: String?
        fileprivate var identity: Data?

        public var explanation: String {
            if missing { return "The configured program wasn’t found. The app may have moved or been removed." }
            if let known = agent?.explanation { return known }
            if let agent {
                switch agent.source {
                case .userAgent: return "Can run tasks for your account. Disabling startup may interrupt syncing or updates."
                case .sharedAgent: return "Provides background tasks for users who sign in to this Mac."
                case .daemon: return "Provides a system service that can run before anyone signs in."
                }
            }
            switch kind {
            case "Login helper": return "The app can request that this helper open when you sign in."
            case "XPC service": return "Runs a separate task when the app requests it."
            case "System extension": return "Extends macOS services such as networking or device support."
            case "App extension": return "Adds app features to other apps or macOS."
            default: return "Bundled background service. Review its settings in the owning app."
            }
        }

        private func digest(_ value: String) -> String {
            Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
        }

        fileprivate var pathKey: String { digest(id.path) }
        fileprivate var targetKey: String { digest(kind + "\0" + (binary ?? "")) }

        public func change(from baseline: StartupReport.Baseline) -> StartupReport.Baseline.Change? {
            if let agent { return baseline.change(for: agent) }
            guard let components = baseline.components, let verifiedOwner else { return nil }
            // An unreadable, ignored or replaced app cannot establish when a helper appeared.
            guard let owners = baseline.verifiedOwners else {
                return components[pathKey] == targetKey ? nil : .firstVerified
            }
            guard owners.contains(verifiedOwner) else { return .firstVerified }
            // A failed executable lookup cannot establish a changed target.
            if id.pathExtension.lowercased() != "plist" {
                guard binary != nil, components[pathKey] != digest(kind + "\0") else { return nil }
            }
            guard let target = components[pathKey] else { return .new }
            guard target == targetKey else { return .changed }
            guard let identity else { return nil }
            guard let old = baseline.componentExecutables?[pathKey] else { return .firstVerified }
            return old == identity ? nil : .executable
        }
    }

    let installedApps: [InstalledApp]
    public let launch: StartupReport
    public let entries: [Entry]
    public let skippedApps: Int
    public let appIssues: [BackgroundIssue]
    public let inventory: AppInventoryCoverage
    public var protectedApps: [ProtectedApp] { inventory.protectedApps }
    private let verifiedOwners: Set<String>
    public var verifiedAppCount: Int { verifiedOwners.count }

    public init(startup: StartupItems, applications: Applications, ignoring ignored: IgnoreList) throws {
        try self.init(startup: startup, applications: applications, ignoring: ignored, integrityOnly: false)
    }

    init(startup: StartupItems, applications: Applications, ignoring ignored: IgnoreList, integrityOnly: Bool) throws {
        let report = try startup.scan(monitoring: integrityOnly ? ignored : nil)
        let inventory = try applications.inventory(ignoring: ignored)
        var issues = inventory.coverage.issues
        let agents = Set(report.items.map(\.url))
        var owners = [URL: URL]()
        var rows = [Entry]()
        var verified = Set<String>()
        var eligibleOwners = Set<URL>()
        var skipped = issues.count
        let included = inventory.apps
        for app in included {
            try Task.checkCancellation()
            let components: AppComponents
            do {
                components = try AppComponents(app: app, report: report, ignoring: ignored)
            } catch {
                try Task.checkCancellation()
                issues.append(BackgroundIssue(url: app.url, reason: "App changed or couldn’t be read. Retry after updates finish."))
                skipped += 1
                continue
            }
            let before = issues.count
            let start = rows.count
            issues += components.issues
            for component in components.entries {
                let url = component.url
                if agents.contains(url) {
                    owners[url] = app.url
                    continue
                }
                var executable: String?
                var identity: Data?
                if url.pathExtension.lowercased() != "plist",
                   let plist = try? applications.readPlist(url),
                   let name = plist.dict["CFBundleExecutable"] as? String,
                   !name.isEmpty, !name.contains("/"), name != ".", name != ".." {
                    let directory = url.appending(path: "Contents/MacOS", directoryHint: .isDirectory)
                    let target = directory.appending(component: name, directoryHint: .notDirectory)
                    if directoryInfo(directory) != nil, let file = metadata(target),
                       file.st_mode & S_IFMT == S_IFREG, file.st_mode & 0o111 != 0 {
                        executable = target.path
                        identity = StartupReport.Baseline.identity(Stamp(file))
                    }
                }
                if executable == nil, url.pathExtension.lowercased() != "plist" {
                    issues.append(BackgroundIssue(url: url, reason: "Couldn’t verify the component executable. Activity and changes are unknown."))
                }
                rows.append(Entry(id: url, owner: app.url, label: url.lastPathComponent, kind: component.kind,
                                  agent: nil, missing: false, binary: executable, identity: identity))
            }
            guard before == issues.count else {
                skipped += 1
                continue
            }
            let identity = app.url.path + "\0" + app.bundleID.lowercased()
            let key = Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
            verified.insert(key)
            if integrityOnly { eligibleOwners.insert(app.url) }
            for index in start..<rows.count { rows[index].verifiedOwner = key }
        }
        for item in report.items {
            try Task.checkCancellation()
            let owner = owners[item.url]
            if integrityOnly {
                guard let owner, eligibleOwners.contains(owner), item.executable != nil else { continue }
            }
            let missing = item.program.map { path in
                // Never probe external, network or relative destinations to diagnose a missing program.
                guard path.hasPrefix("/Applications/") || path.hasPrefix("/Library/") || path.hasPrefix(applications.home.path + "/"),
                      !path.contains("//"), !path.contains("/../"), !path.contains("/./"),
                      !ignored.overlaps(URL(filePath: path, directoryHint: .notDirectory)) else { return false }
                let fd = Darwin.open(path, O_EVTONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
                if fd < 0 { return errno == ENOENT }
                close(fd)
                return false
            } ?? false
            rows.append(Entry(id: item.url, owner: owner, label: item.label, kind: item.source.rawValue,
                              agent: item, missing: missing, binary: owner == nil ? nil : item.program))
        }
        try Task.checkCancellation()
        installedApps = included
        launch = report
        entries = rows
        skippedApps = skipped
        appIssues = issues
        self.inventory = inventory.coverage
        verifiedOwners = verified
    }

    private var withinLimits: Bool { entries.count <= 2_000 && verifiedOwners.count <= 2_000 }
    public var canSaveBaseline: Bool { launch.canSaveBaseline && appIssues.isEmpty && withinLimits }
    public func baseline() -> StartupReport.Baseline? {
        guard canSaveBaseline else { return nil }
        return reviewBaseline(replacing: nil)
    }

    public enum ReviewScope { case complete, verifiedApps, launchOnly }

    public func reviewScope(replacing previous: StartupReport.Baseline?) -> ReviewScope? {
        guard launch.canSaveBaseline else { return nil }
        if canSaveBaseline { return .complete }
        // Never replace a complete review with partial coverage, or drop previously
        // verified owners from another partial review while gaps remain.
        if let previous, previous.includesComponents {
            guard previous.isPartial, let owners = previous.verifiedOwners,
                  owners.isSubset(of: verifiedOwners) else { return nil }
        }
        if withinLimits && !verifiedOwners.isEmpty { return .verifiedApps }
        return previous?.includesComponents == true ? nil : .launchOnly
    }

    public func reviewBaseline(replacing previous: StartupReport.Baseline?) -> StartupReport.Baseline? {
        guard let scope = reviewScope(replacing: previous), var snapshot = launch.baseline() else { return nil }
        guard scope != .launchOnly else { return snapshot }
        var components = [String: String]()
        var identities = [String: Data]()
        for row in entries where row.verifiedOwner != nil {
            components[row.pathKey] = row.targetKey
            identities[row.pathKey] = row.identity
        }
        snapshot.componentExecutables = identities
        snapshot.components = components
        snapshot.verifiedOwners = verifiedOwners
        snapshot.partial = scope == .verifiedApps
        return snapshot
    }

    public struct Usage: Sendable {
        public let cpu: Double?
        public let memory: Int64
    }

    public func usage(in report: ProcessReport) -> [URL: Usage] {
        usage(in: report, path: ProcessReport.path, current: { AppUsage.read(pid: $0) })
    }

    func usage(in report: ProcessReport, path: (pid_t) -> String?, current: (pid_t) -> AppUsage?) -> [URL: Usage] {
        let byPath = Dictionary(grouping: entries.filter { $0.binary != nil }, by: \.binary)
        guard !byPath.isEmpty else { return [:] }
        var result = [URL: Usage]()
        func add(_ pid: pid_t, cpu: Double?, memory: Int64) {
            guard !Task.isCancelled, let executable = path(pid), let items = byPath[executable], items.count == 1,
                  let entry = items.first, let sample = report.samples[pid], let live = current(pid),
                  live.sameProcess(as: sample) else { return }
            if let previous = result[entry.id] {
                guard memory <= Int64.max - previous.memory else { return }
                let sum = previous.cpu.flatMap { earlier in cpu.map { earlier + $0 } }
                result[entry.id] = Usage(cpu: sum, memory: memory + previous.memory)
            } else {
                result[entry.id] = Usage(cpu: cpu, memory: memory)
            }
        }
        for load in report.apps + report.background {
            if load.helpers.isEmpty { add(load.id, cpu: load.cpu, memory: load.main.residentBytes) }
            for helper in load.helpers { add(helper.id, cpu: helper.cpu, memory: helper.residentBytes) }
        }
        return result
    }
}
