import AppKit
import Darwin
import Foundation

public enum PrivacyCategory: String, CaseIterable, Sendable {
    case camera = "Camera"
    case microphone = "Microphone"
    case contacts = "Contacts"
    case calendars = "Calendars"
    case reminders = "Reminders"
    case photos = "Photos"
    case photosAdd = "Photos (add only)"
    case location = "Location"
    case bluetooth = "Bluetooth"
    case automation = "Automation"
    case localNetwork = "Local Network"
    case speech = "Speech Recognition"
    case desktop = "Desktop Folder"
    case documents = "Documents Folder"
    case downloads = "Downloads Folder"
    case removableVolumes = "Removable Volumes"
    case networkVolumes = "Network Volumes"

    // Apple’s service names are distinct from both the display names and the Info.plist keys.
    fileprivate var mapping: (service: String?, keys: [String]) {
        switch self {
        case .camera: ("Camera", ["NSCameraUsageDescription"])
        case .microphone: ("Microphone", ["NSMicrophoneUsageDescription"])
        case .contacts: ("AddressBook", ["NSContactsUsageDescription"])
        case .calendars: ("Calendar", ["NSCalendarsFullAccessUsageDescription", "NSCalendarsWriteOnlyAccessUsageDescription",
                                      "NSCalendarsUsageDescription"])
        case .reminders: ("Reminders", ["NSRemindersFullAccessUsageDescription", "NSRemindersUsageDescription"])
        case .photos: ("Photos", ["NSPhotoLibraryUsageDescription"])
        case .photosAdd: ("PhotosAdd", ["NSPhotoLibraryAddUsageDescription"])
        case .location: (nil, ["NSLocationUsageDescription", "NSLocationWhenInUseUsageDescription",
                               "NSLocationAlwaysAndWhenInUseUsageDescription", "NSLocationAlwaysUsageDescription"])
        case .bluetooth: ("BluetoothAlways", ["NSBluetoothAlwaysUsageDescription"])
        case .automation: ("AppleEvents", ["NSAppleEventsUsageDescription"])
        case .localNetwork: (nil, ["NSLocalNetworkUsageDescription"])
        case .speech: ("SpeechRecognition", ["NSSpeechRecognitionUsageDescription"])
        case .desktop: ("SystemPolicyDesktopFolder", ["NSDesktopFolderUsageDescription"])
        case .documents: ("SystemPolicyDocumentsFolder", ["NSDocumentsFolderUsageDescription"])
        case .downloads: ("SystemPolicyDownloadsFolder", ["NSDownloadsFolderUsageDescription"])
        case .removableVolumes: ("SystemPolicyRemovableVolumes", ["NSRemovableVolumesUsageDescription"])
        case .networkVolumes: ("SystemPolicyNetworkVolumes", ["NSNetworkVolumesUsageDescription"])
        }
    }

    fileprivate func purpose(in plist: [String: Any]) -> String? {
        var descriptions = [String]()
        for key in mapping.keys {
            guard let raw = plist[key] as? String else { continue }
            let line = String(raw.prefix(512)).components(separatedBy: .controlCharacters.union(.whitespacesAndNewlines))
                .filter { !$0.isEmpty }.joined(separator: " ")
            if !line.isEmpty && !descriptions.contains(line) { descriptions.append(line) }
        }
        return descriptions.isEmpty ? nil : descriptions.joined(separator: " · ")
    }
}

public struct PrivacyDeclaration: Identifiable, Sendable {
    public var id: String { app.url.path + "/" + category.rawValue }
    public let app: InstalledApp
    public let category: PrivacyCategory
    public let purpose: String
    public let blocked: String?
    fileprivate let executable: Stamp
}

public struct PrivacyReport: Sendable {
    public let declarations: [PrivacyDeclaration]
    public let scanned: Int
    public let skipped: Int
    public internal(set) var inventory = AppInventoryCoverage()
}

private enum PrivacyError: LocalizedError {
    case changed, unconfirmed

    var errorDescription: String? {
        switch self {
        case .changed: "The app changed or can’t be reset. Quit it and rescan before trying again."
        case .unconfirmed: "macOS didn’t confirm the reset request. Check Privacy & Security in System Settings."
        }
    }
}

public struct AppPrivacy: Sendable {
    private let applications: Applications
    private let registrations: @Sendable (String) -> [URL]
    private let isRunning: @Sendable (String) -> Bool
    private let run: @Sendable ([String]) throws -> Void

    public init(applications: Applications = Applications()) {
        self.init(applications: applications, registrations: {
            NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0)
        }, isRunning: { id in
            NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier?.caseInsensitiveCompare(id) == .orderedSame }
        }, run: Self.invoke)
    }

    init(applications: Applications, registrations: @escaping @Sendable (String) -> [URL],
         isRunning: @escaping @Sendable (String) -> Bool, run: @escaping @Sendable ([String]) throws -> Void) {
        self.applications = applications
        self.registrations = registrations
        self.isRunning = isRunning
        self.run = run
    }

    public func scan(ignoring ignored: IgnoreList = .init()) throws -> PrivacyReport {
        let inventory = try applications.inventory(ignoring: ignored)
        let grouped = Dictionary(grouping: inventory.apps) { $0.bundleID.lowercased() }
        var declarations = [PrivacyDeclaration]()
        var scanned = 0
        for app in inventory.apps {
            try Task.checkCancellation()
            guard let (plist, executable) = inspect(app) else { continue }
            scanned += 1
            let purposes = PrivacyCategory.allCases.compactMap { category in
                category.purpose(in: plist).map { (category, $0) }
            }
            guard !purposes.isEmpty else { continue }
            let blocked = restriction(app, copies: grouped[app.bundleID.lowercased()]?.count)
            for (category, purpose) in purposes {
                let reason = category.mapping.service == nil ? "Manage in System Settings." : blocked
                declarations.append(PrivacyDeclaration(app: app, category: category, purpose: purpose,
                                                       blocked: reason, executable: executable))
            }
        }
        try Task.checkCancellation()
        return PrivacyReport(declarations: declarations, scanned: scanned,
                             skipped: inventory.skipped + inventory.apps.count - scanned, inventory: inventory.coverage)
    }

    private func inspect(_ app: InstalledApp) -> ([String: Any], Stamp)? {
        guard let (plist, stamp) = try? applications.readPlist(app.url), stamp == app.plistStamp,
              plist["CFBundleIdentifier"] as? String == app.bundleID,
              let name = plist["CFBundleExecutable"] as? String, !name.isEmpty, !name.contains("/"),
              let executable = metadata(app.url.appending(path: "Contents/MacOS").appending(component: name)),
              executable.st_mode & S_IFMT == S_IFREG, executable.st_mode & 0o111 != 0,
              let folder = directoryInfo(app.url), Stamp(folder) == app.directoryStamp,
              let current = metadata(app.url.appending(path: "Contents/Info.plist")), Stamp(current) == stamp
        else { return nil }
        return (plist, Stamp(executable))
    }

    private func restriction(_ app: InstalledApp, copies: Int?) -> String? {
        if let reason = app.blocked { return reason }
        let id = app.bundleID
        guard getuid() != 0, geteuid() == getuid(), id.utf8.count <= 255,
              id.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9-]*(\.[a-zA-Z0-9-]+)+/) != nil else {
            return "Manage in System Settings."
        }
        let urls = registrations(id)
        guard copies == 1, urls.count == 1, urls[0].isFileURL, urls[0].path == app.url.path else {
            return "Couldn’t verify a single registered copy."
        }
        return isRunning(id) ? "Quit the app and rescan." : nil
    }

    public func reset(_ item: PrivacyDeclaration) throws {
        let app = item.app
        guard item.blocked == nil, let service = item.category.mapping.service else { throw PrivacyError.changed }
        let copies = try applications.scan().apps.filter { $0.bundleID.caseInsensitiveCompare(app.bundleID) == .orderedSame }
        guard copies.first?.url == app.url, try !applications.shared(app),
              restriction(app, copies: copies.count) == nil,
              let (plist, executable) = inspect(app), executable == item.executable,
              item.category.purpose(in: plist) == item.purpose else { throw PrivacyError.changed }
        try Task.checkCancellation()
        try run(["reset", service, app.bundleID])
    }

    private static func invoke(_ arguments: [String]) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        task.arguments = arguments
        task.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { throw PrivacyError.unconfirmed }
        let deadline = ContinuousClock.now + .seconds(15)
        while task.isRunning {
            guard ContinuousClock.now < deadline else {
                task.terminate()
                throw PrivacyError.unconfirmed
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard task.terminationReason == .exit, task.terminationStatus == 0 else { throw PrivacyError.unconfirmed }
    }
}
