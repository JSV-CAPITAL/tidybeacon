import Darwin
import Foundation

/// macOS approval and local consent are separate. Only a confirmed user action may register.
@MainActor
public struct HelperRegistration {
    public enum State { case missing, unknown, unregistered, pending, approved }

    public static let label = "org.diskcove.app.protection"

    // A first lookup can return notFound before a registration exists. Validate the packaged
    // job separately, and still require macOS to report approval or a pending request afterward.
    public static func bundled(in app: URL) -> Bool {
        let program = "Contents/Helpers/TidyBeaconHelper"
        let plist = app.appending(path: "Contents/Library/LaunchAgents/\(label).plist")
        func openFile(_ url: URL, executable: Bool) -> FileHandle? {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
                  info.st_uid == getuid() || info.st_uid == 0, info.st_mode & 0o022 == 0,
                  executable ? info.st_mode & 0o111 != 0 : info.st_size <= 16_384 else { return nil }
            return handle
        }
        guard openFile(app.appending(path: program), executable: true) != nil,
              let file = openFile(plist, executable: false),
              let data = try? file.read(upToCount: 16_385), data.count <= 16_384,
              let job = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return false }
        return job.count == 5 && job["Label"] as? String == label && job["BundleProgram"] as? String == program &&
            job["ProgramArguments"] as? [String] == ["TidyBeaconHelper", "--background-check"] &&
            job["StartInterval"] as? Int == 900 && job["ProcessType"] as? String == "Background"
    }

    private let helper: BackgroundProtection
    private let state: () -> State
    private let register: () throws -> Void
    private let unregister: () async throws -> Void

    public init(helper: BackgroundProtection, state: @escaping () -> State, register: @escaping () throws -> Void,
                unregister: @escaping () async throws -> Void) {
        self.helper = helper
        self.state = state
        self.register = register
        self.unregister = unregister
    }

    public func enable(confirmed: Bool) throws {
        guard confirmed else { return }
        let before = state()
        if before == .unregistered || before == .unknown {
            // Stale consent from a previously removed registration must not survive an error.
            if helper.mode != .off { try helper.setMode(.off) }
            try register()
        }
        switch state() {
        case .approved, .pending: try helper.setMode(.enabled)
        case .unknown, .unregistered, .missing: throw CocoaError(.featureUnsupported)
        }
    }

    public func pause() throws {
        if helper.mode == .enabled { try helper.setMode(.paused) }
    }

    public func disable() async throws {
        // Disarm first. Still ask macOS to stop a registered helper if local storage failed.
        let disarm = Result { try helper.setMode(.off) }
        switch state() {
        case .approved, .pending: try await unregister()
        case .unknown, .unregistered, .missing: break
        }
        try disarm.get()
    }
}
