import Darwin
import Foundation
import IOKit.ps
import Network
import CoveCore

struct MacSample: Sendable {
    let date = Date()
    let cpu: Double?
    let swapUsed: Int64?
    let memoryUsed: Int64?
    let memoryTotal: Int64
    let uptime: TimeInterval
    let thermal: ProcessInfo.ThermalState
    let battery: Double?
    let onAC: Bool?
    let chip: String
    let cores: Int
    let network: NetworkUsage
}

final class MacVitals {
    private var previous: host_cpu_load_info?
    private var lastSample: Date?
    private let chip: String
    private let path = NWPathMonitor()
    private var network = NetworkUsage()

    init() {
        var bytes = [UInt8](repeating: 0, count: 256)
        var length = bytes.count
        if sysctlbyname("machdep.cpu.brand_string", &bytes, &length, nil, 0) == 0 {
            chip = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        } else {
            chip = "Mac"
        }
        path.start(queue: .main)
    }

    deinit { path.cancel() }

    func sample() -> MacSample {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let info = ProcessInfo.processInfo
        let power = powerSource()
        if let lastSample, !(0...10).contains(Date.now.timeIntervalSince(lastSample)) { previous = nil }
        lastSample = .now
        network.sample(path.currentPath)
        return MacSample(
            cpu: cpuUsage(host), swapUsed: swapUsage(), memoryUsed: memoryUsage(host), memoryTotal: Int64(info.physicalMemory),
            uptime: info.systemUptime, thermal: info.thermalState, battery: power.battery,
            onAC: power.onAC, chip: chip, cores: info.processorCount, network: network
        )
    }

    private func swapUsage() -> Int64? {
        var info = xsw_usage()
        var size = MemoryLayout.size(ofValue: info)
        guard sysctlbyname("vm.swapusage", &info, &size, nil, 0) == 0,
              size == MemoryLayout.size(ofValue: info), info.xsu_used <= info.xsu_total else { return nil }
        return Int64(exactly: info.xsu_used)
    }

    private func cpuUsage(_ host: host_t) -> Double? {
        var stats = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            previous = nil
            return nil
        }
        defer { previous = stats }
        guard let old = previous?.cpu_ticks else { return nil }
        // Mach's cumulative 32-bit user, system, idle and nice counters can wrap.
        let now = stats.cpu_ticks
        let busy = Double(now.0 &- old.0) + Double(now.1 &- old.1) + Double(now.3 &- old.3)
        let total = busy + Double(now.2 &- old.2)
        return total > 0 ? busy / total : nil
    }

    private func memoryUsage(_ host: host_t) -> Int64? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        // Estimate resident anonymous memory without purgeable pages or file caches.
        let anonymous = max(0, Int64(stats.internal_page_count) - Int64(stats.purgeable_count))
        return (anonymous + Int64(stats.wire_count) + Int64(stats.compressor_page_count)) * Int64(getpagesize())
    }

    private func powerSource() -> (battery: Double?, onAC: Bool?) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return (nil, nil) }
        let onAC: Bool?
        switch IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? {
        case kIOPMACPowerKey: onAC = true
        case kIOPMBatteryPowerKey: onAC = false
        default: onAC = nil
        }
        guard let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() else { return (nil, onAC) }
        for source in list as NSArray {
            guard let item = IOPSGetPowerSourceDescription(info, source as CFTypeRef)?.takeUnretainedValue() as? [String: Any],
                  item[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = item[kIOPSCurrentCapacityKey] as? Double,
                  let capacity = item[kIOPSMaxCapacityKey] as? Double,
                  capacity > 0, current >= 0, current <= capacity else { continue }
            return (current / capacity, onAC)
        }
        return (nil, onAC)
    }
}
