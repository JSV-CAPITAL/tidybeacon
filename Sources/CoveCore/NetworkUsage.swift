import Darwin
import Foundation
import Network

public struct NetworkUsage: Sendable {
    public enum State: Sendable { case offline, unavailable, sampling, active }

    public private(set) var state = State.sampling
    public private(set) var date = Date()
    public private(set) var download: Int64?
    public private(set) var upload: Int64?
    public private(set) var received: Int64 = 0
    public private(set) var sent: Int64 = 0
    public var interface: String? { previous?.label }
    private var previous: Counters?

    public init() {}

    public mutating func sample(_ path: NWPath) {
        // NWPath orders adapters by preference. Counting just one avoids counting VPN traffic twice.
        let adapter = path.availableInterfaces.first { Counters.supported($0.name, $0.type) }
        let connected = path.status == .satisfied
        sample(connected ? adapter.flatMap(Counters.read) : nil, connected: connected, at: .now)
    }

    mutating func sample(_ counters: Counters?, connected: Bool, at now: Date) {
        let elapsed = now.timeIntervalSince(date)
        date = now
        download = nil
        upload = nil
        guard connected, let counters else {
            previous = nil
            state = connected ? .unavailable : .offline
            return
        }
        defer { previous = counters }
        state = .sampling
        // Never bridge a sleep, clock change, adapter switch or counter reset.
        guard let old = previous, old.index == counters.index, old.label == counters.label,
              (1...6).contains(elapsed), counters.inbound >= old.inbound, counters.outbound >= old.outbound,
              let down = Int64(exactly: counters.inbound - old.inbound),
              let up = Int64(exactly: counters.outbound - old.outbound),
              down <= Int64.max - received, up <= Int64.max - sent,
              let downRate = Int64(exactly: (Double(down) / elapsed).rounded()),
              let upRate = Int64(exactly: (Double(up) / elapsed).rounded()) else { return }
        received += down
        sent += up
        download = downRate
        upload = upRate
        state = .active
    }

    struct Counters: Sendable {
        let index: Int
        let label: String
        let inbound: UInt64
        let outbound: UInt64

        static func supported(_ name: String, _ type: NWInterface.InterfaceType) -> Bool {
            (type == .wifi || type == .wiredEthernet) && name.wholeMatch(of: /en[0-9]+/) != nil
        }

        static func read(_ adapter: NWInterface) -> Self? {
            guard let index = Int32(exactly: adapter.index), index > 0 else { return nil }
            var mib: [Int32] = [CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, index, IFDATA_GENERAL]
            var data = ifmibdata()
            var length = MemoryLayout.size(ofValue: data)
            guard sysctl(&mib, 6, &data, &length, nil, 0) == 0, length == MemoryLayout.size(ofValue: data),
                  data.ifmd_flags & UInt32(IFF_UP) != 0 else { return nil }
            let name = withUnsafeBytes(of: data.ifmd_name) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
            guard name == adapter.name else { return nil }
            let kind = adapter.type == .wifi ? "Wi-Fi" : "Ethernet"
            return Self(index: adapter.index, label: "\(kind) · \(name)",
                        inbound: data.ifmd_data.ifi_ibytes, outbound: data.ifmd_data.ifi_obytes)
        }
    }
}
