import Foundation

public enum Cadence: String, CaseIterable, Sendable {
    case off = "Off", daily = "Daily", weekly = "Weekly", monthly = "Every 30 days"

    public func next(after date: Date?) -> Date? {
        guard let date, self != .off else { return nil }
        let days = self == .daily ? 1 : self == .weekly ? 7 : 30
        return date.addingTimeInterval(TimeInterval(days * 86_400))
    }

    public func due(since date: Date?, now: Date, retryAfter: Date? = nil) -> Bool {
        guard let next = next(after: date) else { return false }
        return now >= next && now >= (retryAfter ?? .distantPast)
    }
}

public struct BatteryHealth: Sendable {
    public let condition: String?
    public let cycles: Int?
    public let capacity: Int?

    // Only keep the three health readings. Power profiles can also contain device identifiers.
    public init?(profile: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: profile) as? [String: Any],
              let entries = root["SPPowerDataType"] as? [[String: Any]],
              let health = entries.compactMap({ $0["sppower_battery_health_info"] as? [String: Any] }).first
        else { return nil }
        condition = (health["sppower_battery_health"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let count = health["sppower_battery_cycle_count"] as? Int
        cycles = count.flatMap { $0 >= 0 ? $0 : nil }
        let raw = health["sppower_battery_health_maximum_capacity"] as? String
        capacity = raw.flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "% "))) }
            .flatMap { (0...100).contains($0) ? $0 : nil }
        if condition == nil && cycles == nil && capacity == nil { return nil }
    }

    public static func read() -> BatteryHealth? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["-json", "SPPowerDataType", "-timeout", "8"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return BatteryHealth(profile: data)
        } catch { return nil }
    }
}
