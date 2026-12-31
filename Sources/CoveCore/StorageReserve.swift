import Foundation

/// Decimal targets from earlier versions keep their exact value.
public struct StorageReserve: Hashable, Sendable {
    public static let choices = [5, 10, 20, 30, 50, 60, 100, 250, 500]
    public let amount: Int
    public let binary: Bool
    private var unit: String { binary ? "GiB" : "GB" }
    private var factor: Int64 { binary ? 1_073_741_824 : 1_000_000_000 }
    public var bytes: Int64 { Int64(amount) * factor }
    public var label: String { "\(amount) \(unit)" }
    var recovery: Int64 { bytes + 2 * factor }
    var recoveryLabel: String { "\(amount + 2) \(unit)" }

    public init(_ amount: Int, binary: Bool = false) {
        self.amount = min(500, max(1, amount))
        self.binary = binary
    }

    public init(preferences: [String: Any]) {
        if let value = preferences["healthStorageGiB"] as? Int, Self.choices.contains(value) {
            self.init(value, binary: true)
        } else {
            let value = preferences["healthStorageGB"] as? Int ?? 20
            self.init(Self.choices.contains(value) ? value : 20)
        }
    }

    public func save(in defaults: UserDefaults) {
        if binary {
            defaults.set(amount, forKey: "healthStorageGiB")
        } else {
            defaults.set(amount, forKey: "healthStorageGB")
            defaults.removeObject(forKey: "healthStorageGiB")
        }
    }

    // The planner accepts whole decimal MB. Round up so the result meets the reserve.
    public func shortfall(free: Int64, total: Int64) -> Int64? {
        guard free >= 0, free < bytes, total > bytes else { return nil }
        let rounded = (bytes - free + 999_999) / 1_000_000 * 1_000_000
        return rounded <= total - free ? rounded : nil
    }

    /// Below the reserve, target its exact byte boundary. Above it, a warning can
    /// suggest restoring a measured high point, without projecting future writes.
    public func recoveryGoal(at point: StorageTrend.Point?, volume: UUID?,
                             live: StorageTrend.Pace.Warning? = nil,
                             background: StorageTimeline.BackgroundDrop? = nil,
                             now: Date = .now) -> CleanupGoal? {
        guard let point, let volume, point.total > bytes,
              (0...45).contains(now.timeIntervalSince(point.date)) else { return nil }
        if let background, !background.matches(point, volume: volume, now: now) { return nil }
        let target: Int64
        if point.free < bytes {
            target = bytes
        } else if let background, background.event.status != .recovered {
            target = background.event.start.free
        } else if background == nil, let live, live.reserve == self, live.volume == volume,
                  live.start.total == point.total, (0...45).contains(point.date.timeIntervalSince(live.date)) {
            target = live.start.free
        } else {
            return nil
        }
        return CleanupGoal(amount: target - point.free, start: point, volume: volume)
    }
}

extension StorageTrend {
    /// A short, session-only window of comparable home-volume readings.
    public struct Pace: Sendable {
        public struct Warning: Sendable {
            let start: Point
            public let volume: UUID
            public var since: Date { start.date }
            public let date: Date
            public let drop: Int64
            public let bytesPerMinute: Int64
            public let secondsToReserve: TimeInterval
            public let reserve: StorageReserve
            /// Suggest replacing only space already lost, never a projected future loss.
            public func restoreAmount(at point: Point?, volume: UUID?) -> Int64? {
                guard let point, self.volume == volume, start.total == point.total,
                      (0...45).contains(point.date.timeIntervalSince(date)),
                      point.free > reserve.bytes, point.free < start.free else { return nil }
                let mb = (start.free - point.free - 1) / 1_000_000 + 1
                return mb <= (point.total - point.free) / 1_000_000 ? mb * 1_000_000 : nil
            }

            public var estimate: String {
                let time = secondsToReserve < 60 ? "under a minute" : "about \(Int((secondsToReserve / 60).rounded())) min"
                return "\(reserve.label) reserve in \(time) if this pace continues"
            }
        }

        public private(set) var warning: Warning?
        public private(set) var forecast: Warning?
        public var sampleInterval: TimeInterval {
            guard let last = points.last, let before = points.dropLast().last else { return 10 }
            let elapsed = last.date.timeIntervalSince(before.date)
            return elapsed > 0 && Double(before.free - last.free) * 60 >= 100_000_000 * elapsed ? 4 : 10
        }
        private var points = [Point]()
        private var source: UUID?
        private var target: StorageReserve?
        public init() {}

        public mutating func observe(_ point: Point?, volume: UUID?, reserve: StorageReserve) {
            guard let point, let volume, point.free > reserve.bytes, point.date.timeIntervalSince1970.isFinite else {
                points.removeAll()
                warning = nil
                forecast = nil
                return
            }
            if let last = points.last {
                let gap = point.date.timeIntervalSince(last.date)
                if volume != source || point.total != last.total || reserve != target ||
                    !(0...45).contains(gap) || point.free > last.free {
                    points.removeAll()
                } else if gap < sampleInterval {
                    // Opening the menu can refresh the disk between regular samples.
                    return
                }
            }
            warning = nil
            forecast = nil
            source = volume
            target = reserve
            points.append(point)
            points.removeAll { point.date.timeIntervalSince($0.date) > 180 }
            guard points.count >= 4, let first = points.first, point.date.timeIntervalSince(first.date) >= 60,
                  point.free < points[points.count - 2].free else { return }
            // A single large download must not set the projected rate.
            let rates = zip(points, points.dropFirst()).map { earlier, later in
                Double(earlier.free - later.free) / later.date.timeIntervalSince(earlier.date)
            }.sorted()
            let drop = first.free - point.free
            let rate = min(rates[(rates.count - 1) / 2], Double(drop) / point.date.timeIntervalSince(first.date))
            guard rates.filter({ $0 > 0 }).count >= 3, rate * 60 >= 50_000_000 else { return }
            let remaining = Double(point.free - reserve.bytes) / rate
            guard remaining <= 6 * 3600 else { return }
            forecast = Warning(start: first, volume: volume, date: point.date, drop: drop, bytesPerMinute: Int64(rate * 60),
                           secondsToReserve: remaining, reserve: reserve)
            if remaining <= 3600 && rate * 60 >= 100_000_000 { warning = forecast }
        }
    }
}
