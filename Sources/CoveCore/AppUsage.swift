import Darwin
import Foundation
import ApplicationServices

public struct AppUsage: Sendable {
    public enum Metric: String, CaseIterable, Sendable {
        case memory = "Memory"
        case cpu = "CPU"

        public func value(for sample: AppUsage?, cpu: Double?) -> Double? {
            guard let sample else { return nil }
            return self == .memory ? Double(sample.residentBytes) : cpu
        }
    }

    public let pid: pid_t
    let startSeconds: UInt64
    let startMicros: UInt64
    let sampled: UInt64
    let busy: UInt64
    public let residentBytes: Int64
    var parent: pid_t = 0
    var name = ""

    public static func read(pid: pid_t) -> Self? {
        guard pid > 1 else { return nil }
        var info = proc_taskallinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &info, size) == size else { return nil }
        let process = info.pbsd
        let task = info.ptinfo
        let (busy, overflow) = task.pti_total_user.addingReportingOverflow(task.pti_total_system)
        guard process.pbi_pid == UInt32(pid), process.pbi_uid == getuid(), process.pbi_start_tvsec > 0,
              process.pbi_flags & UInt32(PROC_FLAG_SYSTEM | PROC_FLAG_INEXIT) == 0,
              let memory = Int64(exactly: task.pti_resident_size), !overflow else { return nil }
        let name = withUnsafeBytes(of: process.pbi_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return Self(pid: pid, startSeconds: process.pbi_start_tvsec, startMicros: process.pbi_start_tvusec,
                    sampled: mach_absolute_time(), busy: busy, residentBytes: memory,
                    parent: pid_t(exactly: process.pbi_ppid) ?? 0, name: name)
    }

    public func sameProcess(as other: Self) -> Bool {
        pid == other.pid && startSeconds == other.startSeconds && startMicros == other.startMicros
    }

    public func cpu(since old: Self?) -> Double? {
        guard let old, sameProcess(as: old), sampled > old.sampled, busy >= old.busy else { return nil }
        // Both counters use Mach absolute time. A whole core is 1.0.
        return Double(busy - old.busy) / Double(sampled - old.sampled)
    }

    public enum Response: Sendable { case responded, timeout, unavailable, permission }

    public func response() -> Response {
        guard AXIsProcessTrusted() else { return .permission }
        let app = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(app, 1) == .success else { return .unavailable }
        return Self.checkResponse {
            guard let live = Self.read(pid: pid), live.sameProcess(as: self) else { return .unavailable }
            var role: CFTypeRef?
            let start = ContinuousClock.now
            let reply = AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &role)
            if reply == .success { return .responded }
            // An immediate messaging error can indicate unsupported Accessibility, not a hung app.
            return reply == .cannotComplete && ContinuousClock.now - start >= .seconds(1) ? .timeout : .unavailable
        }
    }

    static func checkResponse(probe: () -> Response) -> Response {
        let first = probe()
        return first == .timeout ? probe() : first
    }

    public static func allowsQuit(bundleID: String?, location: URL?) -> Bool {
        guard let id = bundleID?.lowercased(), !id.isEmpty, id != "org.diskcove.app",
              id != "com.apple", !id.hasPrefix("com.apple."), let location, location.isFileURL,
              location.pathExtension.lowercased() == "app" else { return false }
        let parent = location.deletingLastPathComponent().path
        return parent == "/Applications"
            || parent == FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications").path
    }
}
