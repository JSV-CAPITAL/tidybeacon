import Darwin
import Foundation
import ApplicationServices

public struct AppUsage: Sendable {
    public enum Metric: String, CaseIterable, Sendable {
        case memory = "Memory"
        case cpu = "CPU"
        case writes = "Writes"

        public func value(for sample: AppUsage?, cpu: Double?, writesPerSecond: Int64? = nil) -> Double? {
            guard let sample else { return nil }
            switch self {
            case .memory: return Double(sample.residentBytes)
            case .cpu: return cpu
            case .writes: return writesPerSecond.map(Double.init)
            }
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
    var disk: (start: UInt64, bytes: UInt64)?

    public static func read(pid: pid_t, includeWrites: Bool = false) -> Self? {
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
                    parent: pid_t(exactly: process.pbi_ppid) ?? 0, name: name,
                    disk: includeWrites ? diskCounter(pid: pid) : nil)
    }

    private static func diskCounter(pid: pid_t) -> (start: UInt64, bytes: UInt64)? {
        var usage = rusage_info_v2()
        // libproc declares a pointer to an opaque handle but fills the selected struct in place.
        let result = withUnsafeMutablePointer(to: &usage) { pointer in
            let count = MemoryLayout<rusage_info_v2>.stride / MemoryLayout<rusage_info_t?>.stride
            return pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: count) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        guard result == 0, usage.ri_proc_start_abstime > 0, usage.ri_proc_exit_abstime == 0 else { return nil }
        return (usage.ri_proc_start_abstime, usage.ri_diskio_byteswritten)
    }

    func writtenBytes(since old: Self?) -> Int64? {
        // Both syscalls must refer to the same lifetime across the interval, even on PID reuse.
        guard let old, sameProcess(as: old), sampled > old.sampled, let disk, let previous = old.disk,
              disk.start == previous.start, disk.bytes >= previous.bytes else { return nil }
        return Int64(exactly: disk.bytes - previous.bytes)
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
