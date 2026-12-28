import Foundation

/// macOS approval and local consent are separate. Only a confirmed user action may register.
@MainActor
public struct HelperRegistration {
    public enum State { case missing, unregistered, pending, approved }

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
        if state() == .unregistered {
            // Stale consent from a previously removed registration must not survive an error.
            if helper.mode != .off { try helper.setMode(.off) }
            try register()
        }
        switch state() {
        case .approved, .pending: try helper.setMode(.enabled)
        case .unregistered, .missing: throw CocoaError(.featureUnsupported)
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
        case .unregistered, .missing: break
        }
        try disarm.get()
    }
}
