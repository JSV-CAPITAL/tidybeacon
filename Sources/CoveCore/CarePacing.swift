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
    private var slowReadUntil = ContinuousClock.now
    private let busy: @Sendable () -> Bool
    private let changed: @Sendable (_ paused: Bool, _ limited: Bool) -> Void

    public convenience init(changed: @escaping @Sendable (Bool, Bool) -> Void) {
        self.init(busy: {
            let info = ProcessInfo.processInfo
            return info.isLowPowerModeEnabled || info.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
                || FileUseChecks.highLoadAdvice != nil
        }, changed: changed)
    }

    init(busy: @escaping @Sendable () -> Bool, changed: @escaping @Sendable (Bool, Bool) -> Void) {
        self.busy = busy
        self.changed = changed
    }

    public func setPaused(_ value: Bool) {
        condition.lock()
        paused = value
        condition.broadcast()
        condition.unlock()
    }

    func observeRead(_ duration: Duration) {
        guard duration >= .milliseconds(25) else { return }
        condition.lock()
        slowReadUntil = .now + .seconds(2)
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
            let slow = now < slowReadUntil || busy()
            if slow != limited {
                limited = slow
                changed(false, slow)
            }
            nextSample = now + .milliseconds(500)
        }
        // Bound the duty cycle instead of skipping files or weakening verification.
        if limited && now >= nextYield {
            nextYield = now + .milliseconds(32)
            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.004))
            try Task.checkCancellation()
        }
    }
}
