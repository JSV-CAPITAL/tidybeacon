import Darwin
import Foundation

/// One scheduled, read-only pass while the main app is closed. Only the app changes consent.
/// The helper has its own checkpoints. It never consumes events or advances the app's history.
public struct BackgroundProtection: Sendable {
    public enum Mode: String, Codable, Sendable { case off, enabled, paused }

    public struct Status: Codable, Sendable {
        public let date: Date
        public fileprivate(set) var freeBytes: Int64?
        public fileprivate(set) var lowSpace = false
        public fileprivate(set) var thermalWarning = false
        public fileprivate(set) var integrityChecked: Int?
        public fileprivate(set) var integrityChanges = 0
        public fileprivate(set) var lastIntegrityCheck: Date?
        public fileprivate(set) var lastIntegrityChange: Date?
        public fileprivate(set) var watchCount = 0
        public fileprivate(set) var checkedFiles = 0
        public fileprivate(set) var lastQuickScan: Date?
        public fileprivate(set) var flagged = 0
        public fileprivate(set) var lastFlaggedAt: Date?
        public fileprivate(set) var engineUnavailable = false
        public fileprivate(set) var incomplete = false
        public fileprivate(set) var coverage: ProtectionCoverage?

        fileprivate init(date: Date, keepingAlertsFrom previous: Status?) {
            self.date = date
            flagged = previous?.flagged ?? 0
            lastFlaggedAt = previous?.lastFlaggedAt
            integrityChanges = previous?.integrityChanges ?? 0
            lastIntegrityChange = previous?.lastIntegrityChange
        }
    }

    private struct Record: Codable {
        var mode = Mode.off
        var status: Status?
        var watchThrough: Date?
        var partialIntegrity = false
    }

    private let home: URL
    private static let appID = "org.diskcove.app"
    private var file: SupportFile { SupportFile(home: home, filename: "BackgroundProtection.json") }

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    private func lock(_ name: String) -> URL {
        home.appending(path: "Library/Application Support/\(Self.appID).\(name).lock")
    }

    // Probe without creating a lock on behalf of the other process. On error yield ownership.
    private func occupied(_ name: String) -> Bool {
        let fd = open(lock(name).path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return errno != ENOENT }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1 else { return true }
        return flock(fd, LOCK_SH | LOCK_NB) != 0
    }

    public var isChecking: Bool { occupied("helper") }
    public var mode: Mode { (try? read().record.mode) ?? .off }
    public var status: Status? { try? read().record.status }

    private func read() throws -> (record: Record, stamp: Stamp?) {
        let saved = try file.read()
        guard let stamp = saved.stamp else { return (Record(), nil) }
        guard let data = saved.data, data.count <= 4096 else { throw CocoaError(.fileReadCorruptFile) }
        return (try JSONDecoder().decode(Record.self, from: data), stamp)
    }

    // The short writer lock serializes control changes with checkpoint replacement. A pass
    // that lost its original stamp can never re-enable itself or undo an acknowledgement.
    @discardableResult
    private func update(_ edit: (inout Record, Stamp?) throws -> Void) throws -> Stamp {
        guard let writer = try InstanceLock(at: lock("helper-state")) else { throw CocoaError(.fileLocking) }
        defer { withExtendedLifetime(writer) {} }
        var saved = try read()
        try edit(&saved.record, saved.stamp)
        let data = try JSONEncoder().encode(saved.record)
        guard data.count <= 4096 else { throw CocoaError(.fileWriteOutOfSpace) }
        return try file.write(data, replacing: saved.stamp)
    }

    public func setMode(_ mode: Mode) throws {
        try update { record, _ in
            record.mode = mode
            if mode == .off {
                let old = record.status
                record = Record()
                if let old, old.flagged > 0 || old.integrityChanges > 0 {
                    record.status = Status(date: old.date, keepingAlertsFrom: old)
                }
            }
        }
    }

    public func clearCoverage() throws {
        guard try read().record.status?.coverage != nil else { return }
        try update { record, _ in record.status?.coverage = nil }
    }

    public func acknowledge() throws {
        try update { record, _ in
            record.status?.flagged = 0
            record.status?.lastFlaggedAt = nil
            record.status?.integrityChanges = 0
            record.status?.lastIntegrityChange = nil
            if record.mode == .off { record.status = nil }
        }
    }

    public func run() async throws {
        guard mode == .enabled, !occupied("instance") else { return }
        let deadline = ContinuousClock.now + .seconds(600)
        let work = Task.detached(priority: .background) {
            let settings = UserDefaults.standard.persistentDomain(forName: Self.appID) ?? [:]
            let bytes = try? home.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
            try check(preferences: settings, now: .now, freeBytes: bytes.map { Int64($0) },
                      thermal: ProcessInfo.processInfo.thermalState, scanner: MalwareScanner(home: home)) { history, rules in
                try history.refreshing(applications: Applications(), startup: StartupItems(), verifier: AppIntegrity(),
                                       ignoring: rules, changes: MalwareChanges(), full: true)
            }
        }
        let watchdog = Task.detached(priority: .background) {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(500))
                if ContinuousClock.now >= deadline || occupied("instance") || mode != .enabled {
                    work.cancel()
                    return
                }
            }
        }
        defer { watchdog.cancel() }
        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    func check(preferences: [String: Any], now: Date, freeBytes: Int64?, thermal: ProcessInfo.ThermalState,
               scanner: MalwareScanner, inspect: (IntegrityHistory, IgnoreList) throws -> IntegrityHistory) throws {
        guard mode == .enabled, !occupied("instance"), let owner = try InstanceLock(at: lock("helper")) else { return }
        defer { withExtendedLifetime(owner) {} }
        var (record, stamp) = try read()
        guard record.mode == .enabled else { return }
        let previous = record.status
        var result = Status(date: now, keepingAlertsFrom: previous)
        result.coverage = previous?.coverage ?? ProtectionCoverage()
        let monitorIntegrity = preferences["monitorIntegrity"] as? Bool == true
        let cadence = Cadence(rawValue: preferences["malwareCadence"] as? String ?? "") ?? .off
        if monitorIntegrity {
            result.lastIntegrityCheck = previous?.lastIntegrityCheck
            result.integrityChecked = previous?.integrityChecked
        }
        if cadence != .off { result.lastQuickScan = previous?.lastQuickScan }

        func mayContinue() throws {
            try Task.checkCancellation()
            guard !occupied("instance"), try read().stamp == stamp else { throw CancellationError() }
        }
        func save(finished: Bool = false) throws {
            var progress = result
            if !finished { progress.incomplete = true }
            record.status = progress
            stamp = try update { saved, current in
                guard current == stamp else { throw CancellationError() }
                saved = record
            }
        }

        try mayContinue()
        var health = HealthWatch()
        health.sample(at: now, freeBytes: freeBytes, limitGB: preferences["healthStorageGB"] as? Int ?? 20,
                      cpu: nil, thermal: thermal, memoryWarning: false)
        result.freeBytes = freeBytes
        result.lowSpace = health.active[.storage] != nil
        result.thermalWarning = health.active[.thermal] != nil
        result.incomplete = freeBytes == nil
        try save()

        guard let paths = (preferences["ignoredPaths"] ?? [String]()) as? [String],
              paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }) else { return }
        let rules = IgnoreList(paths: paths)
        guard rules.urls.count == paths.count else { return }
        if monitorIntegrity {
            try mayContinue()
            let elapsed = now.timeIntervalSince(previous?.lastIntegrityCheck ?? .distantPast)
            if !(0..<86_400).contains(elapsed) {
                result.coverage?.record(.integrity, .interrupted, at: now)
                try save()
                do {
                    let baseline: IntegrityHistory
                    if let raw = preferences["integrityHistory"] {
                        guard let data = raw as? Data else { throw CocoaError(.fileReadCorruptFile) }
                        baseline = try IntegrityHistory.load(data)
                    } else { baseline = IntegrityHistory() }
                    let refreshed = try inspect(baseline, rules)
                    let known = Set(baseline.notices.map(\.id))
                    let changes = refreshed.notices.filter { !known.contains($0.id) }.count
                    if changes > 0 {
                        result.integrityChanges = changes
                        result.lastIntegrityChange = now
                    }
                    result.integrityChecked = refreshed.checked
                    result.lastIntegrityCheck = now
                    record.partialIntegrity = baseline.date == nil || refreshed.unavailable > 0 || refreshed.incompleteHelpers
                    result.coverage?.record(.integrity, record.partialIntegrity ? .comparison : .complete,
                                            checked: refreshed.checked, alerts: changes, at: now)
                } catch is CancellationError { throw CancellationError() }
                catch {
                    record.partialIntegrity = true
                    result.coverage?.record(.integrity, .failed, at: now)
                }
                try save()
            }
            if record.partialIntegrity { result.incomplete = true }
        }

        try mayContinue()
        let watches = scopes(preferences: preferences, rules: rules, now: now, through: record.watchThrough)
        result.watchCount = watches.scopes.count
        if watches.incomplete { result.incomplete = true }
        for (target, reason) in watches.skipped { result.coverage?.record(target, reason, at: now) }
        var quickDue = false
        if cadence != .off {
            if let anchor = preferences["malwareAnchor"] as? Date, anchor <= now {
                let last = result.lastQuickScan.flatMap { $0 <= now ? $0 : nil }
                quickDue = cadence.due(since: max(anchor, last ?? .distantPast), now: now)
            } else {
                result.incomplete = true
                result.coverage?.record(.quick, .clock, at: now)
            }
        }
        var findings = Set<URL>()
        var watchesComplete = !watches.scopes.isEmpty && !watches.incomplete
        var coveredDownloads = false
        for scope in (quickDue ? [MalwareScope.quick] : []) + watches.scopes {
            // A complete Quick Scan already included Downloads. If it was partial,
            // retain the narrower check and count a repeated detection only once.
            guard let target = ProtectionCoverage.Target(scope) else { continue }
            if coveredDownloads, case .downloads = scope {
                result.coverage?.record(target, .viaQuick, at: now)
                continue
            }
            try mayContinue()
            if let issue = ProtectionCoverage.Outcome.engineIssue(installed: scanner.installed, signatures: scanner.signatures) {
                result.engineUnavailable = true
                result.incomplete = true
                watchesComplete = false
                result.coverage?.record(target, issue, at: now)
                continue
            }
            result.coverage?.record(target, .interrupted, at: now)
            try save()
            do {
                let report = try scanner.scan(scope, ignoring: rules)
                result.coverage?.record(target, .init(report), checked: report.checked, alerts: report.findings.count, at: now)
                result.checkedFiles += report.checked
                findings.formUnion(report.findings.map(\.id))
                if !findings.isEmpty {
                    result.flagged = findings.count
                    result.lastFlaggedAt = now
                }
                if report.partial { result.incomplete = true }
                if case .quick = scope {
                    coveredDownloads = !report.partial
                    if !report.needsRetry { result.lastQuickScan = now }
                } else if report.needsRetry || report.retriesUnfinished { watchesComplete = false }
            } catch is CancellationError { throw CancellationError() }
            catch {
                result.coverage?.record(target, .failed, at: now)
                result.incomplete = true
                watchesComplete = false
            }
            try save()
        }
        try mayContinue()
        if watchesComplete { record.watchThrough = now }
        try save(finished: true)
    }

    private struct FolderCheck: Decodable {
        let folder: WatchedFolder
        let since: Date
    }

    private func scopes(preferences: [String: Any], rules: IgnoreList, now: Date,
                        through: Date?) -> (scopes: [MalwareScope], incomplete: Bool,
                                            skipped: [(ProtectionCoverage.Target, ProtectionCoverage.Outcome)]) {
        var scopes = [MalwareScope]()
        var skipped = [(ProtectionCoverage.Target, ProtectionCoverage.Outcome)]()
        var incomplete = false
        let last = through.flatMap { $0 <= now ? $0 : nil } ?? .distantPast
        if preferences["malwareDownloads"] as? Bool == true {
            let nested = preferences["malwareNestedDownloads"] as? Bool == true
            let target: ProtectionCoverage.Target = nested ? .nestedDownloads : .downloads
            if rules.contains(home.appending(path: "Downloads")) { skipped.append((target, .ignored)) }
            else if let anchor = preferences["downloadsAnchor"] as? Date, anchor <= now {
                scopes.append(.downloads(since: max(last, anchor), recursive: nested))
            } else { skipped.append((target, .clock)) }
        }
        if preferences["malwareApps"] as? Bool == true {
            if let anchor = preferences["appsAnchor"] as? Date, anchor <= now {
                scopes.append(.applications(since: max(last, anchor)))
            } else { skipped.append((.applications, .clock)) }
        }
        if let raw = preferences["malwareFolders"] {
            if let data = raw as? Data, data.count <= 65_536,
               let folders = try? JSONDecoder().decode([FolderCheck].self, from: data), folders.count <= 5 {
                var registered = IgnoreList()
                for location in folders {
                    let folder = location.folder
                    guard location.since <= now, !registered.overlaps(folder.url),
                          folder.valid(home: home, ignoring: rules) else {
                        skipped.append((folder.target, location.since > now ? .clock : .invalidFolder))
                        continue
                    }
                    registered.insert(folder.url)
                    scopes.append(.watched(folder, since: max(last, location.since)))
                }
            } else { incomplete = true }
        }
        return (scopes, incomplete || !skipped.isEmpty, skipped)
    }
}
