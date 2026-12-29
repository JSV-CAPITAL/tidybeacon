import AppKit
import CryptoKit
import SwiftUI
import Vision
@testable import CoveCore
@testable import TidyBeacon

/// Exercise the fixture's own native views. No global input events or system accessibility access.
@main @MainActor enum CareUI {
    enum Failure: Error { case invalidFixture, scanBlocked, missingControl, missingScroll, incorrectResult }
    static let large = CommandLine.arguments.contains("--large")
    static let projects = large ? 200 : 100
    static let logCount = large ? 4_096 : 1_024
    static let clicks = CommandLine.arguments.contains("--clicks")
    static let marks = clicks ? 128 : large ? 96 : 32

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
        for folder in 0..<projects {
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

    // The lazy list can report an estimated height with a blank footer. Locate
    // the label in the fixture's own rendered pixels before sending a single click.
    nonisolated static func showMore(_ pixels: Data, in area: NSRect) throws -> NSPoint? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(data: pixels).perform([request])
        for result in request.results ?? [] {
            guard let label = result.topCandidates(1).first?.string,
                  label.localizedCaseInsensitiveContains("more") else { continue }
            return NSPoint(x: area.minX + area.width * result.boundingBox.midX,
                           y: area.maxY - area.height * result.boundingBox.midY)
        }
        return nil
    }

    static func clickLogs(_ window: NSWindow, in list: NSScrollView, at target: NSPoint? = nil) throws {
        guard let document = list.documentView, document.window === window, document.bounds.height >= 40
        else { throw Failure.missingControl }
        try click(window, at: document.convert(target ?? NSPoint(x: document.bounds.midX, y: 22), to: nil))
    }

    static func click(_ window: NSWindow, at point: NSPoint) throws {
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

    // Search only the visible page header or fixed footer, before starting the
    // click timer. No recognition or global input runs during a measured click.
    static func button(_ title: String, in host: NSView) throws -> NSRect {
        guard let list = reviewList(host) else { throw Failure.missingControl }
        let clip = list.contentView
        let area = title.hasSuffix("Page")
            ? host.convert(NSRect(x: clip.bounds.maxX - 245, y: clip.bounds.minY, width: 245, height: 228), from: clip)
            : NSRect(x: host.bounds.midX - 200, y: host.isFlipped ? host.bounds.maxY - 64 : 0, width: 400, height: 64)
        let pixels = try render(host, in: area)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(data: pixels).perform([request])
        for result in request.results ?? [] {
            guard let text = result.topCandidates(1).first,
                  let range = text.string.range(of: "\\b\(title)\\b", options: [.regularExpression, .caseInsensitive]),
                  let frame = try text.boundingBox(for: range)?.boundingBox else { continue }
            return NSRect(x: area.minX + area.width * frame.minX,
                          y: area.minY + area.height * (host.isFlipped ? 1 - frame.maxY : frame.minY),
                          width: area.width * frame.width, height: area.height * frame.height)
        }
        print("Missing button", title, area, request.results?.compactMap { $0.topCandidates(1).first?.string } ?? [])
        throw Failure.missingControl
    }

    static func click(_ host: NSView, in area: NSRect) throws {
        guard let window = host.window else { throw Failure.missingControl }
        try click(window, at: host.convert(NSPoint(x: area.midX, y: area.midY), to: nil))
    }

    #if PAGE_CONTROLS
    static func pageClicks(_ w: Workspace, host: NSView, counter: NSRect, index: Int) async throws -> Set<URL> {
        guard let logs = w.previewGroups.first(where: { $0.id == .logs }),
              logs.shown == index + 1, logs.pages[index].items.count == SmartCleanup.Section.pageSize
        else { throw Failure.incorrectResult }
        let prior = w.previewPicks
        var both = prior
        for item in logs.pages[index].items { both[item.url] = item.bytes }
        guard both.count == prior.count + SmartCleanup.Section.pageSize else { throw Failure.incorrectResult }
        for select in [true, false, true] {
            let expected = select ? both : prior
            let amount = expected.values.reduce(0, +)
            let name = "preview.\(select ? "mark" : "unmark").\(index)"
            let area = try button(select ? "Mark Page" : "Unmark Page", in: host)
            let before = try render(host, in: counter)
            let start = ContinuousClock.now
            try click(host, in: area)
            while true {
                guard w.busy == .overview, ContinuousClock.now - start < .seconds(2) else {
                    print("Page click failed", name, area, w.previewSelection.count, w.previewSelection.bytes)
                    throw Failure.incorrectResult
                }
                try await Task.sleep(for: .milliseconds(2))
                guard w.previewPicks == expected, w.previewSelection.count == expected.count,
                      w.previewSelection.bytes == amount, try render(host, in: counter) != before else { continue }
                break
            }
            let elapsed = ContinuousClock.now - start
            print("Click control=\(name) feedback=\(elapsed) count=\(expected.count) bytes=\(amount)")
        }
        return Set(both.keys)
    }
    #endif

    static func reviewList(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.contentView.bounds.height > 100 { return scroll }
        for child in view.subviews {
            if let result = reviewList(child) { return result }
        }
        return nil
    }

    // Include cancellation propagation and final cleanup on the main actor. The
    // previous report and choice must survive both active and paused cancellation.
    static func cancellation(_ w: Workspace, host: NSView, paused: Bool) async throws -> (cancel: Duration, pause: Duration) {
        let prior = w.care?.date
        let picks = w.picks[.overview]
        let target = paused ? "Reading Downloads" : "Comparing file contents"
        w.startSmartScan(replacingSelection: true)
        while w.busy == .overview && !(w.phase == target && (1..<(projects * 100)).contains(w.count)) {
            try await Task.sleep(for: .milliseconds(2))
        }
        guard w.busy == .overview else { throw Failure.scanBlocked }
        let pause = clicks && paused ? try button("Pause Deep Scan", in: host) : nil
        let pauseStart = ContinuousClock.now
        if paused {
            if let pause { try click(host, in: pause) }
            else { w.toggleDeepPause() }
            while w.busy == .overview && !w.deepWaiting && ContinuousClock.now - pauseStart < .seconds(10) {
                try await Task.sleep(for: .milliseconds(2))
            }
            guard w.deepWaiting else { throw Failure.scanBlocked }
        }
        let pauseTime = ContinuousClock.now - pauseStart
        let cancel = clicks ? try button("Cancel Scan", in: host) : nil
        let before = try cancel.map { try render(host, in: $0) }
        let request = ContinuousClock.now
        if let cancel { try click(host, in: cancel) }
        else { w.cancel() }
        var acknowledged: ContinuousClock.Instant?
        var visible: ContinuousClock.Instant?
        while w.busy == .overview {
            guard w.locked, ContinuousClock.now - request < .seconds(30) else { throw Failure.incorrectResult }
            if w.stoppingSmartScan {
                if acknowledged == nil { acknowledged = .now }
                if let cancel, visible == nil, try render(host, in: cancel) != before { visible = .now }
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        let stopped = ContinuousClock.now
        if let cancel {
            // A fast worker can finish before a Stopping frame. Observe the
            // disappearance of the progress controls in that case.
            if let visible {
                print("Click cancel paused=\(paused) stopping=\(visible-request) unlock=\(stopped-request)")
            } else {
                while try render(host, in: cancel) == before {
                    guard ContinuousClock.now - stopped < .seconds(2) else { throw Failure.missingControl }
                    try await Task.sleep(for: .milliseconds(2))
                }
                print("Click cancel paused=\(paused) terminal=\(ContinuousClock.now-request) unlock=\(stopped-request)")
            }
        } else {
            guard let acknowledged else { throw Failure.incorrectResult }
            print("Cancel paused=\(paused) modelAck=\(acknowledged-request) unwind=\(stopped-acknowledged)")
        }
        guard w.scanNotice?.cancelled == true, w.error == nil, w.care?.date == prior, w.picks[.overview] == picks,
              w.previewPicks.isEmpty, w.previewSections.isEmpty, w.toolRequest == nil, !w.locked
        else { throw Failure.incorrectResult }
        return (stopped - request, paused ? pauseTime : .zero)
    }

    static func cancelDuringResume(_ w: Workspace) async throws {
        let prior = w.care?.date
        let picks = w.picks[.overview]
        w.startSmartScan(replacingSelection: true)
        while w.busy == .overview && w.previewSections.isEmpty {
            try await Task.sleep(for: .milliseconds(2))
        }
        guard w.busy == .overview, let page = w.previewSections.first else { throw Failure.scanBlocked }
        w.toggleDeepPause()
        while w.busy == .overview && !w.deepWaiting { try await Task.sleep(for: .milliseconds(2)) }
        for entry in page.items { w.setPreview(entry, selected: true) }
        guard !w.previewPicks.isEmpty else { throw Failure.incorrectResult }
        w.toggleDeepPause()
        guard w.recheckingPreview else { throw Failure.incorrectResult }
        w.cancel()
        guard w.stoppingSmartScan, w.locked else { throw Failure.incorrectResult }
        while w.busy != nil { try await Task.sleep(for: .milliseconds(2)) }
        guard w.scanNotice?.cancelled == true, w.care?.date == prior, w.picks[.overview] == picks,
              w.previewPicks.isEmpty, !w.locked, !w.recheckingPreview, w.error == nil else { throw Failure.incorrectResult }
        print("Cancelled during resume validation with previous results preserved")
    }

    static func checkPairs(_ report: Report?, in home: URL) throws {
        guard let report, report.skipped == 0, report.groups.count == projects else { throw Failure.incorrectResult }
        var folders = Set((0..<projects).map { home.appending(path: "Downloads/Project \($0)", directoryHint: .isDirectory).path })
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
        let worker: Task<Int, Error>? = CommandLine.arguments.contains("--load") ? Task.detached(priority: .utility) {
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
        let counter = NSRect(x: clicks ? 560 : 700, y: host.isFlipped ? 84 : host.bounds.height - 122,
                             width: clicks ? 240 : 178, height: 38)
        var section, selectionStart, marked: ContinuousClock.Instant?
        var selected = Set<URL>()
        var nextPage, expandedPage, multiStart, multiEnd: ContinuousClock.Instant?
        var redraws = [Duration]()
        var toggleStart: ContinuousClock.Instant?
        var toggleItem: SmartCleanup.Entry?
        var firstHeight: CGFloat = 0
        var settledAt: CGFloat?
        var footer: Data?
        var target: NSPoint?
        var locating = false
        var pagesShown = 0
        var before: Data?
        var scrollTimes = [Duration]()
        var scrollStart: ContinuousClock.Instant?
        var scrollTarget: CGFloat = 0
        var last = start
        var gaps = [Duration]()
        var reviewTicks = 0
        var phases = [(name: String, start: ContinuousClock.Instant)]()
        w.startSmartScan()
        guard w.busy == .overview else { throw Failure.scanBlocked }
        while w.busy == .overview {
            try await Task.sleep(for: .milliseconds(10))
            let now = ContinuousClock.now
            if phases.last?.name != w.phase { phases.append((w.phase, now)) }
            gaps.append(now - last)
            last = now
            if section != nil {
                if multiEnd != nil {
                    // Keep changing one choice while later phases are live. Wait for each redraw.
                    guard !clicks, large, redraws.count < 16, let item = toggleItem else { continue }
                    let current = try render(host, in: counter)
                    if let requested = toggleStart {
                        guard current != before else { continue }
                        redraws.append(ContinuousClock.now - requested)
                        toggleStart = nil
                    } else {
                        before = current
                        toggleStart = .now
                        w.setPreview(item, selected: !redraws.count.isMultiple(of: 2))
                    }
                    continue
                }
                guard let list = reviewList(host), let document = list.documentView,
                      document.bounds.height > list.contentView.bounds.height + 800 else { continue }
                if marked == nil {
                    #if PAGE_CONTROLS
                    if clicks {
                        selectionStart = .now
                        selected = try await pageClicks(w, host: host, counter: counter, index: 0)
                        marked = .now
                        continue
                    }
                    #endif
                    let pixels = try render(host, in: counter)
                    if selectionStart == nil, let item = w.previewSections.first?.items.first {
                        before = pixels
                        selectionStart = .now
                        selected.insert(item.url)
                        w.setPreview(item, selected: true)
                    } else if pixels != before, Set(w.previewPicks.keys) == selected {
                        marked = .now
                    }
                    continue
                }
                let clip = list.contentView
                if scrollTimes.count == 8 {
                    // Both builds must actually display a second page before testing a larger selection.
                    if nextPage == nil {
                        guard w.previewSections.allSatisfy({ $0.id == .logs }),
                              w.previewSections.reduce(0, { $0 + $1.items.count }) == logCount else { continue }
                        let bottom = document.bounds.maxY - clip.bounds.height
                        if abs(clip.bounds.minY - bottom) > 2 || settledAt != bottom {
                            footer = nil
                            settledAt = bottom
                            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: bottom))
                            list.reflectScrolledClipView(clip)
                            continue
                        }
                        guard !locating else { continue }
                        let area = NSRect(x: 2, y: document.bounds.maxY - 30, width: 280, height: 30)
                        let pixels = try render(host, in: host.convert(area, from: document))
                        guard document.bounds.maxY - clip.bounds.height == bottom else { continue }
                        if footer != pixels {
                            footer = pixels
                            locating = true
                            Task {
                                target = try? await Task.detached { try showMore(pixels, in: area) }.value
                                locating = false
                            }
                            continue
                        }
                        guard let target, area.contains(target) else { continue }
                        firstHeight = document.bounds.height
                        nextPage = .now
                        try clickLogs(window, in: list, at: target)
                    } else if expandedPage == nil {
                        pagesShown = w.previewGroups.first(where: { $0.id == .logs })?.shown ?? pagesShown
                        guard pagesShown == 2, document.bounds.height > firstHeight + 1_000 else { continue }
                        _ = try render(host, in: host.convert(clip.bounds, from: clip))
                        expandedPage = .now
                        #if PAGE_CONTROLS
                        if clicks {
                            guard clip.bounds.minY > 800, Set(w.previewPicks.keys) == selected else { throw Failure.missingScroll }
                            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: firstHeight - 120))
                            list.reflectScrolledClipView(clip)
                            try await Task.sleep(for: .milliseconds(30))
                            multiStart = .now
                            selected = try await pageClicks(w, host: host, counter: counter, index: 1)
                            multiEnd = .now
                            reviewTicks = gaps.count
                            continue
                        }
                        #endif
                        let later = w.previewSections.filter { $0.id == .logs }.flatMap(\.items).dropFirst(large ? 1 : 64).prefix(marks - 1)
                        guard later.count == marks - 1, clip.bounds.minY > 800 else { throw Failure.missingScroll }
                        before = try render(host, in: counter)
                        toggleItem = later.last
                        multiStart = .now
                        for item in later {
                            selected.insert(item.url)
                            w.setPreview(item, selected: true)
                        }
                    } else if try render(host, in: counter) != before, Set(w.previewPicks.keys) == selected {
                        multiEnd = .now
                        reviewTicks = gaps.count
                    }
                    continue
                }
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
                try clickLogs(window, in: list)
            }
            before = pixels
        }
        let end = ContinuousClock.now
        guard let section, let selectionStart, let marked, let nextPage, let expandedPage, let multiStart, let multiEnd else {
            print("Scroll steps", scrollTimes.count, "target", scrollTarget, "counter changed", marked != nil,
                  "footer captured", footer != nil, "locating", locating)
            print("Later page", firstHeight, "pages shown", pagesShown, "button", target as Any, nextPage as Any, expandedPage as Any, selected.count)
            print("Incomplete control sequence", section as Any, selectionStart as Any, w.error as Any,
                  end-start, w.care?.cleanup.count as Any)
            throw Failure.missingControl
        }
        guard scrollTimes.count == 8, redraws.count == (large && !clicks ? 16 : 0) else {
            print("Completed scroll steps", scrollTimes.count, scrollTarget, reviewList(host)?.contentView.bounds as Any)
            throw Failure.missingScroll
        }
        scrollTimes.sort()
        try checkPairs(w.care?.smart.duplicates, in: home)
        let logs = Set((0..<logCount).map { home.appending(path: "Library/Logs/old-\($0).log") })
        let downloads = Set((0..<projects).flatMap { folder in
            (0..<100).map { home.appending(path: "Downloads/Project \(folder)/Report \($0).txt") }
        })
        guard w.error == nil, let report = w.care?.smart.downloads, report.skipped == 0,
              report.files.count == downloads.count, Set(report.files.map(\.url)) == downloads,
              let found = w.care?.cleanup.sections.first(where: { $0.id == .logs })?.items,
              found.count == logs.count, Set(found.map(\.url)) == logs, selected.count == marks, selected.isSubset(of: logs),
              let final = w.picks[.overview], Set(final.keys) == selected,
              w.toolRequest == nil
        else { throw Failure.incorrectResult }
        let active = try await cancellation(w, host: host, paused: false)
        let paused = try await cancellation(w, host: host, paused: true)
        worker?.cancel()
        let reads = try await worker?.value ?? 0
        #if PAGE_CONTROLS
        try await cancelDuringResume(w)
        #endif
        guard worker == nil || reads > 0 else { throw Failure.incorrectResult }
        for (i, phase) in phases.enumerated() {
            let until = i+1 < phases.count ? phases[i+1].start : end
            print("Observed phase", phase.name, until - phase.start)
        }
        // Faster scans leave fewer idle ticks. Also compare through the same last interaction.
        let reviewGaps = gaps.prefix(reviewTicks).sorted()
        guard !reviewGaps.isEmpty else { throw Failure.incorrectResult }
        print("Review window throughMultiSelect=\(multiEnd-start) samples=\(reviewTicks) " +
              "p95Gap=\(reviewGaps[(reviewTicks-1)*95/100]) stallsOver50ms=\(reviewGaps.filter { $0 > .milliseconds(50) }.count)")
        gaps.sort()
        print("Deep UI files=\(downloads.count) pairs=\(projects) skips=0 stableReview=\(section-start) " +
              "expanded=\(selectionStart-section) markedRender=\(marked-start) setToRender=\(marked-selectionStart) complete=\(end-start) " +
              "logs=\(logCount) scrolls=\(scrollTimes.count) scrollMedian=\((scrollTimes[3] + scrollTimes[4])/2) scrollMax=\(scrollTimes[7]) " +
              "secondPage=\(expandedPage-nextPage) marked=\(selected.count) multiSelect=\(multiEnd-multiStart) " +
              "pulse=10ms p95Gap=\(gaps[(gaps.count-1)*95/100]) maxGap=\(gaps.last!) samples=\(gaps.count) " +
              "cancelActive=\(active.cancel) cancelPaused=\(paused.cancel) pause=\(paused.pause) " +
              "redraws=\(redraws.count) worstRedraw=\(redraws.max() ?? .zero) reads=\(reads)")
    }
}
