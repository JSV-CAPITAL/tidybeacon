import AppKit
import CryptoKit
import Observation
import SwiftUI
import Vision
import os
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
    #if STOP_REVIEW
    static let stopButton = "Stop Scan"
    #else
    static let stopButton = "Cancel Scan"
    #endif

    #if LIVE_REVIEW
    // Timestamp on the detached task itself. Polling on the main actor folds
    // sheet animation, task joins and rendering delays into the result.
    struct ExitProbe {
        private let exitTime = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
        private let clearingBusy = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)

        @MainActor init(_ w: Workspace) {
            w.scanWorkerExited = { [exitTime] in
                let time = ContinuousClock.now
                exitTime.withLock { $0 = time }
            }
        }

        // busy changes once after the joins. Capture willSet synchronously,
        // before the main actor can spend a frame dismissing the sheet.
        @MainActor func watchFinish(_ w: Workspace) {
            withObservationTracking {
                _ = w.busy
            } onChange: { [clearingBusy] in
                let time = ContinuousClock.now
                clearingBusy.withLock { $0 = time }
            }
        }

        func record(_ phase: String, from click: ContinuousClock.Instant, released: ContinuousClock.Instant,
                    unlocked: ContinuousClock.Instant) throws {
            guard let time = exitTime.withLock({ $0 }), let clearing = clearingBusy.withLock({ $0 }),
                  released <= time, time <= clearing, clearing <= unlocked else {
                print("Exit ordering failed", phase, "released", released, "exit", exitTime.withLock { $0 } as Any,
                      "clear", clearingBusy.withLock { $0 } as Any, "unlocked", unlocked)
                throw Failure.incorrectResult
            }
            print("Exit phase=\(phase) clickToExit=\(time-click) releaseToExit=\(time-released) exitToUnlock=\(unlocked-time) " +
                  "exitToClear=\(clearing-time) clearToObserved=\(unlocked-clearing)")
        }
    }
    #endif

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

    static func fixture(_ home: URL, gate: DispatchSemaphore?, entered: DispatchSemaphore?) throws -> Workspace {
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
        if gate != nil { try Data().write(to: home.appending(path: "Library/LaunchAgents/empty.plist")) }
        return makeWorkspace(home, gate: gate, entered: entered)
    }

    static func makeWorkspace(_ home: URL, gate: DispatchSemaphore?, entered: DispatchSemaphore?, cloud: CloudStorage = CloudStorage()) -> Workspace {
        let apps = home.appending(path: "Apps", directoryHint: .isDirectory)
        let startup = StartupItems(home: home, library: home.appending(path: "Shared")) { args in
            guard args.first == "print-disabled" else { throw Failure.invalidFixture }
            entered?.signal()
            if let gate, gate.wait(timeout: .now() + 60) != .success { throw Failure.scanBlocked }
            return "disabled services = {\n}"
        }
        return Workspace(scanner: CoveCore.Scanner(home: home), applications: Applications(home: home, applications: apps),
                         xcode: XcodeStorage(home: home), leftovers: Leftovers(home: home, applications: apps),
                         catalog: AppCatalog { throw Failure.invalidFixture }, cloud: cloud, startup: startup,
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

    static func click(_ window: NSWindow, at point: NSPoint, queued: Bool = false) throws {
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            guard let e = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
            else { throw Failure.missingControl }
            return e
        }
        let down = try event(.leftMouseDown)
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        // Queue both edges together for scan controls. Direct window delivery
        // of just the down event bypasses normal application dispatch.
        if queued { NSApp.postEvent(down, atStart: true) }
        else { window.sendEvent(down) }
    }

    // Search only the visible page header or fixed footer, before starting the
    // click timer. No recognition or global input runs during a measured click.
    static func button(_ title: String, in host: NSView, region: NSRect? = nil) throws -> NSRect {
        let area: NSRect
        if let region { area = region }
        else if title.hasSuffix("Page") {
            guard let clip = reviewList(host)?.contentView else { throw Failure.missingControl }
            area = host.convert(NSRect(x: clip.bounds.maxX - 245, y: clip.bounds.minY, width: 245, height: 228), from: clip)
        } else {
            // The fixed cancel button can be visible before a restarted scan has any list rows.
            area = NSRect(x: host.bounds.midX - 200, y: host.isFlipped ? host.bounds.maxY - 64 : 0, width: 400, height: 64)
        }
        let pixels = try render(host, in: area)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        // A sheet snapshot omits its material. Give Vision a contrasting
        // backing for dark text on transparent pixels in light appearance.
        if host.window?.isSheet == true, host.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua {
            guard let cg = NSBitmapImageRep(data: pixels)?.cgImage,
                  let context = CGContext(data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw Failure.missingControl }
            let bounds = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(bounds)
            context.draw(cg, in: bounds)
            guard let opaque = context.makeImage() else { throw Failure.missingControl }
            try VNImageRequestHandler(cgImage: opaque).perform([request])
        } else {
            try VNImageRequestHandler(data: pixels).perform([request])
        }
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

    static func click(_ host: NSView, in area: NSRect, queued: Bool = false) throws {
        guard let window = host.window else { throw Failure.missingControl }
        try click(window, at: host.convert(NSPoint(x: area.midX, y: area.midY), to: nil), queued: queued)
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
        #if LIVE_REVIEW
        let probe = ExitProbe(w)
        #endif
        #if PHASE_GATE
        let gated = CommandLine.arguments.contains("--gated")
        let release = DispatchSemaphore(value: 0)
        let held = OSAllocatedUnfairLock(initialState: false)
        let timedOut = OSAllocatedUnfairLock(initialState: false)
        let limit = projects * 100
        let last = OSAllocatedUnfairLock(initialState: "none")
        w.progressProbe = { phase, count in
            last.withLock { $0 = "\(phase) \(count)" }
            guard gated, phase == target, (1..<limit).contains(count),
                  held.withLock({ flag in defer { flag = true }; return !flag }) else { return }
            if release.wait(timeout: .now() + 15) != .success { timedOut.withLock { $0 = true } }
        }
        defer { release.signal(); w.progressProbe = nil }
        #endif
        w.startSmartScan(replacingSelection: true)
        let phaseStart = ContinuousClock.now
        while w.busy == .overview && !(w.phase == target && (1..<(projects * 100)).contains(w.count)) {
            try await Task.sleep(for: .milliseconds(2))
        }
        guard w.busy == .overview else {
            #if PHASE_GATE
            print("Last worker update", last.withLock { $0 }, "elapsed", ContinuousClock.now - phaseStart)
            #endif
            print("Missed cancellation target", target, "last phase", w.phase, "count", w.count, "error", w.error as Any)
            throw Failure.scanBlocked
        }
        print("Observed cancellation target", target, w.count, ContinuousClock.now - phaseStart)
        var pause: NSRect?
        if clicks && paused {
            // The panel is reused immediately after Stop. Confirm the rendered
            // target across an event-loop turn before sending the only click.
            let first = try button("Pause Deep Scan", in: host)
            try await Task.sleep(for: .milliseconds(16))
            let current = try button("Pause Deep Scan", in: host)
            print("Pause target", first, current, "phase", w.phase, w.count)
            guard current.contains(NSPoint(x: first.midX, y: first.midY)), w.busy == .overview,
                  w.phase == target, (1..<(projects * 100)).contains(w.count), !w.deepPaused,
                  !w.stoppingSmartScan, !w.recheckingPreview else { throw Failure.scanBlocked }
            pause = current
        }
        #if PHASE_GATE
        if gated {
            let delay = Int.random(in: 0...75)
            print("Held target jitter ms", delay)
            try await Task.sleep(for: .milliseconds(delay))
        }
        #endif
        let pauseStart = ContinuousClock.now
        if paused {
            if let pause { try click(host, in: pause, queued: true) }
            else { w.toggleDeepPause() }
            #if PHASE_GATE
            if gated { release.signal() }
            #endif
            while w.busy == .overview && !w.deepPaused && ContinuousClock.now - pauseStart < .seconds(2) {
                try await Task.sleep(for: .milliseconds(2))
            }
            guard w.deepPaused else {
                #if PHASE_GATE
                print("Pause delivered", w.pausePressed.map { $0 >= pauseStart } ?? false, "state", w.scanControl,
                      "events", w.controlEvents.suffix(5).map { $0.0 })
                #endif
                print("Pause not acknowledged", w.phase, w.count, w.scanning, ContinuousClock.now - pauseStart)
                throw Failure.scanBlocked
            }
            #if PHASE_GATE
            guard let acknowledgement = w.controlEvents.last(where: { $0.0 == .pausing }),
                  acknowledgement.1 >= pauseStart else { throw Failure.scanBlocked }
            if clicks {
                guard let pressed = w.pausePressed, pressed >= pauseStart, pressed <= acknowledgement.1 else { throw Failure.scanBlocked }
                print("Pause dispatch", pressed - pauseStart, "accept", acknowledgement.1 - pressed)
            }
            print("Pause action latency", acknowledgement.1 - pauseStart)
            #endif
            print("Pause acknowledged", ContinuousClock.now - pauseStart)
            while w.busy == .overview && !w.deepWaiting && ContinuousClock.now - pauseStart < .seconds(10) {
                try await Task.sleep(for: .milliseconds(2))
            }
            guard w.deepWaiting else {
                print("Pause did not settle", w.phase, "paused", w.deepPaused, "scanning", w.scanning, "error", w.error as Any)
                throw Failure.scanBlocked
            }
        }
        #if PHASE_GATE
        if paused && w.scanControl != .paused { throw Failure.scanBlocked }
        #endif
        let pauseTime = ContinuousClock.now - pauseStart
        var cancel: NSRect?
        if clicks {
            let deadline = ContinuousClock.now + .seconds(2)
            while cancel == nil {
                do { cancel = try button(stopButton, in: host) }
                catch Failure.missingControl where w.busy == .overview && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(30))
                }
            }
        }
        if let first = cancel {
            try await Task.sleep(for: .milliseconds(16))
            let current = try button(stopButton, in: host)
            print("Stop target", first, current, "phase", w.phase, w.count)
            guard w.busy == .overview, !w.stoppingSmartScan,
                  current.contains(NSPoint(x: first.midX, y: first.midY)) else { throw Failure.scanBlocked }
            cancel = current
        }
        let before = try cancel.map { try render(host, in: $0) }
        #if LIVE_REVIEW
        probe.watchFinish(w)
        #endif
        let request = ContinuousClock.now
        if let cancel {
            try click(host, in: cancel, queued: true)
            print("Stop dispatch", ContinuousClock.now-request, "requested", w.stoppingSmartScan, "busy", w.busy == .overview)
        }
        else { w.cancel() }
        #if PHASE_GATE
        if gated {
            release.signal()
            guard held.withLock({ $0 }), !timedOut.withLock({ $0 }) else { throw Failure.scanBlocked }
            print("Gated target confirmed", target, "pause requested", w.deepPaused)
        }
        #endif
        var acknowledged: ContinuousClock.Instant?
        var visible: ContinuousClock.Instant?
        while w.busy == .overview {
            guard w.locked, ContinuousClock.now - request < .seconds(30) else {
                print("Stop did not unlock", w.phase, w.count, "locked", w.locked, "paused", w.deepPaused,
                      "stopping", w.stoppingSmartScan, "elapsed", ContinuousClock.now-request)
                throw Failure.incorrectResult
            }
            if w.stoppingSmartScan {
                if acknowledged == nil { acknowledged = .now }
                if let cancel, visible == nil, try render(host, in: cancel) != before { visible = .now }
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        let stopped = ContinuousClock.now
        #if LIVE_REVIEW
        try probe.record(paused ? "paused" : "active", from: request, released: request, unlocked: stopped)
        #endif
        #if PHASE_GATE
        if clicks {
            guard let pressed = w.stopPressed, pressed >= request,
                  let accepted = w.controlEvents.last(where: { $0.0 == .stopping })?.1,
                  accepted >= pressed, accepted <= stopped else {
                print("Stop delivery failed", w.stopPressed as Any, w.controlEvents.suffix(4), request)
                throw Failure.incorrectResult
            }
            print("Stop action", pressed-request, "accept", accepted-pressed, "to idle", stopped-accepted)
        }
        #endif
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
        else {
            print("Stop failure", "ack", acknowledged != nil, "cancelled", w.scanNotice?.cancelled as Any,
                  "error", w.error as Any, "report retained", w.care?.date == prior, "marks retained", w.picks[.overview] == picks,
                  "preview", w.previewPicks.count, w.previewSections.count, "pending", w.toolRequest != nil, "locked", w.locked)
            throw Failure.incorrectResult
        }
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
        var number = page.items.count
        #if PHASE_GATE
        if CommandLine.arguments.contains("--gated") {
            number = Int.random(in: 1...max(1, number))
            let delay = Int.random(in: 0...40)
            print("Resume interruption marks", number, "delay ms", delay)
            try await Task.sleep(for: .milliseconds(delay))
        }
        #endif
        for entry in page.items.prefix(number) { w.setPreview(entry, selected: true) }
        guard !w.previewPicks.isEmpty else { throw Failure.incorrectResult }
        #if STOP_REVIEW
        let count = w.previewPicks.count
        #endif
        w.toggleDeepPause()
        guard w.recheckingPreview else { throw Failure.incorrectResult }
        w.cancel()
        guard w.stoppingSmartScan, w.locked else { throw Failure.incorrectResult }
        while w.busy != nil { try await Task.sleep(for: .milliseconds(2)) }
        guard w.scanNotice?.cancelled == true, w.care?.date == prior, w.picks[.overview] == picks,
              w.previewPicks.isEmpty, !w.locked, !w.recheckingPreview, w.error == nil else { throw Failure.incorrectResult }
        #if STOP_REVIEW
        guard w.stoppedPreviewCount == count else { throw Failure.incorrectResult }
        #endif
        #if PHASE_GATE
        let states = w.controlEvents.suffix(5).map { $0.0 }
        guard states == [.pausing, .paused, .resuming, .stopping, .idle] else {
            print("Unexpected control transitions", states)
            throw Failure.scanBlocked
        }
        print("Control transitions confirmed", states)
        #endif
        print("Cancelled during resume validation with previous results preserved")
    }

    #if LIVE_REVIEW
    // Keep the fixture's final startup lookup pending until both early categories have been reviewed.
    // No scan pause, launchctl invocation or cleanup approval is involved.
    // Exercise the real sheet over the dashboard. Hold the last check so every
    // version receives the same user input while the scan is still in progress.
    static func fullReview(_ w: Workspace, home: URL, window: NSWindow, gate: DispatchSemaphore, entered: DispatchSemaphore) async throws {
        func wait(_ step: String, until done: () throws -> Bool) async throws {
            let start = ContinuousClock.now
            while try !done() {
                guard w.error == nil, !w.deepPaused, ContinuousClock.now - start < .seconds(24) else {
                    print("Full review stalled", step, w.phase, w.error as Any)
                    throw Failure.scanBlocked
                }
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        let dashboard = NSHostingView(rootView: ContentView(workspace: w, metrics: Metrics()).environment(w))
        window.setContentSize(NSSize(width: 1160, height: 800))
        window.contentView = dashboard
        try await Task.sleep(for: .milliseconds(250))
        let probe = ExitProbe(w)
        w.startSmartScan()
        try await wait("early logs") { w.previewSections.contains { $0.id == .logs } }
        w.openCareFiles(early: true)
        guard let review = w.careFiles else { throw Failure.scanBlocked }
        review.filter = .init(category: .logs, order: .name)
        try await wait("sheet") { review.ready && review.matches.count == logCount && window.attachedSheet != nil }
        guard let sheet = window.attachedSheet, let host = sheet.contentView else { throw Failure.missingControl }
        try await wait("list") { reviewList(host) != nil && sheet.isVisible }
        try await Task.sleep(for: .milliseconds(400))
        guard let list = reviewList(host) else { throw Failure.missingScroll }
        let viewport = host.convert(list.contentView.bounds, from: list.contentView)
        func above(_ height: CGFloat, offset: CGFloat) -> NSRect {
            NSRect(x: viewport.minX, y: host.isFlipped ? viewport.minY - offset - height : viewport.maxY + offset,
                   width: viewport.width, height: height)
        }
        let controls = above(44, offset: 0)
        let search = above(36, offset: 44)
        let banner = above(42, offset: 78)
        let firstRow = NSRect(x: viewport.minX, y: host.isFlipped ? viewport.minY : viewport.maxY - 48,
                              width: 320, height: 48)
        try click(sheet, at: host.convert(NSPoint(x: search.minX + 54, y: search.midY), to: nil))
        try await wait("field focus") { sheet.firstResponder is NSTextView }
        let logs = (0..<logCount).map { home.appending(path: "Library/Logs/old-\($0).log") }
            .filter { $0.lastPathComponent.hasPrefix("old-1") }
        let initial = try render(host, in: firstRow)
        let typing = ContinuousClock.now
        var lastKey = typing
        for (key, code) in zip("old-1", [31, 37, 2, 27, 18]) {
            lastKey = .now
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                    context: nil, characters: String(key), charactersIgnoringModifiers: String(key),
                    isARepeat: false, keyCode: UInt16(code)) else { throw Failure.missingControl }
                sheet.sendEvent(event)
            }
            if key != "1" { try await Task.sleep(for: .milliseconds(36)) }
        }
        #if INCREMENTAL_REVIEW
        if review.filter.search == "old-1" && !review.ready {
            guard !review.visible.isEmpty, reviewList(host) != nil else { throw Failure.incorrectResult }
            w.applyCareFiles(review)
            guard w.careFiles === review else { throw Failure.incorrectResult }
        }
        #endif
        try await wait("filter ready") { review.filter.search == "old-1" && review.ready && review.matches.count == logs.count }
        let filtered = ContinuousClock.now
        try await wait("typed results") {
            try review.filter.search == "old-1" && review.ready && review.matches.count == logs.count &&
                reviewList(host) != nil && render(host, in: firstRow) != initial
        }
        print("Full typing=\(ContinuousClock.now-typing) finalKey=\(ContinuousClock.now-lastKey) matches=\(logs.count)")
        print("Search filterReady=\(filtered-lastKey) paintObserved=\(ContinuousClock.now-filtered)")
        guard review.matches.map(\.id) == logs else { throw Failure.incorrectResult }
        let row = try button("Mark Page", in: host, region: controls)
        try click(host, in: row)
        try await wait("mark") { review.selection.count == review.size }
        let expected = Set(logs.prefix(review.size))
        guard Set(review.selection.picks.keys) == expected else { throw Failure.incorrectResult }
        let paging = ContinuousClock.now
        for page in 1...4 {
            let before = try render(host, in: firstRow)
            let start = ContinuousClock.now
            try click(sheet, at: host.convert(NSPoint(x: viewport.maxX - 14, y: row.midY), to: nil))
            try await wait("page \(page)") { try review.page == page && render(host, in: firstRow) != before }
            let rendered = ContinuousClock.now
            print("Full page=\(page) feedback=\(rendered-start)")
            #if PAGE_TIMING
            guard let action = review.lastPageAction, action >= start, action <= rendered else { throw Failure.incorrectResult }
            #if PHASE_GATE
            guard let press = review.lastPagePress, press >= start, press <= action else { throw Failure.incorrectResult }
            print("Page dispatch=\(press-start) stateChange=\(action-press) observedPaint=\(rendered-action)")
            #endif
            print("Page action=\(action-start) renderAfterAction=\(rendered-action)")
            #endif
            guard review.visible.map(\.id) == Array(logs.dropFirst(page * review.size).prefix(review.size)),
                  Set(review.selection.picks.keys) == expected else { throw Failure.incorrectResult }
        }
        print("Full paging=\(ContinuousClock.now-paging)")
        try await Task.sleep(for: .milliseconds(270))
        guard let scroller = reviewList(host) else { throw Failure.missingScroll }
        let origin = scroller.contentView.bounds.minY
        let before = try render(host, in: firstRow)
        let scroll = ContinuousClock.now
        for _ in 0..<4 {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                   wheel1: -56, wheel2: 0, wheel3: 0), let event = NSEvent(cgEvent: cg)
            else { throw Failure.missingScroll }
            scroller.scrollWheel(with: event)
        }
        try await wait("scroll") {
            try abs(scroller.contentView.bounds.minY - origin) > 100 && render(host, in: firstRow) != before
        }
        print("Full scroll=\(ContinuousClock.now-scroll)")
        try await wait("anchor") { review.top != nil && review.top != review.visible.first?.id }
        guard let anchor = review.top, review.visible.contains(where: { $0.id == anchor }), w.scanning,
              Set(review.selection.picks.keys) == expected else { throw Failure.incorrectResult }
        try await wait("final scan step") { entered.wait(timeout: .now()) == .success }
        let cancel = try button(stopButton, in: host, region: banner)
        let notice = NSRect(x: banner.minX, y: banner.minY, width: 300, height: banner.height)
        let message = try render(host, in: notice)
        probe.watchFinish(w)
        let stop = ContinuousClock.now
        try click(host, in: cancel)
        try await wait("acknowledgement") { w.stoppingSmartScan }
        let ack = ContinuousClock.now
        try await wait("stopping") { try w.stoppingSmartScan && render(host, in: notice) != message }
        let stopping = ContinuousClock.now
        guard w.locked else { throw Failure.incorrectResult }
        let released = ContinuousClock.now
        gate.signal()
        try await wait("safe unlock") { !w.scanning && !w.locked }
        let ended = ContinuousClock.now
        guard w.careFiles == nil, w.scanNotice?.cancelled == true, w.toolRequest == nil, !w.moving,
              w.selectedTaskCount == 0 else { throw Failure.incorrectResult }
        try await wait("sheet dismissal") { window.attachedSheet == nil }
        let dismissed = ContinuousClock.now
        try probe.record("sheet", from: stop, released: released, unlocked: ended)
        print("Full stopping=\(stopping-stop) shutdown=\(ended-released) unlock=\(ended-stop) dismissed=\(dismissed-stop) modelAck=\(ack-stop)")
        #if STOP_REVIEW
        guard w.stoppedPreviewCount == expected.count else { throw Failure.incorrectResult }
        #endif
    }

    static func liveReview(_ w: Workspace, home: URL, window: NSWindow, gate: DispatchSemaphore, entered: DispatchSemaphore) async throws {
        @MainActor func wait(_ step: String, until done: () -> Bool) async throws {
            let start = ContinuousClock.now
            while !done() {
                guard !w.deepPaused, w.error == nil, ContinuousClock.now - start < .seconds(45) else {
                    print("Live review stalled at", step, w.phase, w.error as Any)
                    throw Failure.scanBlocked
                }
                try await Task.sleep(for: .milliseconds(3))
            }
        }
        let logs = (0..<logCount).map { home.appending(path: "Library/Logs/old-\($0).log") }
        let start = ContinuousClock.now
        w.startSmartScan()
        try await wait("early results") { !w.previewSections.isEmpty }
        w.openCareFiles(early: true)
        guard let review = w.careFiles, !w.deepPaused, review.date == nil else { throw Failure.scanBlocked }
        let initial = review.sections.count
        let host = NSHostingView(rootView: CareFileReview(workspace: w, review: review).environment(w)
            .frame(width: 960, height: 730).background(Color(nsColor: .windowBackgroundColor)))
        window.contentView = host
        let search = ContinuousClock.now
        review.filter = .init(category: .logs, search: "old-", order: .name)
        try await wait("sorted logs") { review.ready && review.matches.count == logCount && reviewList(host) != nil }
        guard let list = reviewList(host), review.page == 0, w.scanning else { throw Failure.missingControl }
        let size = SmartCleanup.Section.pageSize
        let viewport = host.convert(list.contentView.bounds, from: list.contentView)
        _ = try render(host, in: viewport)
        print("Live sorted results=\(logCount) filterToRender=\(ContinuousClock.now-search)")
        guard review.matches.map(\.id) == logs else { throw Failure.incorrectResult }
        let controls = NSRect(x: viewport.maxX - 415, y: host.isFlipped ? viewport.minY - 60 : viewport.maxY,
                              width: 415, height: 60)
        let counter = NSRect(x: viewport.minX, y: host.isFlipped ? viewport.maxY : viewport.minY - 40,
                             width: 340, height: 40)
        var expected = Dictionary(uniqueKeysWithValues: review.matches.prefix(size).map { ($0.id, $0.item.bytes) })
        for select in [true, false, true] {
            let title = select ? "Mark Page" : "Unmark Page"
            let area = try button(title, in: host, region: controls)
            let before = try render(host, in: counter)
            let clickStart = ContinuousClock.now
            try click(host, in: area)
            repeat {
                guard ContinuousClock.now - clickStart < .seconds(3) else { throw Failure.missingControl }
                try await Task.sleep(for: .milliseconds(2))
            } while try render(host, in: counter) == before
            let bytes = select ? expected.values.reduce(0, +) : 0
            guard review.selection.picks == (select ? expected : [:]), review.selection.bytes == bytes,
                  review.selection.count == (select ? size : 0), w.scanning, !w.deepPaused else { throw Failure.incorrectResult }
            print("Live \(title) feedback=\(ContinuousClock.now-clickStart) count=\(review.selection.count) bytes=\(bytes)")
        }
        // The rightmost button on the same row is Next Page.
        let row = try button("Unmark Page", in: host, region: controls)
        let first = try render(host, in: viewport)
        let pageStart = ContinuousClock.now
        try click(window, at: host.convert(NSPoint(x: viewport.maxX - 14, y: row.midY), to: nil))
        repeat {
            guard ContinuousClock.now - pageStart < .seconds(3) else { throw Failure.missingScroll }
            try await Task.sleep(for: .milliseconds(5))
        } while try review.page != 1 || render(host, in: viewport) == first
        guard review.visible.map(\.id) == Array(logs[size..<(2 * size)]) else { throw Failure.incorrectResult }
        print("Live page change=\(ContinuousClock.now-pageStart)")
        // Wait for the lazy stack to finish its own page transition before moving the viewport.
        try await Task.sleep(for: .milliseconds(300))
        guard let second = reviewList(host) else { throw Failure.missingScroll }
        let clip = second.contentView
        let origin = clip.bounds.minY
        let before = try render(host, in: viewport)
        // Deliver a wheel gesture only to this fixture. Moving the clip view bypasses SwiftUI's scroll binding.
        for _ in 0..<5 {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                   wheel1: -56, wheel2: 0, wheel3: 0), let event = NSEvent(cgEvent: cg)
            else { throw Failure.missingScroll }
            second.scrollWheel(with: event)
            try await Task.sleep(for: .milliseconds(32))
        }
        try await Task.sleep(for: .milliseconds(400))
        print("Live scroll origin", origin, "offset", clip.bounds.minY, "top", review.top?.lastPathComponent ?? "nil")
        guard abs(clip.bounds.minY - origin) > 100, try render(host, in: viewport) != before,
              review.top != logs[size] else { throw Failure.missingScroll }
        guard let anchor = review.top, logs[size..<(2 * size)].contains(anchor) else { throw Failure.missingScroll }
        try await wait("later category") { review.sections.contains { $0.id == .copies } && review.ready }
        guard review.sections.count > initial, review.page == 1, review.top == anchor, review.selection.picks == expected,
              !w.deepPaused, !w.recheckingPreview, w.scanning else { throw Failure.incorrectResult }

        review.filter = .init(category: .copies, search: "/Downloads/Project", order: .size)
        try await wait("filtered duplicates") { review.ready && review.matches.count == projects }
        guard review.hiddenCount == size, review.page == 0, let copy = review.matches.first?.item,
              let keeper = copy.keeper, keeper.url.pathComponents.starts(with: home.appending(path: "Downloads").pathComponents)
        else { throw Failure.incorrectResult }
        review.selection.set([copy], selected: true)
        guard review.selection.count == size + 1, review.hiddenCount == size else { throw Failure.incorrectResult }
        // Replace two generated files in the private fixture after selection, before final validation.
        try Data("new log".utf8).write(to: logs[0], options: .atomic)
        try Data("new keeper".utf8).write(to: keeper.url, options: .atomic)
        expected[logs[0]] = nil
        review.filter = .init()
        #if DETACHED_REVIEW
        try await wait("first held scan") { entered.wait(timeout: .now()) == .success }
        #endif
        gate.signal()
        try await wait("final checks") { !w.scanning && review.date != nil && review.ready }
        try checkPairs(w.care?.smart.duplicates, in: home)
        guard w.careFiles?.id == review.id, review.date == w.care?.date,
              review.selection.picks == expected, review.hiddenCount == 0, w.selectedTaskCount == 0,
              w.toolRequest == nil else { throw Failure.incorrectResult }
        w.applyCareFiles(review)
        guard w.picks[.overview] == expected, w.careFiles == nil, w.toolRequest == nil else { throw Failure.incorrectResult }
        w.reviewTasks()
        guard w.toolRequest != nil, !w.moving else { throw Failure.incorrectResult }
        w.toolRequest = nil
        let prior = w.care?.date
        w.startSmartScan(replacingSelection: true)
        try await wait("restart") { !w.previewSections.isEmpty }
        w.openCareFiles(early: true)
        guard w.careFiles != nil, !w.deepPaused else { throw Failure.incorrectResult }
        #if STOP_REVIEW
        guard let early = w.careFiles else { throw Failure.incorrectResult }
        early.filter = .init(category: .logs, search: "old-", order: .name)
        let secondHost = NSHostingView(rootView: CareFileReview(workspace: w, review: early).environment(w)
            .frame(width: 960, height: 730).background(Color(nsColor: .windowBackgroundColor)))
        window.contentView = secondHost
        try await wait("restart logs") { early.ready && early.matches.count >= 2 && reviewList(secondHost) != nil }
        let retained = early.matches[0].item
        let changed = early.matches[1].item
        #if FINAL_DRAFT
        try await early.save(using: w.scanner, replacing: nil, updating: true)
        #endif
        #if PHASE_GATE
        for i in 0..<8 {
            let delay = Int.random(in: 0...12)
            print("Autosave gap ms", delay)
            try await Task.sleep(for: .milliseconds(delay))
            early.selection.set([retained], selected: i.isMultiple(of: 2))
            _ = early.flush(in: w)
        }
        #endif
        early.selection.set([retained, changed], selected: true)
        guard let bounds = reviewList(secondHost)?.contentView else { throw Failure.missingScroll }
        let region = secondHost.convert(bounds.bounds, from: bounds)
        let footer = NSRect(x: region.minX, y: secondHost.isFlipped ? region.maxY : region.minY - 90,
                            width: region.width, height: 90)
        // A new hosting view can paint its footer before it finishes laying out the list.
        // Check target stability across a display turn. Never retry a missed click.
        let initialClose = try button("Close Review", in: secondHost, region: footer)
        try await Task.sleep(for: .milliseconds(32))
        let close = try button("Close Review", in: secondHost, region: footer)
        print("Close target", initialClose, close, "ready", early.ready, "hidden", early.hiddenCount)
        guard close.contains(NSPoint(x: initialClose.midX, y: initialClose.midY)),
              early.ready, early.hiddenCount == 0, w.careFiles === early, w.scanning, !w.recheckingPreview
        else { throw Failure.scanBlocked }
        let closeStart = ContinuousClock.now
        let delivery = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { event in
            if event.windowNumber == window.windowNumber {
                print("Close event", event.type.rawValue, event.locationInWindow, "elapsed", ContinuousClock.now-closeStart)
            }
            return event
        }
        defer { if let delivery { NSEvent.removeMonitor(delivery) } }
        try click(secondHost, in: close, queued: true)
        do {
            try await wait("close without stopping") { w.careFiles == nil }
        } catch {
            #if PHASE_GATE
            print("Close delivered", w.closePressed.map { $0 >= closeStart } ?? false, "closing", early.closing,
                  "worker joined", early.workerJoined != nil, "draft joined", early.draftJoined != nil)
            #endif
            print("Close timeout ready", early.ready, "same review", w.careFiles === early,
                  "stopping", w.stoppingSmartScan, "rechecking", w.recheckingPreview,
                  "hidden", early.hiddenCount, "key window", window.isKeyWindow)
            throw error
        }
        #if PHASE_GATE
        guard let pressed = w.closePressed, pressed >= closeStart, let joined = early.workerJoined,
              let savedAt = early.draftJoined, savedAt >= joined, joined >= pressed else { throw Failure.incorrectResult }
        print("Close dispatch", pressed-closeStart, "handler and worker", joined-pressed,
              "pending writes", savedAt-joined, "observed dismissal", ContinuousClock.now-savedAt)
        #endif
        print("Close click to dismissal", ContinuousClock.now - closeStart)
        guard w.scanning, !w.stoppingSmartScan, w.previewPicks == early.selection.picks else { throw Failure.incorrectResult }
        try await wait("second duplicates") { w.previewSections.contains { $0.id == .copies } }
        w.openCareFiles(early: true)
        guard let reopened = w.careFiles, reopened.filter == early.filter, reopened.selection.picks == early.selection.picks,
              let duplicate = reopened.sections.first(where: { $0.id == .copies })?.items.first,
              let newKeeper = duplicate.keeper,
              newKeeper.url.pathComponents.starts(with: home.appending(path: "Downloads").pathComponents),
              changed.url.pathComponents.starts(with: home.appending(path: "Library/Logs").pathComponents)
        else { throw Failure.incorrectResult }
        #if FINAL_DRAFT
        guard let saved = try await w.scanner.careDraft(), saved.count == 2 else { throw Failure.incorrectResult }
        try await reopened.save(using: w.scanner, replacing: saved, updating: true)
        reopened.flush(in: w)
        #endif
        reopened.selection.set([duplicate], selected: true)
        #endif
        #if DETACHED_REVIEW
        try await wait("second held scan") { entered.wait(timeout: .now()) == .success }
        #endif
        let cancel = ContinuousClock.now
        w.cancel()
        #if DETACHED_REVIEW
        try await wait("independent dismissal") { w.careFiles == nil }
        guard w.locked, w.stoppingSmartScan else { throw Failure.incorrectResult }
        print("Dismissed while worker held, still locked", ContinuousClock.now - cancel)
        #endif
        gate.signal()
        try await wait("cancel") { !w.scanning }
        guard w.careFiles == nil, !w.locked, w.scanNotice?.cancelled == true, w.care?.date == prior,
              w.picks[.overview] == expected, w.toolRequest == nil else { throw Failure.incorrectResult }
        print("Live review scroll=preserved pairs=\(projects) skips=0 retained=\(expected.count) changed=2 " +
              "confirmed=false cancel=\(ContinuousClock.now-cancel) elapsedWithGate=\(ContinuousClock.now-start)")
        #if STOP_REVIEW
        guard w.stoppedPreviewCount == 3 else { throw Failure.incorrectResult }
        #if DETACHED_REVIEW
        #if !FINAL_DRAFT
        try await w.saveStoppedPreview(replacing: nil)
        #endif
        let persisted = try await w.scanner.careDraft()
        guard let persisted, persisted.count == 3 else { throw Failure.incorrectResult }
        #if !FINAL_DRAFT
        try await w.scanner.forgetCareDraft(persisted)
        #endif
        print("Stopped marks checkpointed without approval")
        #endif
        try Data("replaced after stop".utf8).write(to: changed.url, options: .atomic)
        try Data("keeper replaced after stop".utf8).write(to: newKeeper.url, options: .atomic)
        #if FINAL_DRAFT
        if CommandLine.arguments.contains("--interrupt") {
            try Data(retained.url.path.utf8).write(to: home.appending(path: "expected.txt"))
            print("Interrupting disposable process after checkpoint")
            _exit(73)
        }
        w.forgetStoppedPreview()
        guard w.stoppedPreviewCount == 0, let disk = try await CoveCore.Scanner(home: home).careDraft(),
              disk.id == persisted.id else { throw Failure.incorrectResult }
        w.resumeCareDraft(disk)
        #else
        w.resumeStoppedPreview()
        #endif
        guard w.scanning, w.toolRequest == nil else { throw Failure.incorrectResult }
        gate.signal()
        try await wait("resume stopped marks") { !w.scanning }
        guard let resumed = w.careFiles, resumed.date != nil, resumed.date == w.care?.date, resumed.date != prior,
              resumed.selection.picks == [retained.url: retained.bytes], w.stoppedPreviewCount == 0,
              w.toolRequest == nil, !w.moving, w.selectedTaskCount == 0 else { throw Failure.incorrectResult }
        #if FINAL_DRAFT
        try await w.scanner.forgetCareDraft(disk)
        print("Reopened from disk without in-memory stopped marks")
        #endif
        print("Close Review kept scan and marks. Stop retained 3 marks. Fresh resume kept 1 and cleared changed file and keeper. No approval.")
        #endif
    }
    #endif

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

    static func loadWorker(_ home: URL) throws -> Task<Int, Error>? {
        let file = home.appending(path: "worker.dat")
        try Data(repeating: 31, count: 270_000).write(to: file)
        return CommandLine.arguments.contains("--load") ? Task.detached(priority: .utility) {
            var reads = 0
            while !Task.isCancelled {
                try autoreleasepool { _ = SHA256.hash(data: try Data(contentsOf: file)) }
                reads += 1
            }
            return reads
        } : nil
    }

    #if PHASE_GATE
    struct Panels: View {
        var cleanup: AdvancedStorage.Report? = nil
        var storage: AdvancedStorage? = nil
        let workspace: Workspace
        var body: some View {
            VStack {
                if workspace.locked { ProgressView() }
                else if workspace.page == .advanced, let cleanup {
                    AdvancedReview(workspace: workspace, report: cleanup, recheckStorage: storage, rescan: {})
                } else if workspace.page == .similar, let report = workspace.reports[.similar] {
                    SavedDuplicates(workspace: workspace)
                    SimilarReview(workspace: workspace, report: report)
                } else if workspace.page == .cloud, let inventory = workspace.cloudInventory {
                    InventoryPanel(workspace: workspace, report: inventory)
                } else if let report = workspace.reports[.duplicates] {
                    SavedDuplicates(workspace: workspace)
                    Review(workspace: workspace, report: report).id(report.date)
                }
            }.frame(width: 990, height: 730).padding(12)
        }
    }

    static func panelReview(_ home: URL) async throws {
        let worker = try loadWorker(home)
        defer { worker?.cancel() }
        let fm = FileManager.default
        let root = home.appending(path: "Documents", directoryHint: .isDirectory)
        let cloud = home.appending(path: "Synthetic", directoryHint: .isDirectory)
        let photos = cloud.appending(path: "Pictures", directoryHint: .isDirectory)
        for dir in [root, photos, home.appending(path: "Library/Application Support")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        for n in 0..<18 { try Data(repeating: UInt8(n/2), count: 4096).write(to: root.appending(path: "Sample\(n).txt")) }
        for name in ["one","two","pin","remote","busy"] {
            try Data(repeating: 7,count: 8192).write(to: photos.appending(path: name))
        }
        let storage = CloudStorage(root: cloud, pinned: { $0.lastPathComponent == "pin" }, status: {
            switch $0.lastPathComponent { case "remote": .cloudOnly; case "busy": .uncertain; default: .downloaded }
        }, evict: { _ in throw Failure.invalidFixture })
        let w = makeWorkspace(home, gate: nil, entered: nil, cloud: storage)
        w.showingGuide = false
        w.page = .duplicates
        w.duplicatePass(root, .resume)
        let host = NSHostingView(rootView: Panels(workspace: w).environment(w).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 1014,height: 754), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        @MainActor func settle(_ step: String, _ check: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while w.scanning || !check() {
                guard w.error == nil, ContinuousClock.now < deadline else {
                    print("Panel stalled", step, w.error as Any, "picks", w.picks[.duplicates]?.count as Any, "groups", w.reports[.duplicates]?.groups.count as Any, "cloud", w.inventoryMarks.count)
                    throw Failure.incorrectResult
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(280))
            guard !w.moving else { throw Failure.incorrectResult }
            print("Panel passed", step)
        }
        @MainActor func press(_ name: String) throws {
            var region = host.bounds
            if name == "Smart Select" {
                // Skip the explanatory header that also names this action.
                if host.isFlipped { region.origin.y += 122 }
                region.size.height -= 122
            }
            if name == "Keep this" { region.size.width /= 3 }
            let target = try button(name, in: host, region: region)
            print("Panel click", name, target)
            try click(host, in: target, queued: true)
        }
        try await settle("indexed") { w.reports[.duplicates]?.duplicateIndex?.pages == 2 }
        try press("Smart Select")
        try await settle("mark first") { w.picks[.duplicates]?.count == 8 }
        try press("Next")
        try await settle("kept hidden") { w.reports[.duplicates]?.duplicateIndex?.page == 1 && w.picks[.duplicates]?.count == 8 }
        try press("Smart Select")
        try await settle("mark second") { w.picks[.duplicates]?.count == 9 }
        try press("Review Selection")
        try await settle("fresh duplicate plan") { w.plan?.files.count == 9 && w.plan?.keepers.count == 9 }
        w.plan = nil
        w.picks[.duplicates] = [:]
        let images = home.appending(path: "Pictures", directoryHint: .isDirectory)
        try fm.createDirectory(at: images, withIntermediateDirectories: true)
        for n in [120, 180, 240] {
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw Failure.invalidFixture }
            guard let pixels = bitmap.bitmapData else { throw Failure.invalidFixture }
            for y in 0..<n {
                for x in 0..<n {
                    let i = y * bitmap.bytesPerRow + 4 * x
                    for c in 0..<3 { pixels[i+c] = x < n/3 ? 0 : 255 }
                    pixels[i+3] = 255
                }
            }
            guard let data = bitmap.representation(using: .png, properties: [:]) else { throw Failure.invalidFixture }
            try data.write(to: images.appending(path: "Image\(n).png"))
        }
        w.page = .similar
        w.duplicatePass(images, .resume)
        try await settle("visual matches") { w.reports[.similar]?.photoGroups.count == 1 }
        guard let pictures = w.reports[.similar]?.photoGroups.first, pictures.count == 3 else { throw Failure.incorrectResult }
        let comparison = NSHostingView(rootView: PhotoComparison(workspace: w, group: pictures, left: 0, right: 1).background(Color(nsColor: .windowBackgroundColor)))
        let sheet = NSWindow(contentRect: NSRect(origin: .zero, size: comparison.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.contentView = comparison
        sheet.orderBack(nil)
        defer { sheet.close() }
        try await settle("previews loaded") { true }
        let frame = comparison.bounds
        let left = NSRect(x: 80, y: 145, width: 250, height: 140)
        let right = left.offsetBy(dx: 420, dy: 0)
        let beforeLeft = try render(comparison, in: left), beforeRight = try render(comparison, in: right)
        try click(comparison, in: button(#"Zoom\s*In"#, in: comparison, region: frame), queued: true)
        try await settle("zoom both") {
            guard let a = try? render(comparison, in: left), let b = try? render(comparison, in: right) else { return false }
            return a != beforeLeft && b != beforeRight
        }
        let zoomLeft = try render(comparison, in: left), zoomRight = try render(comparison, in: right)
        let start = comparison.convert(NSPoint(x: left.midX, y: left.midY), to: nil)
        let drag: [(NSEvent.EventType, CGFloat)] = [(.leftMouseDown,0),(.leftMouseDragged,15),(.leftMouseDragged,50),(.leftMouseUp,50)]
        for (type, dx) in drag.reversed() {
            guard let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: start.x + dx, y: start.y),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { throw Failure.missingControl }
            NSApp.postEvent(event, atStart: true)
        }
        try await settle("synchronized pan") {
            guard let a = try? render(comparison, in: left), let b = try? render(comparison, in: right) else { return false }
            return a != zoomLeft && b != zoomRight
        }
        print("Synchronized pan verified")
        let half = frame.divided(atDistance: frame.width/2, from: .maxXEdge).slice
        let next = try button("Next", in: comparison, region: half)
        print("Next target", next)
        try click(comparison, in: next, queued: true)
        try await settle("navigate right") { true }
        _ = try button("Image240", in: comparison, region: half)
        try click(comparison, in: button("Reset", in: comparison, region: frame), queued: true)
        try await settle("reset left") { (try? render(comparison, in: left)) == beforeLeft }
        _ = try button("Image120", in: comparison, region: frame.divided(atDistance: frame.width/2, from: .minXEdge).slice)
        sheet.orderOut(nil)
        try press("Keep this")
        try await settle("custom keeper") { w.picks[.similar]?.count == 2 }
        guard let chosen = pictures.first?.file, w.picks[.similar]?[chosen.url] == nil else { throw Failure.incorrectResult }
        try press("Review Selection")
        try await settle("override reviewed") { w.plan?.keepers.count == 2 && w.plan?.keepers.values.allSatisfy { $0.url == chosen.url } == true }
        w.plan = nil
        try press("Clear Group")
        try await settle("clear override") { w.picks[.similar]?.isEmpty == true }
        try press("Select Extras")
        try await settle("image marked") { w.picks[.similar]?.count == 2 }
        try press("Review Selection")
        try await settle("image keeper") { w.plan?.comparesImages == true && w.plan?.keepers.count == 2 }
        w.plan = nil
        w.picks[.similar] = [:]
        try SignedCacheFixture.create(home, folder: "Slack", id: "com.tinyspeck.slackmacgap")
        try SignedCacheFixture.create(home, folder: "Insomnia", id: "com.insomnia.app")
        let scanner = AdvancedStorage(home: home, now: { Date()+40*86400 })
        let report = try scanner.scan(includeManaged: false) { _ in false }
        print("Fixture cache issues", report.cacheIssues.map(\.reason))
        guard report.applications.count == 2, report.applications.first?.verified == true else { throw Failure.invalidFixture }
        w.page = .advanced
        host.rootView = Panels(cleanup: report, storage: scanner, workspace: w).environment(w).background(Color(nsColor: .windowBackgroundColor))
        try await settle("verified app") { true }
        try press("Insomnia . Graphics cache")
        try await settle("app checkbox") { true }
        _ = try button("Unmark app", in: host, region: host.bounds)
        try press("Recheck Slack")
        try await settle("other checkbox still checked") {
            (try? button("Slack rechecked", in: host, region: host.bounds)) != nil
        }
        _ = try button("Unmark app", in: host, region: host.bounds)
        try press("Review Selection")
        try await settle("app confirmation") { w.toolRequest != nil }
        guard case .advanced(let items) = w.toolRequest?.action, items.count == 1,
              items[0].url.deletingLastPathComponent().lastPathComponent == "Insomnia", items[0].url.lastPathComponent == "GPUCache", fm.fileExists(atPath: items[0].url.path)
        else { throw Failure.incorrectResult }
        w.toolRequest = nil
        w.indexCloud(.resume)
        try await settle("indexed cloud") { w.cloudInventory?.examined == 5 }
        try press("Folder Map")
        try await settle("map") { w.cloudInventory?.query.mapOpen == true }
        try press("Synthetic")
        try await settle("account") { w.cloudInventory?.query.folder == cloud.path }
        try press("Pictures")
        try await settle("folder") { w.cloudInventory?.query.folder == photos.path }
        try press("Review Folder Files")
        try await settle("folder list") { w.cloudInventory?.query.mapOpen == false }
        try press("Mark eligible")
        try await settle("protected excluded") { Set(w.inventoryMarks.keys.map(\.lastPathComponent)) == ["one","two"] }
        try press("Review Downloads")
        try await settle("confirmation only") { w.toolRequest != nil }
        guard case .cloud(let files) = w.toolRequest?.action, files.count == 2,
              try fm.contentsOfDirectory(atPath: root.path).count == 18,
              try fm.contentsOfDirectory(atPath: photos.path).count == 5 else { throw Failure.incorrectResult }
        worker?.cancel()
        let reads = try await worker?.value ?? 0
        guard worker == nil || reads > 0 else { throw Failure.incorrectResult }
        print("Panel worker reads", reads)
        print("Duplicate, image, cache and cloud panels passed without approval, moves or evictions")
    }

    static func queueReview(_ home: URL) async throws {
        let fm = FileManager.default
        let root = home.appending(path: "Documents", directoryHint: .isDirectory)
        for path in [root, home.appending(path: "Library/Application Support")] {
            try fm.createDirectory(at: path, withIntermediateDirectories: true)
        }
        for i in 0..<105 { try Data([1]).write(to: root.appending(path: "Sample\(i).txt")) }
        let w = makeWorkspace(home, gate: nil, entered: nil)
        w.showingGuide = false
        w.page = .activity
        let folder = try w.scanner.explore(root).reviewFolder(root)
        var query = FileQuery()
        query.filter = .all
        query.filter.requireBoth = true
        let proposal = try await folder.propose(.select, query: query, category: .all, order: .path,
            chosen: .init(), prior: .init(), capacity: BulkCleanup.explorerCapacity, using: w.scanner)
        guard proposal.added == 105 else { throw Failure.invalidFixture }
        try await w.queueExplorer(proposal.selection)
        guard let history = w.history, history.remaining.first?.remaining == 105 else { throw Failure.invalidFixture }
        let host = NSHostingView(rootView: CleanupRecoveryReview(workspace: w, history: history, tab: .untouched)
            .environment(w).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(450))
        let area = try button("Review Next Batch", in: host, region: host.bounds)
        try Data([2]).write(to: root.appending(path: "Sample0.txt"), options: .atomic)
        try click(host, in: area)
        let deadline = ContinuousClock.now + .seconds(15)
        while w.toolRequest == nil && w.error == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let retry = w.toolRequest?.retry, retry.remaining, retry.total == 100, retry.reviewed == 99,
              !w.moving, w.history?.records.isEmpty == true, try fm.contentsOfDirectory(atPath: root.path).count == 105
        else { print("Queue review error", w.error as Any, w.toolRequest?.retry?.reviewed as Any); throw Failure.incorrectResult }
        print("Queue click rechecked 100 of 105, offered 99, no confirmation or moves")
    }
    #endif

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
        #if PHASE_GATE
        if CommandLine.arguments.contains("--panels") { return try await panelReview(home) }
        if CommandLine.arguments.contains("--queue") { return try await queueReview(home) }
        if CommandLine.arguments.contains("--reopen") {
            let fresh = makeWorkspace(home, gate: nil, entered: nil)
            fresh.showingGuide = false
            let expected = try String(contentsOf: home.appending(path: "expected.txt"), encoding: .utf8)
            guard !fresh.maintenance.updates, !fresh.maintenance.malware,
                  let saved = try await fresh.scanner.careDraft(), saved.count == 3,
                  fresh.stoppedPreviewCount == 0 else { throw Failure.invalidFixture }
            fresh.resumeCareDraft(saved)
            let deadline = ContinuousClock.now + .seconds(60)
            while fresh.scanning && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            guard !fresh.scanning, fresh.error == nil, let review = fresh.careFiles, review.date != nil,
                  review.selection.count == 1, review.selection.picks.keys.first?.path == expected,
                  fresh.toolRequest == nil, fresh.selectedTaskCount == 0, !fresh.moving else { throw Failure.incorrectResult }
            print("Fresh process retained one unchanged mark, dropped stale file and keeper, no approval")
            return
        }
        #endif
        let full = CommandLine.arguments.contains("--full")
        let gate = (full || CommandLine.arguments.contains("--live")) ? DispatchSemaphore(value: 0) : nil
        defer { gate?.signal() }
        let entered = DispatchSemaphore(value: 0)
        let w = try fixture(home, gate: gate, entered: entered)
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

        let worker = try loadWorker(home)
        defer { worker?.cancel() }
        #if LIVE_REVIEW
        if let gate {
            if full {
                try await fullReview(w, home: home, window: window, gate: gate, entered: entered)
            } else {
                try await liveReview(w, home: home, window: window, gate: gate, entered: entered)
            }
            worker?.cancel()
            let reads = try await worker?.value ?? 0
            guard worker == nil || reads > 0 else { throw Failure.incorrectResult }
            print("Live worker reads=\(reads)")
            return
        }
        #endif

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
        #if PHASE_GATE
        guard let times = w.care?.smart.phaseTimes else { throw Failure.incorrectResult }
        for key in ["inventory", "filter", "duplicates"] {
            guard let value = times[key], value >= .zero else { throw Failure.incorrectResult }
            print("Scanner \(key)=\(value)")
        }
        #endif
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
        #if PHASE_GATE
        if CommandLine.arguments.contains("--gated") {
            for _ in 0..<9 { try await cancelDuringResume(w) }
            for _ in 0..<2 {
                _ = try await cancellation(w, host: host, paused: false)
                _ = try await cancellation(w, host: host, paused: true)
            }
        }
        #endif
        #endif
        #if PHASE_GATE
        if CommandLine.arguments.contains("--gated") {
            let previous = w.care?.date
            w.startSmartScan(replacingSelection: true)
            let limit = ContinuousClock.now + .seconds(10)
            while w.scanning && w.previewSections.isEmpty && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(2))
            }
            guard w.scanning, !w.previewSections.isEmpty else { throw Failure.scanBlocked }
            w.toggleDeepPause()
            while w.scanning && !w.deepWaiting && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(2))
            }
            guard w.deepWaiting, w.deepPaused, w.locked else { throw Failure.scanBlocked }
            w.toggleDeepPause()
            let end = ContinuousClock.now + .seconds(60)
            while w.scanning && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
            guard !w.locked, !w.deepPaused, w.error == nil, w.care?.date != previous,
                  w.care?.smart.downloads?.files.count == downloads.count, w.toolRequest == nil else {
                throw Failure.incorrectResult
            }
            try checkPairs(w.care?.smart.duplicates, in: home)
            print("Successful pause and resume retained all downloads and pairs")
        }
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
