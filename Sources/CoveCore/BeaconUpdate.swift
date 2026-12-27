import Darwin
import Foundation
import Security

/// The running signed app supplies the trust policy. A feed cannot choose its own key or publisher.
public struct BeaconUpdate: Sendable {
    public struct Offer: Sendable {
        public let release: BeaconRelease
        fileprivate let envelope: Data
    }

    enum Failure: LocalizedError {
        case location, identity, changed, recovery

        var errorDescription: String? {
            switch self {
            case .location: "Updates require your own writable TidyBeacon.app in Applications and a private recovery folder on the same volume."
            case .identity: "TidyBeacon couldn’t verify the application, its signer, update source or supported processors."
            case .changed: "The installation or update changed. Reopen TidyBeacon and check again."
            case .recovery: "The saved copy can’t be matched to this installation. Review the recovery folder in Finder."
            }
        }
    }

    public enum LaunchResult: Equatable, Sendable { case ready, restored, busy, unconfirmed }

    public struct Event: Codable, Sendable {
        public let date: Date
        public let build: Int
        public let outcome: String
    }

    private struct Receipt: Codable {
        struct Copy: Codable {
            let directory: Stamp
            let plist: Stamp
            let version: String
            let build: Int

            init(_ app: InstalledApp, build: Int) {
                directory = app.directoryStamp
                plist = app.plistStamp
                version = app.version
                self.build = build
            }

            func matches(_ app: InstalledApp, build: Int) -> Bool {
                guard let info = directoryInfo(app.url) else { return false }
                return TrashRecovery.sameObject(directory, info) && plist == app.plistStamp &&
                    version == app.version && self.build == build
            }
        }

        let slot: UUID
        let old: Copy
        let new: Copy
        // Optional for receipts written by 0.30. An exchange is pending only at its exact destination.
        var awaiting: Int?
        var events: [Event]?

        mutating func note(_ outcome: String, build: Int) {
            events = [Event(date: .now, build: build, outcome: outcome)] + Array((events ?? []).prefix(11))
        }
    }

    private let home: URL
    private let current: InstalledApp
    private let build: Int
    private let feed: URL
    private let publicKey: Data
    private let team: String?
    private let verifier: BeaconRelease.Verifier
    private var record: SupportFile { SupportFile(home: home, filename: "TidyBeacon-Update.json") }
    public var backups: URL { home.appending(path: "Library/Application Support/DiskCove/Updates", directoryHint: .isDirectory) }

    public static func installed() throws -> Self? {
        try configured(target: nil)
    }

    private static func configured(target: URL?) throws -> Self? {
        let bundle = Bundle.main
        guard let info = bundle.infoDictionary else { throw Failure.identity }
        guard info["TBUpdateFeed"] != nil || info["TBUpdateKey"] != nil || info["TBUpdateTeam"] != nil else { return nil }
        guard let source = info["TBUpdateFeed"] as? String, let feed = URL(string: source),
              let encoded = info["TBUpdateKey"] as? String, let key = Data(base64Encoded: encoded),
              let team = info["TBUpdateTeam"] as? String, team.wholeMatch(of: /[A-Z0-9]{10}/) != nil
        else { throw BeaconRelease.Failure.configuration }
        var code: SecCode?
        var requirement: SecRequirement?
        let rule = PublisherUpdate.requirement(id: "org.diskcove.app", team: team)
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { throw Failure.identity }
        let engine = try Self(home: FileManager.default.homeDirectoryForCurrentUser, url: target ?? bundle.bundleURL,
                              feed: feed, publicKey: key, team: team)
        if target != nil { return engine }
        guard info["CFBundleVersion"] as? String == String(engine.build),
              info["CFBundleShortVersionString"] as? String == engine.current.version else { throw Failure.changed }
        return engine
    }

    #if DEBUG
    init(fixtureHome: URL, feed: URL, publicKey: Data) throws {
        guard fixtureHome.path != FileManager.default.homeDirectoryForCurrentUser.path else { throw Failure.location }
        try self.init(home: fixtureHome, url: fixtureHome.appending(path: "Applications/TidyBeacon.app", directoryHint: .isDirectory),
                      feed: feed, publicKey: publicKey, team: nil)
    }
    #endif

    private init(home: URL, url: URL, feed: URL, publicKey: Data, team: String?) throws {
        self.home = home
        self.feed = feed
        self.publicKey = publicKey
        self.team = team
        verifier = try .init(publicKey: publicKey, origin: feed)
        guard let app = Applications().inspect(url), let number = Self.number(app) else { throw Failure.identity }
        current = app
        build = number
        try validateCurrent()
    }

    private static func number(_ app: InstalledApp) -> Int? {
        guard let metadata = try? Applications().readPlist(app.url), metadata.stamp == app.plistStamp,
              let raw = metadata.dict["CFBundleVersion"] as? String, let value = Int(raw),
              String(value) == raw, value > 0 else { return nil }
        return value
    }

    private func validateCurrent() throws {
        let parent = current.url.deletingLastPathComponent()
        guard let root = directoryInfo(parent),
              PublisherUpdate.allowedParent(parent, home: home, owner: root.st_uid, group: root.st_gid, mode: root.st_mode),
              access(parent.path, W_OK | X_OK) == 0 else { throw Failure.location }
        guard let live = Applications().inspect(current.url), live.directoryStamp == current.directoryStamp,
              live.plistStamp == current.plistStamp else { throw Failure.changed }
        guard trusted(live) else { throw Failure.identity }
    }

    private func trusted(_ app: InstalledApp) -> Bool {
        let file = app.url.appending(path: "Contents/MacOS/TidyBeacon")
        guard app.bundleID == "org.diskcove.app", app.url.lastPathComponent == "TidyBeacon.app", app.blocked == nil,
              let root = directoryInfo(app.url), root.st_uid == getuid(), root.st_mode & 0o022 == 0,
              let plist = try? Applications().readPlist(app.url), plist.stamp == app.plistStamp,
              plist.dict["CFBundleExecutable"] as? String == "TidyBeacon",
              plist.dict["CFBundleShortVersionString"] as? String == app.version,
              plist.dict["TBUpdateFeed"] as? String == feed.absoluteString,
              plist.dict["TBUpdateKey"] as? String == publicKey.base64EncodedString(),
              plist.dict["TBUpdateTeam"] as? String == team,
              let minimum = plist.dict["LSMinimumSystemVersion"] as? String, AppRelease.supportsSystem(minimum),
              metadata(app.url.appending(path: "Contents/_MASReceipt")) == nil, errno == ENOENT,
              let arches = CFBundleCopyExecutableArchitecturesForURL(file as CFURL) as? [NSNumber],
              arches.contains(NSNumber(value: CPU_TYPE_ARM64)), arches.contains(NSNumber(value: CPU_TYPE_X86_64))
        else { return false }
        if let team {
            return PublisherUpdate.validSignature(app.url, rule: PublisherUpdate.requirement(id: app.bundleID, team: team))
        }
        #if DEBUG
        return PublisherUpdate.validSignature(app.url, rule: "identifier \"org.diskcove.app\"")
        #else
        return false
        #endif
    }

    private func assess(_ app: InstalledApp) throws {
        guard trusted(app) else { throw Failure.identity }
        if team != nil { try PublisherUpdate.run("/usr/sbin/spctl", ["--assess", "--type", "execute", app.url.path]) }
    }

    private func release(_ envelope: Data) throws -> BeaconRelease? {
        try verifier.verify(envelope, installedVersion: current.version, installedBuild: build)
    }

    public func check() async throws -> Offer? {
        try validateCurrent()
        let data = try await AppCatalog.download(feed, limit: BeaconRelease.maxManifestBytes, timeout: 15)
        return try release(data).map { Offer(release: $0, envelope: data) }
    }

    public func install(_ offer: Offer) async throws {
        try validateCurrent()
        guard let release = try release(offer.envelope) else { throw Failure.changed }
        let data = try await AppCatalog.download(release.archive, limit: release.bytes, timeout: 90)
        try install(manifest: offer.envelope, archive: data)
    }

    private func privateDirectory(_ url: URL, create: Bool = false) throws -> stat {
        if create, mkdir(url.path, 0o700) != 0, errno != EEXIST { throw Failure.location }
        guard let root = directoryInfo(url), root.st_uid == getuid(), root.st_mode & 0o022 == 0,
              root.st_dev == current.directoryStamp.device, root.st_flags & UInt32(SF_DATALESS) == 0
        else { throw Failure.location }
        return root
    }

    func install(manifest: Data, archive: Data, confirm: (URL) -> Bool = { _ in true }) throws {
        try Task.checkCancellation()
        try validateCurrent()
        guard let target = try release(manifest) else { throw Failure.changed }
        try target.verifyArchive(archive)
        _ = try privateDirectory(home.appending(path: "Library/Application Support"))
        _ = try privateDirectory(backups.deletingLastPathComponent(), create: true)
        _ = try privateDirectory(backups, create: true)
        let previous = try record.read()
        let slot = UUID()
        let stage = backups.appending(path: slot.uuidString, directoryHint: .isDirectory)
        guard mkdir(stage.path, 0o700) == 0 else { throw Failure.location }
        let created = try privateDirectory(stage)
        var preserve = false
        defer {
            if !preserve, let dir = directoryInfo(stage), TrashRecovery.sameObject(Stamp(created), dir) {
                try? FileManager.default.removeItem(at: stage)
            }
        }
        try PublisherUpdate.extract(archive, into: stage)
        let url = stage.appending(path: "TidyBeacon.app", directoryHint: .isDirectory)
        guard try FileManager.default.contentsOfDirectory(atPath: stage.path) == ["TidyBeacon.app"],
              let candidate = Applications().inspect(url), candidate.version == target.version,
              Self.number(candidate) == target.build,
              try Applications().readPlist(url)?.dict["LSMinimumSystemVersion"] as? String == target.minimumSystem
        else { throw Failure.identity }
        try assess(candidate)
        try validateCurrent()
        try Task.checkCancellation()
        guard TrashRecovery.sameObject(Stamp(created), try privateDirectory(stage)),
              let fresh = Applications().inspect(url), fresh.directoryStamp == candidate.directoryStamp,
              fresh.plistStamp == candidate.plistStamp, trusted(fresh), target.expires > Date() else { throw Failure.changed }
        let prior = try previous.data.map { try JSONDecoder().decode(Receipt.self, from: $0) }
        guard previous.stamp == nil || prior != nil else { throw Failure.recovery }
        var receipt = Receipt(slot: slot, old: .init(current, build: build), new: .init(candidate, build: target.build),
                              awaiting: target.build, events: prior?.events)
        receipt.note("Update prepared", build: target.build)
        // Record both identities before the atomic exchange. Never dispose of a slot that could contain the original.
        let stamp = try record.write(JSONEncoder().encode(receipt), replacing: previous.stamp)
        preserve = true
        do {
            try PublisherUpdate.swap(current, candidate) { installed in
                receipt.new.matches(installed, build: target.build) && trusted(installed) && confirm(installed.url)
            }
        } catch {
            if let live = Applications().inspect(current.url), receipt.old.matches(live, build: build),
               let remaining = Applications().inspect(url), receipt.new.matches(remaining, build: target.build) {
                if let data = previous.data { _ = try? record.write(data, replacing: stamp) }
                else { try? record.forget(stamp) }
            }
            throw error
        }
    }

    private func savedCopy() throws -> (app: InstalledApp, receipt: Receipt, stamp: Stamp)? {
        try validateCurrent()
        let saved = try record.read()
        guard let stamp = saved.stamp else { return nil }
        guard let data = saved.data, let receipt = try? JSONDecoder().decode(Receipt.self, from: data) else {
            throw Failure.recovery
        }
        // An interrupted preparation or completed rollback already has the original in place.
        if receipt.old.matches(current, build: build) { return nil }
        let directory = backups.appending(path: receipt.slot.uuidString, directoryHint: .isDirectory)
        _ = try privateDirectory(backups)
        _ = try privateDirectory(directory)
        guard receipt.new.matches(current, build: build), receipt.old.build < build,
              let app = Applications().inspect(directory.appending(path: "TidyBeacon.app", directoryHint: .isDirectory)),
              let number = Self.number(app), receipt.old.matches(app, build: number), trusted(app)
        else { throw Failure.recovery }
        return (app, receipt, stamp)
    }

    public func rollbackVersion() throws -> String? { try savedCopy()?.app.version }

    public func rollback() throws { try rollback(failedSlot: nil) }

    private func rollback(failedSlot: UUID?) throws {
        guard let saved = try savedCopy() else { throw Failure.recovery }
        if let failedSlot, failedSlot != saved.receipt.slot || saved.receipt.awaiting != build { throw Failure.recovery }
        try assess(saved.app)
        try validateCurrent()
        try Task.checkCancellation()
        var receipt = saved.receipt
        receipt.awaiting = receipt.old.build
        receipt.note(failedSlot == nil ? "Restore prepared" : "Automatic recovery prepared", build: receipt.old.build)
        let stamp = try record.write(JSONEncoder().encode(receipt), replacing: saved.stamp)
        do {
            try PublisherUpdate.swap(current, saved.app) { restored in
                receipt.old.matches(restored, build: receipt.old.build) && trusted(restored)
            }
        } catch {
            if (try? validateCurrent()) != nil {
                _ = try? record.write(JSONEncoder().encode(saved.receipt), replacing: stamp)
            }
            throw error
        }
    }
}


extension BeaconUpdate {
    public var history: [Event] {
        guard let data = try? record.read().data,
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data) else { return [] }
        return Array((receipt.events ?? []).prefix(12))
    }

    private func matchingReceipt() throws -> (receipt: Receipt, stamp: Stamp)? {
        try validateCurrent()
        let saved = try record.read()
        guard let stamp = saved.stamp else { return nil }
        guard let data = saved.data, let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
              receipt.old.build < receipt.new.build,
              receipt.new.matches(current, build: build) || receipt.old.matches(current, build: build)
        else { throw Failure.recovery }
        return (receipt, stamp)
    }

    var pendingLaunch: Bool {
        get throws { try matchingReceipt()?.receipt.awaiting == build }
    }

    private func saveOutcome(_ message: String, slot: UUID, completed: Bool) throws {
        guard var saved = try matchingReceipt(), saved.receipt.slot == slot, saved.receipt.awaiting == build
        else { throw Failure.changed }
        if completed { saved.receipt.awaiting = nil }
        saved.receipt.note(message, build: build)
        _ = try record.write(JSONEncoder().encode(saved.receipt), replacing: saved.stamp)
    }

    // A normal launch can finish an interrupted exchange. Never replay a pending swap on startup.
    public func acknowledgeLaunch() throws {
        guard var saved = try matchingReceipt(), let awaiting = saved.receipt.awaiting else { return }
        saved.receipt.awaiting = nil
        saved.receipt.note(awaiting == build ? "Launch confirmed after interruption" : "Exchange interrupted before replacement", build: build)
        _ = try record.write(JSONEncoder().encode(saved.receipt), replacing: saved.stamp)
    }

    private func refreshed() throws -> Self {
        try Self(home: home, url: current.url, feed: feed, publicKey: publicKey, team: team)
    }

    private var session: URL {
        home.appending(path: "Library/Application Support/org.diskcove.app.instance.lock")
    }

    private func displaced(_ receipt: Receipt) throws -> InstalledApp {
        let directory = backups.appending(path: receipt.slot.uuidString, directoryHint: .isDirectory)
        _ = try privateDirectory(backups)
        _ = try privateDirectory(directory)
        let copy = receipt.new.build == build ? receipt.old : receipt.new
        guard let app = Applications().inspect(directory.appending(path: "TidyBeacon.app", directoryHint: .isDirectory)),
              let number = Self.number(app), copy.matches(app, build: number), trusted(app)
        else { throw Failure.recovery }
        return app
    }

    // Start the already verified, displaced executable in headless mode. No login item or privileged helper.
    public func scheduleRelaunch() throws {
        let target = try refreshed()
        guard team != nil, let receipt = try target.matchingReceipt()?.receipt,
              receipt.awaiting == target.build else { throw Failure.changed }
        let worker = try target.displaced(receipt)
        guard worker.plistStamp == current.plistStamp, Self.number(worker) == build else { throw Failure.changed }
        try assess(worker)
        let process = Process()
        process.executableURL = worker.url.appending(path: "Contents/MacOS/TidyBeacon")
        process.arguments = [Self.relaunchArgument, String(getpid()), current.url.path, receipt.slot.uuidString]
        try Self.authorize(process, slot: receipt.slot)
    }

    // The parent stays open if the displaced process cannot validate the receipt.
    static func authorize(_ process: Process, slot: UUID) throws {
        let pipe = Pipe()
        let authorization = Pipe()
        process.standardInput = authorization
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        defer { try? authorization.fileHandleForWriting.close() }
        try process.run()
        guard try Self.receive("ARMED \(slot.uuidString)\n", from: process, pipe: pipe, timeout: 15)
        else { throw Failure.recovery }
        _ = fcntl(authorization.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try authorization.fileHandleForWriting.write(contentsOf: Data([1]))
    }

    public static let relaunchArgument = "--tidybeacon-finish-update"

    public static func finishRelaunch(_ arguments: [String]) throws {
        guard arguments.count == 5, arguments[1] == relaunchArgument,
              let parent = pid_t(arguments[2]), parent > 1,
              getppid() == parent,
              let target = try configured(target: URL(fileURLWithPath: arguments[3], isDirectory: true)),
              let receipt = try target.matchingReceipt()?.receipt, receipt.awaiting == target.build,
              receipt.slot.uuidString == arguments[4],
              try target.displaced(receipt).url.path == Bundle.main.bundleURL.path
        else { throw Failure.identity }
        _ = fcntl(STDOUT_FILENO, F_SETNOSIGPIPE, 1)
        try FileHandle.standardOutput.write(contentsOf: Data("ARMED \(receipt.slot.uuidString)\n".utf8))
        guard try FileHandle.standardInput.read(upToCount: 1) == Data([1]) else { throw Failure.changed }
        let deadline = ContinuousClock.now + .seconds(30)
        while kill(parent, 0) == 0, ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.1) }
        guard kill(parent, 0) != 0, errno == ESRCH else { throw Failure.changed }
        _ = try target.completeLaunch(timeout: 30)
    }

    private static func receive(_ line: String, from process: Process, pipe: Pipe, timeout: TimeInterval) throws -> Bool {
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.recovery }
        let expected = Array(line.utf8)
        var message: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 128)
        let deadline = ContinuousClock.now + .seconds(timeout)
        while process.isRunning, ContinuousClock.now < deadline {
            let count = read(fd, &chunk, chunk.count)
            if count > 0 {
                message += chunk.prefix(count)
                guard expected.starts(with: message) else { return false }
                if message == expected { return process.isRunning }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    /// Only a definite failure of the approved new build can trigger a single reverse exchange.
    func completeLaunch(timeout: TimeInterval) throws -> LaunchResult {
        guard let receipt = try matchingReceipt()?.receipt, receipt.awaiting == build else { throw Failure.changed }
        let lockURL = backups.appending(path: "Launch.lock")
        _ = try privateDirectory(backups)
        guard let lock = try InstanceLock(at: lockURL) else { return .busy }
        defer { withExtendedLifetime(lock) {} }
        guard let result = try launch(slot: receipt.slot, timeout: timeout) else {
            try saveOutcome("Startup failed", slot: receipt.slot, completed: false)
            guard receipt.new.build == build else { return .unconfirmed }
            do {
                guard let sessionLock = try InstanceLock(at: session) else { return .unconfirmed }
                try withExtendedLifetime(sessionLock) { try rollback(failedSlot: receipt.slot) }
            }
            let restored = try refreshed()
            let status = try restored.launch(slot: receipt.slot, timeout: timeout)
            if status == nil { try restored.saveOutcome("Recovery launch failed", slot: receipt.slot, completed: false) }
            return status == .ready ? .restored : .unconfirmed
        }
        return result
    }

    // Nil denotes failure to start or an abnormal exit. An unresponsive or competing process is left intact.
    private func launch(slot: UUID, timeout: TimeInterval) throws -> LaunchResult? {
        guard let saved = try matchingReceipt(), saved.receipt.slot == slot, saved.receipt.awaiting == build
        else { throw Failure.changed }
        try assess(current)
        guard try InstanceLock(at: session) != nil else { return .busy }
        let process = Process()
        let pipe = Pipe()
        let token = UUID().uuidString
        var environment = ProcessInfo.processInfo.environment
        #if DEBUG
        if team == nil {
            environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path, "TMPDIR": home.path, "PATH": "/usr/bin:/bin"]
        }
        #endif
        environment["TIDYBEACON_LAUNCH"] = token
        process.environment = environment
        process.executableURL = current.url.appending(path: "Contents/MacOS/TidyBeacon")
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        try validateCurrent()
        do { try process.run() } catch { return nil }
        if try Self.receive("READY \(token) \(build)\n", from: process, pipe: pipe, timeout: timeout),
           try InstanceLock(at: session) == nil {
            // Verify that the app survives initial dashboard setup and keeps the lock.
            Thread.sleep(forTimeInterval: 0.5)
            try validateCurrent()
            if process.isRunning, try InstanceLock(at: session) == nil {
                try saveOutcome("Launch verified", slot: slot, completed: true)
                return .ready
            }
        }
        if !process.isRunning, process.terminationReason != .exit || process.terminationStatus != 0 { return nil }
        try saveOutcome("Startup unconfirmed", slot: slot, completed: false)
        return .unconfirmed
    }
}
