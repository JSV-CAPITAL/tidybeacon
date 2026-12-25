import SwiftUI
import CoveCore

@MainActor @Observable
final class Workspace {
    var page = Page.overview
    var reports: [Page: Report] = [:]
    var picks: [Page: [URL: Int64]] = [:]
    var plan: TrashPlan?
    var receipts: [Receipt] = []
    var error: String?
    var phase = ""
    var count = 0
    var busy: Page?
    var moving = false
    private var scanTask: Task<Report, Error>?
    private var token: UUID?
    var scanning: Bool { busy != nil }
    var locked: Bool { moving || scanning || plan != nil }

    func chooseFolder(_ page: Page) {
        guard !locked else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        panel.message = "Choose a folder in your home directory."
        panel.prompt = page == .duplicates ? "Find Duplicates" : "Analyze"
        if panel.runModal() == .OK, let folder = panel.url {
            start(page == .duplicates ? .duplicates(folder) : .space(folder))
        }
    }

    func start(_ scope: Scope) {
        guard !locked else { return }
        page = scope.page
        busy = page
        phase = "Preparing"
        count = 0
        let id = UUID()
        token = id
        let job = Task.detached(priority: .userInitiated) { [self] in
            try CoveCore.Scanner().scan(scope) { phase, count in
                Task { @MainActor in
                    if self.token == id { self.phase = phase; self.count = count }
                }
            }
        }
        scanTask = job
        Task {
            do {
                let result = try await job.value
                guard token == id else { return }
                reports[scope.page] = result
                picks[scope.page] = [:]
            } catch {
                if token == id, !(error is CancellationError) { self.error = error.localizedDescription }
            }
            if token == id { scanTask = nil; busy = nil; token = nil }
        }
    }

    func cancel() {
        scanTask?.cancel()
        scanTask = nil
        busy = nil
        token = nil
    }

    func confirm(_ plan: TrashPlan) {
        guard self.plan?.id == plan.id, !moving else { return }
        self.plan = nil
        moving = true
        count = 0
        phase = "Moving \(plan.files.count.formatted()) files to Trash"
        Task {
            let results = await Task.detached(priority: .userInitiated) { [self] in
                plan.moveToTrash { number in
                    Task { @MainActor in if moving { count = number } }
                }
            }.value
            receipts.insert(contentsOf: results, at: 0)
            reports.removeAll()
            picks.removeAll()
            moving = false
            page = .activity
            let failures = results.filter { $0.failure != nil }.count
            if failures > 0 { error = "\(failures) of \(results.count) files couldn’t be moved. See Activity for details." }
        }
    }

    func openTrash() {
        if !NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appending(path: ".Trash")) {
            error = "Open Trash from the Dock to see or restore files."
        }
    }
}

struct Disk {
    let total: Int64
    let available: Int64

    init?() {
        guard let values = try? FileManager.default.homeDirectoryForCurrentUser.resourceValues(
            forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]),
              let total = values.volumeTotalCapacity, total > 0, let free = values.volumeAvailableCapacity else { return nil }
        self.total = Int64(total)
        available = Int64(max(0, min(free, total)))
    }
}

@MainActor @Observable
final class Metrics {
    private var source = MacVitals()
    var disk = Disk()
    var updated = Date()
    var samples: [MacSample] = []
    var latest: MacSample? { samples.last }

    func refresh() {
        disk = Disk()
        updated = Date()
    }

    func run() async {
        while !Task.isCancelled {
            samples.append(source.sample())
            if samples.count > 30 { samples.removeFirst() }
            if Date().timeIntervalSince(updated) >= 20 { refresh() }
            try? await Task.sleep(for: .seconds(2))
        }
    }
}
