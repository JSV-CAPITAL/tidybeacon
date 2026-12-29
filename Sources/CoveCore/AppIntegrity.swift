import Darwin
import Foundation
import Security

public struct IntegrityReport: Sendable {
    public let rows: [IntegrityRow]
    public let skipped: Int
    public let date: Date
    public internal(set) var inventory = AppInventoryCoverage()

    func revalidated(in applications: Applications) throws -> Self {
        let current = try rows.map { row in
            try Task.checkCancellation()
            if row.status == .unavailable || applications.unchangedForReview(row.app) { return row }
            return IntegrityRow(app: row.app, status: .unavailable)
        }
        return Self(rows: current, skipped: skipped, date: date, inventory: inventory)
    }
}

public struct IntegrityRow: Identifiable, Sendable {
    public enum Status: String, Codable, Sendable {
        case verified, adHoc, untrusted, unsigned, invalid, unavailable
    }

    public var id: URL { app.url }
    public let app: InstalledApp
    public let status: Status
    public let signer: String?
    public let teamID: String?
    let sandboxed: Bool

    init(app: InstalledApp, status: Status, signer: String? = nil, teamID: String? = nil, sandboxed: Bool = false) {
        self.app = app
        self.status = status
        self.signer = status == .verified ? signer : nil
        self.teamID = status == .verified ? teamID : nil
        self.sandboxed = sandboxed
    }

    public var detail: String {
        switch status {
        case .verified: "The signature matches the app and chains to an Apple certificate."
        case .adHoc: "Locally signed without a developer certificate. Common for personal builds."
        case .untrusted: "The signature couldn’t be linked to an Apple-issued identity for this app."
        case .unsigned: "No code signature found. Confirm the source before opening."
        case .invalid: "A signature or sealed component failed validation. Check for an update or reinstall from the publisher."
        case .unavailable: "The app changed or macOS couldn’t complete verification. Try again after updates finish."
        }
    }
}

public struct AppIntegrity: Sendable {
    private let verify: @Sendable (InstalledApp) -> IntegrityRow

    public init() { verify = Self.validate }
    init(verify: @escaping @Sendable (InstalledApp) -> IntegrityRow) { self.verify = verify }

    public func scan(_ applications: Applications = Applications(),
                     ignoring ignored: IgnoreList = .init(),
                     progress: @Sendable (String, Int) -> Void = { _, _ in }) throws -> IntegrityReport {
        progress("Reading installed applications", -1)
        return try scan(applications, inventory: applications.inventory(ignoring: ignored), progress: progress)
            .revalidated(in: applications)
    }

    func scan(_ applications: Applications, inventory: AppInventory,
              progress: @Sendable (String, Int) -> Void) throws -> IntegrityReport {
        var rows = [IntegrityRow]()
        for app in inventory.apps {
            try Task.checkCancellation()
            progress("Checking \(app.name)", rows.count)
            rows.append(try check(app, in: applications))
        }
        try Task.checkCancellation()
        return IntegrityReport(rows: rows, skipped: inventory.skipped, date: .now, inventory: inventory.coverage)
    }

    func check(_ app: InstalledApp, in applications: Applications) throws -> IntegrityRow {
        try autoreleasepool {
            try Task.checkCancellation()
            guard let before = executable(app, applications), app.executableStamp == before else {
                return IntegrityRow(app: app, status: .unavailable)
            }
            let result = verify(app)
            try Task.checkCancellation()
            guard executable(app, applications) == before else {
                return IntegrityRow(app: app, status: .unavailable)
            }
            return result
        }
    }

    // An updater can replace the bundle or executable while the scan is running.
    private func executable(_ app: InstalledApp, _ applications: Applications) -> Stamp? {
        let folder = app.url.appending(path: "Contents/MacOS")
        guard let bundle = directoryInfo(app.url), Stamp(bundle) == app.directoryStamp,
              let plist = try? applications.readPlist(app.url), plist.stamp == app.plistStamp,
              plist.dict["CFBundleIdentifier"] as? String == app.bundleID,
              let name = plist.dict["CFBundleExecutable"] as? String, !name.isEmpty, !name.contains("/"),
              directoryInfo(folder) != nil, let binary = metadata(folder.appending(component: name)),
              binary.st_mode & S_IFMT == S_IFREG, binary.st_mode & 0o111 != 0,
              binary.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        return Stamp(binary)
    }

    private static func validate(_ app: InstalledApp) -> IntegrityRow {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        // Applications.inspect restricts identifiers to alphanumeric components and hyphens.
        let rule = "anchor apple generic and identifier \"\(app.bundleID)\""
        guard SecStaticCodeCreateWithPath(app.url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement
        else { return IntegrityRow(app: app, status: .unavailable) }

        var checks = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
            | kSecCSStrictValidate | kSecCSRestrictSymlinks)
        checks.insert(.noNetworkAccess)
        let status = SecStaticCodeCheckValidity(code, checks, requirement)
        if status == errSecCSReqFailed {
            // A failed identity requirement alone doesn't establish whether the seal is intact.
            let seal = SecStaticCodeCheckValidity(code, checks, nil)
            guard seal == errSecSuccess else { return IntegrityRow(app: app, status: failure(seal)) }
        } else if status != errSecSuccess {
            return IntegrityRow(app: app, status: failure(status))
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let signing = info as? [String: Any], let flags = signing[kSecCodeInfoFlags as String] as? NSNumber
        else { return IntegrityRow(app: app, status: .unavailable) }
        guard signing[kSecCodeInfoIdentifier as String] as? String == app.bundleID else {
            return IntegrityRow(app: app, status: .untrusted)
        }
        let entitlements = signing[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        let sandboxed = entitlements?["com.apple.security.app-sandbox"] as? Bool == true
        if SecCodeSignatureFlags(rawValue: flags.uint32Value).contains(.adhoc) {
            return IntegrityRow(app: app, status: .adHoc, sandboxed: sandboxed)
        }
        guard status == errSecSuccess else { return IntegrityRow(app: app, status: .untrusted) }
        let certificates = signing[kSecCodeInfoCertificates as String] as? [SecCertificate]
        let signer = certificates?.first.flatMap { SecCertificateCopySubjectSummary($0) as String? }
        let team = signing[kSecCodeInfoTeamIdentifier as String] as? String
        return IntegrityRow(app: app, status: .verified, signer: signer, teamID: team, sandboxed: sandboxed)
    }

    static func failure(_ error: OSStatus) -> IntegrityRow.Status {
        switch error {
        case errSecCSUnsigned: .unsigned
        case errSecCSSignatureUntrusted, errSecNotTrusted, errSecCertificateExpired, errSecCertificateRevoked: .untrusted
        case errSecCSSignatureFailed, errSecCSSignatureInvalid, errSecCSInfoPlistFailed,
             errSecCSBadResource, errSecCSResourcesInvalid, errSecCSResourceDirectoryFailed,
             errSecCSResourcesNotSealed, errSecCSResourcesNotFound, errSecCSBadNestedCode,
             errSecCSUnsignedNestedCode, errSecCSBadMainExecutable, errSecCSInvalidSymlink,
             errSecCSUnsealedAppRoot, errSecCSUnsealedFrameworkRoot: .invalid
        default: .unavailable
        }
    }
}
