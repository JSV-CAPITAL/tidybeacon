import Darwin
import Foundation

public struct DockerReport: Sendable {
    public let bytes: Int64
    public let total: Int64
    public var count: Int { eligible.count }
    fileprivate let eligible: Set<CacheRecord>
    fileprivate let engine: String
    fileprivate let socket: Stamp
}

private struct CacheRecord: Decodable, Hashable, Sendable {
    let ID: String
    let `Type`: String
    let InUse: Bool
    let Shared: Bool
    let Size: Int64
    let CreatedAt: Date
    let LastUsedAt: Date?
}

private enum DockerError: LocalizedError {
    case unavailable, invalid, missingAge, changed, unconfirmed

    var errorDescription: String? {
        switch self {
        case .unavailable: "Can’t connect to the local Docker Desktop engine. Start Docker Desktop and scan again."
        case .invalid: "Docker Desktop returned incomplete or unsupported build cache data."
        case .missingAge: "Some recent cache records lack a last-use date. Docker can’t safely apply the seven-day limit."
        case .changed: "Docker or its eligible cache changed. Scan again before pruning."
        case .unconfirmed: "Docker didn’t confirm the result. Some cache may have been removed. Scan again to check."
        }
    }
}

public struct DockerStorage: Sendable {
    private static let desktopSocket = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".docker/run/docker.sock")
    private let socket: URL
    private let identity: @Sendable () -> Stamp?
    private let request: @Sendable ([String]) throws -> Data

    public init() { self.init(socket: Self.desktopSocket) }

    init(socket: URL) {
        self.init(socket: socket, identity: {
            guard directoryInfo(socket.deletingLastPathComponent()) != nil,
                  let info = metadata(socket), info.st_mode & S_IFMT == S_IFSOCK,
                  info.st_uid == getuid() else { return nil }
            return Stamp(info)
        }, request: Self.curl)
    }

    init(socket: URL = DockerStorage.desktopSocket, identity: @escaping @Sendable () -> Stamp?,
         request: @escaping @Sendable ([String]) throws -> Data) {
        self.socket = socket
        self.identity = identity
        self.request = request
    }

    public func scan() throws -> DockerReport {
        struct Info: Decodable { let ID: String; let OperatingSystem: String; let SystemTime: Date }
        struct Usage: Decodable { let BuildCache: [CacheRecord] }

        try Task.checkCancellation()
        guard let socket = identity() else { throw DockerError.unavailable }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            return try Date.ISO8601FormatStyle(includingFractionalSeconds: value.contains(".")).parse(value)
        }
        let data = try request(arguments("info"))
        guard let info = try? decoder.decode(Info.self, from: data), !info.ID.isEmpty,
              info.OperatingSystem == "Docker Desktop" else { throw DockerError.invalid }
        try Task.checkCancellation()
        let usage = try request(arguments("system/df?type=build-cache"))
        guard let records = try? decoder.decode(Usage.self, from: usage).BuildCache else { throw DockerError.invalid }
        let cutoff = info.SystemTime.addingTimeInterval(-7 * 86_400)
        var eligible = Set<CacheRecord>()
        var ids = Set<String>()
        var total: Int64 = 0
        var bytes: Int64 = 0
        for record in records {
            guard !record.ID.isEmpty, ids.insert(record.ID).inserted,
                  record.Size >= 0, record.Size <= Int64.max - total else { throw DockerError.invalid }
            total += record.Size
            guard !record.Shared, record.Type != "internal", record.Type != "frontend" else { continue }
            // BuildKit checks the age of LastUsedAt only when that timestamp exists.
            if record.CreatedAt > cutoff && (record.LastUsedAt ?? .distantPast) <= cutoff {
                throw DockerError.missingAge
            }
            if !record.InUse, (record.LastUsedAt ?? record.CreatedAt) <= cutoff {
                eligible.insert(record)
                bytes += record.Size
            }
        }
        guard identity() == socket else { throw DockerError.changed }
        return DockerReport(bytes: bytes, total: total, eligible: eligible, engine: info.ID, socket: socket)
    }

    public func prune(_ report: DockerReport) throws -> Int64 {
        struct Response: Decodable { let SpaceReclaimed: Int64 }
        guard report.count > 0, identity() == report.socket else { throw DockerError.changed }
        let current = try scan()
        guard current.engine == report.engine, current.socket == report.socket,
              current.eligible == report.eligible else { throw DockerError.changed }
        try Task.checkCancellation()
        // The only mutation is Docker's default (non-all) build cache prune with until=168h.
        let args = arguments("build/prune?filters=%7B%22until%22%3A%5B%22168h%22%5D%7D", post: true)
        guard let response = try? request(args),
              let result = try? JSONDecoder().decode(Response.self, from: response),
              result.SpaceReclaimed >= 0 else { throw DockerError.unconfirmed }
        return result.SpaceReclaimed
    }

    private func arguments(_ route: String, post: Bool = false) -> [String] {
        ["--disable", "--noproxy", "*", "--unix-socket", socket.path,
         "--silent", "--fail", "--connect-timeout", "3", "--max-time", post ? "120" : "30",
         "--max-filesize", "67108864", "--request", post ? "POST" : "GET",
         "--write-out", "%{http_code}", "http://localhost/v1.47/" + route]
    }

    private static func curl(_ arguments: [String]) throws -> Data {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        task.environment = [:]
        task.arguments = arguments
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            task.waitUntilExit()
            guard task.terminationStatus == 0, data.suffix(3) == Data("200".utf8) else {
                throw DockerError.unavailable
            }
            return data.dropLast(3)
        } catch {
            if task.isRunning { task.terminate() }
            throw DockerError.unavailable
        }
    }
}
