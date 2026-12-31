import Foundation

/// One controller per manual Deep Scan. Only synchronous scanner checkpoints wait.
/// Neither a timeout nor an in-flight helper command is suspended mid-request.
public final class CarePacing: @unchecked Sendable {
    @TaskLocal public static var current: CarePacing?

    private let condition = NSCondition()
    private var paused = false
    private var stopped = false
    private var limited = false
    private var nextSample = ContinuousClock.now
    private var nextYield = ContinuousClock.now
    private var interactingUntil = ContinuousClock.now
    private var slowUntil = ContinuousClock.now
    private var yieldSeconds: TimeInterval = 0
    private var progress: (phase: String, count: Int, time: ContinuousClock.Instant)?
    private let busy: @Sendable () -> Bool
    private let conservingPower: @Sendable () -> Bool
    private let changed: @Sendable (_ paused: Bool, _ limited: Bool) -> Void

    public convenience init(changed: @escaping @Sendable (Bool, Bool) -> Void) {
        self.init(busy: { FileUseChecks.highLoadAdvice != nil }, conservingPower: {
            let info = ProcessInfo.processInfo
            return info.isLowPowerModeEnabled || info.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        }, changed: changed)
    }

    init(busy: @escaping @Sendable () -> Bool, conservingPower: @escaping @Sendable () -> Bool = { false },
         changed: @escaping @Sendable (Bool, Bool) -> Void) {
        self.busy = busy
        self.conservingPower = conservingPower
        self.changed = changed
    }

    public func stop() {
        condition.lock()
        stopped = true
        paused = false
        condition.broadcast()
        condition.unlock()
    }

    var allowOverlap: Bool {
        condition.lock()
        defer { condition.unlock() }
        return !stopped && !limited && ContinuousClock.now >= slowUntil
    }

    public func setPaused(_ value: Bool) {
        condition.lock()
        paused = value && !stopped
        condition.broadcast()
        condition.unlock()
    }

    /// Briefly favor a user's open, scroll or selection over intermediate counts.
    public func interacting(at now: ContinuousClock.Instant = .now) {
        condition.lock()
        interactingUntil = now + .milliseconds(220)
        condition.unlock()
    }

    /// Throttle only intermediate UI counts. Check results and preview events
    /// bypass this gate, as do phase changes, resets and the first positive count.
    public func shouldPublish(_ phase: String, _ count: Int, at now: ContinuousClock.Instant = .now) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        if let progress, progress.phase == phase {
            if count == progress.count { return false }
            let interval = now < interactingUntil || now < slowUntil ? 180 : limited ? 90 : 40
            if progress.count > 0, count > progress.count,
               now - progress.time < .milliseconds(interval) { return false }
        }
        progress = (phase, count, now)
        return true
    }

    public func previewBudget(at now: ContinuousClock.Instant = .now) -> (pages: Int, delayMS: Int) {
        condition.lock()
        defer { condition.unlock() }
        // Longer waits stack up across hundreds of pages. Limit time per turn in the consumer.
        if now < slowUntil {
            return now < interactingUntil ? (4, 12) : (8, 8)
        }
        if now < interactingUntil { return (8, 8) }
        return limited ? (12, 6) : (16, 4)
    }

    /// Coalesce search updates while scrolling or when the event queue is slow.
    public func reviewInterval(at now: ContinuousClock.Instant = .now) -> Int {
        condition.lock()
        defer { condition.unlock() }
        if now < slowUntil { return 400 }
        if now < interactingUntil { return 250 }
        return limited ? 180 : 100
    }

    func observeLatency(_ duration: Duration) {
        guard duration >= .milliseconds(25) else { return }
        condition.lock()
        slowUntil = .now + .seconds(2)
        yieldSeconds = 0.006
        condition.unlock()
    }

    static func checkpoint() throws {
        try Task.checkCancellation()
        try current?.waitIfNeeded()
    }

    private func waitIfNeeded() throws {
        condition.lock()
        defer { condition.unlock() }
        if stopped { throw CancellationError() }
        if paused {
            changed(true, limited)
            while paused {
                try Task.checkCancellation()
                _ = condition.wait(until: Date(timeIntervalSinceNow: 0.2))
            }
            changed(false, limited)
        }
        try Task.checkCancellation()
        if stopped { throw CancellationError() }
        let now = ContinuousClock.now
        if now >= nextSample {
            // One-minute load may stay high after contention ends. Give actual
            // UI queue delay and slow file reads more weight than that average.
            DispatchQueue.main.async { [weak self] in self?.observeLatency(now.duration(to: .now)) }
            if now < slowUntil { yieldSeconds = 0.006 }
            else if conservingPower() { yieldSeconds = 0.004 }
            else { yieldSeconds = busy() ? 0.001 : 0 }
            let slow = yieldSeconds > 0
            if slow != limited {
                limited = slow
                changed(false, slow)
            }
            nextSample = now + .milliseconds(500)
        }
        // Bound the duty cycle instead of skipping files or weakening verification.
        if now >= nextYield, yieldSeconds > 0 || now < interactingUntil {
            let delay = now < interactingUntil ? max(yieldSeconds, 0.003) : yieldSeconds
            nextYield = now + .milliseconds(32)
            _ = condition.wait(until: Date(timeIntervalSinceNow: delay))
            if stopped { throw CancellationError() }
            try Task.checkCancellation()
        }
    }
}

/// First pages and completed checks bypass the backlog. Preserve order within each category.
public struct CarePreviews: Sendable {
    private var first = ArraySlice<ScanPreview>()
    private var categories = [SmartCleanup.Category]()
    private var pages = [SmartCleanup.Category: ArraySlice<SmartCleanup.Section>]()
    private var space: SpaceProgress?
    private var scheduled = false

    public init() {}

    /// Only the first producer schedules a drain. The consumer holds that claim until empty.
    public mutating func enqueue(_ event: ScanPreview) -> Bool {
        switch event {
        case .review(let page) where categories.contains(page.id):
            pages[page.id, default: []].append(page)
        case .review(let page):
            categories.append(page.id)
            first.append(event)
        case .check: first.append(event)
        case .space(let value):
            if value.files > (space?.files ?? 0) { space = value }
        }
        defer { scheduled = true }
        return !scheduled
    }

    public mutating func next(visible: Set<SmartCleanup.Category>) -> ScanPreview? {
        if let event = first.popFirst() { return event }
        if let space {
            self.space = nil
            return .space(space)
        }
        guard let key = categories.first(where: { visible.contains($0) && pages[$0] != nil })
                ?? categories.first(where: { pages[$0] != nil }),
              let page = pages[key]?.popFirst() else { return nil }
        if pages[key]?.isEmpty == true { pages[key] = nil }
        // Share the next batch among equally visible categories.
        if categories.count > 1 {
            categories.removeAll { $0 == key }
            categories.append(key)
        }
        return .review(page)
    }

    public mutating func needsDelivery() -> Bool {
        scheduled = !first.isEmpty || !pages.isEmpty || space != nil
        return scheduled
    }
}
