import Foundation

public enum AppUpgrade: Identifiable, Equatable, Sendable {
    case brew(BrewUpdate)
    case publisher(PublisherUpdate)

    public var id: String { source + "/" + bundleID }
    public var source: String {
        switch self {
        case .brew(let item): "homebrew/cask/\(item.token)"
        case .publisher: "Publisher"
        }
    }
    public var appURL: URL {
        switch self { case .brew(let item): item.appURL; case .publisher(let item): item.appURL }
    }
    public var name: String { appURL.deletingPathExtension().lastPathComponent }
    public var bundleID: String {
        switch self { case .brew(let item): item.bundleID; case .publisher(let item): item.bundleID }
    }
    public var installed: String {
        switch self { case .brew(let item): item.installed; case .publisher(let item): item.installed }
    }
    public var latest: String {
        switch self { case .brew(let item): item.latest; case .publisher(let item): item.latest }
    }

    public func enabled(brew: Bool, publishers: Bool) -> Bool {
        switch self { case .brew: brew; case .publisher: publishers }
    }
}

extension UpdateRow {
    public var installable: AppUpgrade? {
        guard app.blocked == nil else { return nil }
        if let upgrade { return .brew(upgrade) }
        return publisherUpgrade.map(AppUpgrade.publisher)
    }
}

public struct UpdateQueue: Sendable {
    public let items: [AppUpgrade]

    public init?(_ items: [AppUpgrade]) {
        let tokens = items.compactMap { item -> String? in
            if case .brew(let brew) = item { return brew.token }
            return nil
        }
        guard !items.isEmpty, Set(tokens).count == tokens.count,
              Set(items.map(\.appURL)).count == items.count,
              Set(items.map { $0.bundleID.lowercased() }).count == items.count else { return nil }
        self.items = items
    }

    public typealias Quit = @Sendable (AppUpgrade) async -> Void
    public typealias Change = @Sendable (AppUpgrade, ActivityRecord?) async -> Void

    public func install(using brew: BrewUpdates, isRunning: @Sendable (String) -> Bool,
                        quit: Quit? = nil, change: Change? = nil,
                        shouldStop: () -> Bool, onResult: (ActivityRecord) -> Void = { _ in },
                        progress: (Int, String) -> Void) async -> [ActivityRecord] {
        var stopped: String?
        var records = [ActivityRecord]()
        for (index, app) in items.enumerated() {
            func record(_ problem: String? = nil, skipped: String? = nil) {
                let result = ActivityRecord(.upgrade, title: "\(app.name)  ·  \(app.installed) → \(app.latest)",
                                            detail: app.source, failure: problem, updateSkip: skipped)
                records.append(result)
                onResult(result)
            }
            if stopped == nil && (shouldStop() || Task.isCancelled) { stopped = "Queue stopped" }
            if let stopped {
                record(skipped: stopped)
                await change?(app, records.last)
                continue
            }
            await change?(app, nil)
            progress(index, app.name)
            do {
                if let quit, isRunning(app.bundleID) {
                    if shouldStop() || Task.isCancelled { throw CancellationError() }
                    await quit(app)
                    if shouldStop() || Task.isCancelled { throw CancellationError() }
                }
                guard !isRunning(app.bundleID) else { throw BrewError.running }
                switch app {
                case .brew(let item): try brew.upgrade(item) { _ in isRunning(item.bundleID) }
                case .publisher(let item): try await item.install(isRunning: isRunning)
                }
                record()
            } catch BrewError.running {
                record(skipped: "App is running")
            } catch is CancellationError {
                stopped = "Queue stopped"
                record(skipped: stopped)
            } catch {
                // Never start another installer when the outcome may be uncertain.
                if case .publisher = app { stopped = "Publisher update stopped" }
                if case BrewError.unconfirmed = error { stopped = "Previous install unconfirmed" }
                record(error.localizedDescription)
            }
            await change?(app, records.last)
        }
        return records
    }
}
