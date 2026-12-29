import Foundation

/// One controller per manual Deep Scan. Only synchronous scanner checkpoints wait.
/// Neither a timeout nor an in-flight helper command is suspended mid-request.
public final class CarePacing: @unchecked Sendable {
    @TaskLocal public static var current: CarePacing?

    private let condition = NSCondition()
    private var paused = false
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

    public func setPaused(_ value: Bool) {
        condition.lock()
        paused = value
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
        if let progress, progress.phase == phase, progress.count > 0, count >= progress.count,
           now - progress.time < .milliseconds(now < interactingUntil ? 180 : limited ? 90 : 40) { return false }
        progress = (phase, count, now)
        return true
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
        if paused {
            changed(true, limited)
            while paused {
                try Task.checkCancellation()
                _ = condition.wait(until: Date(timeIntervalSinceNow: 0.2))
            }
            changed(false, limited)
        }
        try Task.checkCancellation()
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
            try Task.checkCancellation()
        }
    }
}
