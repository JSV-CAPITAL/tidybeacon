import AppKit
import CryptoKit
import SwiftUI
@testable import CoveCore
@testable import TidyBeacon

/// Exercise the fixture's own native views. No global input events or system accessibility access.
@main @MainActor enum CareUI {
    enum Failure: Error { case invalidFixture, scanBlocked, missingControl, missingScroll, incorrectResult }
    static let logCount = 240

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task {
            do {
                try await measure()
                exit(0)
            } catch {
                print("UI measurement failed", error)
                exit(1)
            }
        }
        app.run()
    }

    static func fixture(_ home: URL) throws -> Workspace {
        let fm = FileManager.default
        for name in ["Apps", "Shared", "Library/Application Support", "Library/LaunchAgents", "Library/Caches", "Library/Logs"] {
            try fm.createDirectory(at: home.appending(path: name), withIntermediateDirectories: true)
        }
        // Match ScanPerformanceTests' large case, including one pair per folder crossing the hash chunk boundary.
        for folder in 0..<100 {
            let dir = home.appending(path: "Downloads/Project \(folder)", directoryHint: .isDirectory)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for index in 0..<100 {
                let key = max(1, index)
                var bytes = Data(repeating: 65, count: key == 1 ? 270_000 : 256 * (key % 16))
                bytes.append(contentsOf: "\(folder)/\(key)".utf8)
                try bytes.write(to: dir.appending(path: "Report \(index).txt"))
            }
        }
        try Data("partial".utf8).write(to: home.appending(path: "Downloads/transfer.crdownload"))
        for index in 0..<logCount {
            let log = home.appending(path: "Library/Logs/old-\(index).log")
            try Data(repeating: 19, count: 4096).write(to: log)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: log.path)
        }
        let apps = home.appending(path: "Apps", directoryHint: .isDirectory)
        let startup = StartupItems(home: home, library: home.appending(path: "Shared")) { args in
            guard args.first == "print-disabled" else { throw Failure.invalidFixture }
            return "disabled services = {\n}"
        }
        return Workspace(scanner: CoveCore.Scanner(home: home), applications: Applications(home: home, applications: apps),
                         xcode: XcodeStorage(home: home), leftovers: Leftovers(home: home, applications: apps),
                         catalog: AppCatalog { throw Failure.invalidFixture }, startup: startup,
                         browsers: BrowserStorage(home: home), mail: MailDownloads(home: home))
    }

    static func render(_ host: NSView, in area: NSRect) throws -> Data {
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: area) else { throw Failure.missingControl }
        host.cacheDisplay(in: area, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw Failure.missingControl }
        return data
    }

    // Send the click only to this fixture's window. The first row is the Old logs header.
    static func expandLogs(_ window: NSWindow, in list: NSScrollView) throws {
        guard let document = list.documentView, document.window === window, document.bounds.height >= 40
        else { throw Failure.missingControl }
        let point = document.convert(NSPoint(x: document.bounds.midX, y: 22), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            guard let e = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
            else { throw Failure.missingControl }
            return e
        }
        let down = try event(.leftMouseDown)
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        window.sendEvent(down)
    }

    static func reviewList(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.contentView.bounds.height > 100 { return scroll }
        for child in view.subviews {
            if let result = reviewList(child) { return result }
        }
        return nil
    }

    // Include cancellation propagation and final cleanup on the main actor. The
    // previous report and choice must survive both active and paused cancellation.
    static func cancellation(_ w: Workspace, paused: Bool) async throws -> Duration {
        let prior = w.care?.date
        let picks = w.picks[.overview]
        let target = paused ? "Reading Downloads" : "Comparing file contents"
        w.startSmartScan(replacingSelection: true)
        while w.busy == .overview && !(w.phase == target && (1..<10_000).contains(w.count)) {
            try await Task.sleep(for: .milliseconds(2))
        }
        guard w.busy == .overview else { throw Failure.scanBlocked }
        if paused {
            w.toggleDeepPause()
            while w.busy == .overview && !w.deepWaiting { try await Task.sleep(for: .milliseconds(2)) }
            guard w.deepWaiting else { throw Failure.scanBlocked }
        }
        let request = ContinuousClock.now
        w.cancel()
        while w.busy != nil { try await Task.sleep(for: .milliseconds(1)) }
        let stopped = ContinuousClock.now
        guard w.scanNotice?.cancelled == true, w.error == nil, w.care?.date == prior, w.picks[.overview] == picks,
              w.previewPicks.isEmpty, w.previewSections.isEmpty, w.toolRequest == nil, !w.locked
        else { throw Failure.incorrectResult }
        return stopped - request
    }

    static func checkPairs(_ report: Report?, in home: URL) throws {
        guard let report, report.skipped == 0, report.groups.count == 100 else { throw Failure.incorrectResult }
        var folders = Set((0..<100).map { home.appending(path: "Downloads/Project \($0)", directoryHint: .isDirectory).path })
        for group in report.groups {
            guard group.files.count == 2, group.copyProtection == nil,
                  Set(group.files.map { $0.url.lastPathComponent }) == ["Report 0.txt", "Report 1.txt"]
            else { throw Failure.incorrectResult }
            let folder = group.files[0].url.deletingLastPathComponent().path
            guard folder == group.files[1].url.deletingLastPathComponent().path, folders.remove(folder) != nil
            else { throw Failure.incorrectResult }
        }
    }

    static func measure() async throws {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        let domain = ProcessInfo.processInfo.processName
        let run = home.deletingLastPathComponent().deletingLastPathComponent()
        guard run.path == env["RUN_ROOT"], fm.fileExists(atPath: run.appending(path: ".harness-run.json").path),
              domain.hasPrefix("TidyBeaconCareFixture"), domain == env["TEST_DOMAIN"], home.path == env["HOME"]
        else { throw Failure.invalidFixture }
        defer {
            UserDefaults.standard.removePersistentDomain(forName: domain)
            UserDefaults.standard.synchronize()
        }
        let w = try fixture(home)
        w.showingGuide = false
        guard !w.maintenance.updates, !w.maintenance.malware, !w.maintenance.trash else { throw Failure.invalidFixture }
        let host = NSHostingView(rootView: ProgressPanel(workspace: w).environment(w).padding(18)
            .frame(width: 960, height: 730).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.center()
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))

        let file = home.appending(path: "worker.dat")
        try Data(repeating: 31, count: 270_000).write(to: file)
        let worker: Task<Int, Error>? = CommandLine.arguments.last == "--load" ? Task.detached(priority: .utility) {
            var reads = 0
            while !Task.isCancelled {
                try autoreleasepool { _ = SHA256.hash(data: try Data(contentsOf: file)) }
                reads += 1
            }
            return reads
        } : nil
        defer { worker?.cancel() }

        let start = ContinuousClock.now
        // Measure the stable marked count and Clear button independently of live progress labels.
        let counter = NSRect(x: 700, y: host.isFlipped ? 84 : host.bounds.height - 122, width: 178, height: 38)
        var section, selectionStart, marked: ContinuousClock.Instant?
        var selected: URL?
        var before: Data?
        var scrollTimes = [Duration]()
        var scrollStart: ContinuousClock.Instant?
        var scrollTarget: CGFloat = 0
        var last = start
        var gaps = [Duration]()
        w.startSmartScan()
        guard w.busy == .overview else { throw Failure.scanBlocked }
        while w.busy == .overview {
            try await Task.sleep(for: .milliseconds(10))
            let now = ContinuousClock.now
            gaps.append(now - last)
            last = now
            if section != nil {
                guard scrollTimes.count < 8, let list = reviewList(host), let document = list.documentView,
                      document.bounds.height > list.contentView.bounds.height + 800 else { continue }
                if marked == nil {
                    let pixels = try render(host, in: counter)
                    if selectionStart == nil, let item = w.previewSections.first?.items.first {
                        before = pixels
                        selectionStart = .now
                        selected = item.url
                        w.setPreview(item, selected: true)
                    } else if pixels != before, let selected, w.previewPicks[selected] != nil {
                        marked = .now
                    }
                    continue
                }
                let clip = list.contentView
                // Only the middle of the visible rows. Exclude the progress timer and scroll bar.
                let area = host.convert(NSRect(x: clip.bounds.minX + 50, y: clip.bounds.midY - 50,
                                               width: 240, height: 100), from: clip)
                let pixels = try render(host, in: area)
                if let requested = scrollStart {
                    guard abs(clip.bounds.minY - scrollTarget) <= 30, pixels != before else { continue }
                    scrollTimes.append(ContinuousClock.now - requested)
                    scrollStart = nil
                }
                if scrollTimes.count < 8 {
                    before = pixels
                    let step: CGFloat = scrollTimes.count < 4 ? 180 : -180
                    scrollTarget = clip.bounds.minY + (clip.isFlipped ? step : -step)
                    scrollStart = .now
                    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: scrollTarget))
                    list.reflectScrolledClipView(clip)
                }
                continue
            }
            guard w.previewSections.first?.id == .logs, let list = reviewList(host) else { continue }
            let pixels = try render(host, in: counter)
            if pixels == before {
                section = .now
                try expandLogs(window, in: list)
            }
            before = pixels
        }
        let end = ContinuousClock.now
        guard let section, let selectionStart, let marked, let selected else {
            print("Incomplete control sequence", section as Any, selectionStart as Any, w.error as Any,
                  end-start, w.care?.cleanup.count as Any)
            throw Failure.missingControl
        }
        guard scrollTimes.count == 8 else {
            print("Completed scroll steps", scrollTimes.count, scrollTarget, reviewList(host)?.contentView.bounds as Any)
            throw Failure.missingScroll
        }
        scrollTimes.sort()
        try checkPairs(w.care?.smart.duplicates, in: home)
        let logs = Set((0..<logCount).map { home.appending(path: "Library/Logs/old-\($0).log") })
        let downloads = Set((0..<100).flatMap { folder in
            (0..<100).map { home.appending(path: "Downloads/Project \(folder)/Report \($0).txt") }
        })
        guard w.error == nil, let report = w.care?.smart.downloads, report.skipped == 0,
              report.files.count == downloads.count, Set(report.files.map(\.url)) == downloads,
              let found = w.care?.cleanup.sections.first(where: { $0.id == .logs })?.items,
              found.count == logs.count, Set(found.map(\.url)) == logs, logs.contains(selected),
              w.picks[.overview]?.count == 1, w.picks[.overview]?[selected] != nil,
              w.toolRequest == nil
        else { throw Failure.incorrectResult }
        let active = try await cancellation(w, paused: false)
        let paused = try await cancellation(w, paused: true)
        worker?.cancel()
        let reads = try await worker?.value ?? 0
        guard worker == nil || reads > 0 else { throw Failure.incorrectResult }
        gaps.sort()
        print("Deep UI files=10000 pairs=100 skips=0 stableReview=\(section-start) " +
              "expanded=\(selectionStart-section) markedRender=\(marked-start) setToRender=\(marked-selectionStart) complete=\(end-start) " +
              "logs=\(logCount) scrolls=\(scrollTimes.count) scrollMedian=\((scrollTimes[3] + scrollTimes[4])/2) scrollMax=\(scrollTimes[7]) " +
              "pulse=10ms p95Gap=\(gaps[(gaps.count-1)*95/100]) maxGap=\(gaps.last!) samples=\(gaps.count) " +
              "cancelActive=\(active) cancelPaused=\(paused) reads=\(reads)")
    }
}
