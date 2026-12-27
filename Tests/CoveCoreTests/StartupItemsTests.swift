import Foundation
import os
import XCTest
@testable import CoveCore

final class StartupItemsTests: XCTestCase {
    private static let label = "org.example.Helper"
    private let fm = FileManager.default

    @discardableResult
    private func write(_ home: URL, label: String = StartupItemsTests.label, source: String = "Library/LaunchAgents",
                       name: String? = nil, fields: [String: Any] = [:]) throws -> URL {
        let root = home.appending(path: source)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appending(component: (name ?? label) + ".plist", directoryHint: .notDirectory)
        let plist: [String: Any] = [
            "Label": label, "RunAtLoad": true,
            "ProgramArguments": ["/usr/bin/true", "private-argument"]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist.merging(fields) { _, new in new },
                                                       format: .binary, options: 0)
        try data.write(to: url, options: .atomic)
        return url
    }

    private static func output(_ state: String) -> String {
        "disabled services = {\n\t\"\(label)\" => \(state)\n}\n"
    }

    private func readOnly(_ home: URL, state: String = "disabled services = {\n}",
                          managed: Bool = false) -> StartupItems {
        StartupItems(home: home, library: home.appending(path: "Shared"), unmanaged: { !managed }) { args in
            XCTAssertEqual(args.first, "print-disabled")
            return state
        }
    }

    func testDisablesAndReenablesOnlyTheReviewedAgentWithoutChangingItsPlist() throws {
        let root = try fixture()
        let url = try write(root)
        let original = try Data(contentsOf: url)
        let commands = OSAllocatedUnfairLock(initialState: [String]())
        let gui = "gui/\(getuid())"
        let service = StartupItems(home: root, library: root.appending(path: "Shared")) { args in
            commands.withLock { history in
                if args == ["print-disabled", gui] {
                    return Self.output(history.last == "disable" ? "disabled" : "enabled")
                }
                XCTAssertEqual(args, [history.isEmpty ? "disable" : "enable", "\(gui)/\(Self.label)"])
                history.append(args[0])
                return ""
            }
        }
        let item = try XCTUnwrap(service.scan().items.first)
        XCTAssertEqual(item.source, .userAgent)
        XCTAssertEqual(item.program, "/usr/bin/true")
        XCTAssertEqual(item.enabled, true)
        XCTAssertNil(item.blocked)
        try service.setEnabled(false, for: item)
        XCTAssertThrowsError(try service.setEnabled(false, for: item))
        let disabled = try XCTUnwrap(service.scan().items.first)
        XCTAssertEqual(disabled.enabled, false)
        try service.setEnabled(true, for: disabled)
        XCTAssertEqual(commands.withLock { $0 }, ["disable", "enable"])
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testSavedHelperReviewFindsNewAndRetargetedAgentsWithoutSavingPaths() throws {
        let root = try fixture()
        try write(root)
        let service = readOnly(root)
        let snapshot = try XCTUnwrap(service.scan().baseline())
        let data = try JSONEncoder().encode(snapshot)
        let raw = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(raw.contains(Self.label))
        XCTAssertFalse(raw.contains("private-argument"))
        XCTAssertFalse(raw.contains("/usr/bin/true"))
        let comparison = try JSONDecoder().decode(StartupReport.Baseline.self, from: data)
        try write(root, fields: ["Disabled": true])
        XCTAssertNil(comparison.change(for: try XCTUnwrap(service.scan().items.first)))
        try write(root, fields: ["Program": "/usr/bin/false"])
        try write(root, label: "com.docker.vmnetd", source: "Shared/LaunchDaemons",
                  fields: ["Program": "/Applications/Docker.app/Contents/MacOS/com.docker.vmnetd"])
        let report = try service.scan()
        let old = try XCTUnwrap(report.items.first { $0.label == Self.label })
        let new = try XCTUnwrap(report.items.first { $0.source == .daemon })
        XCTAssertEqual(comparison.change(for: old), .changed)
        XCTAssertEqual(comparison.change(for: new), .new)
        XCTAssertEqual(new.appContainer, "Docker")
        XCTAssertNotNil(new.explanation)
        XCTAssertNotNil(new.blocked)
        XCTAssertNil(old.explanation)
        let rejected = root.appending(path: "Library/LaunchAgents/Unreadable.plist")
        try Data("Not a property list".utf8).write(to: rejected)
        XCTAssertNil(try service.scan().baseline())
    }

    func testRejectsChangedSettingsIdentityDuplicateLabelAndUnverifiableInventory() throws {
        let root = try fixture()
        let url = try write(root)
        let service = readOnly(root)
        let original = try XCTUnwrap(service.scan().items.first)
        let explicit = readOnly(root, state: Self.output("enabled"))
        XCTAssertThrowsError(try explicit.setEnabled(false, for: original))
        try Data(contentsOf: url).write(to: url, options: .atomic)
        XCTAssertThrowsError(try service.setEnabled(false, for: original))
        let current = try XCTUnwrap(service.scan().items.first)
        let shared = try write(root, source: "Shared/LaunchAgents")
        XCTAssertThrowsError(try service.setEnabled(false, for: current))
        XCTAssertTrue(try service.scan().items.allSatisfy { $0.blocked != nil })
        try fm.removeItem(at: shared)
        try fm.createSymbolicLink(at: shared, withDestinationURL: url)
        let report = try service.scan()
        XCTAssertEqual(report.skipped, 1)
        XCTAssertNotNil(report.items.first?.blocked)
        XCTAssertThrowsError(try service.setEnabled(false, for: current))
    }

    func testEmptyDictionariesAreInertAndRecheckedBeforeChangingAnAgent() throws {
        let root = try fixture()
        let original = try write(root)
        let folder = original.deletingLastPathComponent()
        let empty = folder.appending(path: "Former.plist")
        try PropertyListEncoder().encode([String: String]()).write(to: empty)
        let service = readOnly(root)
        let clean = try service.scan()
        XCTAssertEqual(clean.placeholders, [empty])
        XCTAssertEqual(clean.items.count, 1)
        XCTAssertTrue(clean.issues.isEmpty)
        XCTAssertTrue(clean.canSaveBaseline)
        let item = try XCTUnwrap(clean.items.first)
        XCTAssertNil(item.blocked)

        try write(root, name: "Former")
        XCTAssertThrowsError(try service.setEnabled(false, for: item))
        let conflict = try service.scan()
        XCTAssertTrue(conflict.placeholders.isEmpty)
        XCTAssertTrue(conflict.items.allSatisfy { $0.blocked != nil })
    }

    func testPlaceholderReplacedDuringPolicyCheckPreventsMutation() throws {
        let root = try fixture()
        let url = try write(root)
        let conflict = try Data(contentsOf: url)
        let placeholder = url.deletingLastPathComponent().appending(path: "Other.plist")
        try PropertyListEncoder().encode([String: String]()).write(to: placeholder)
        let queries = OSAllocatedUnfairLock(initialState: 0)
        let service = StartupItems(home: root, library: root.appending(path: "Shared")) { args in
            XCTAssertEqual(args.first, "print-disabled")
            if queries.withLock({ $0 += 1; return $0 }) == 3 {
                try conflict.write(to: placeholder, options: .atomic)
            }
            return Self.output("enabled")
        }
        let item = try XCTUnwrap(service.scan().items.first)
        XCTAssertThrowsError(try service.setEnabled(false, for: item))
        XCTAssertEqual(queries.withLock { $0 }, 3)
        XCTAssertEqual(try Data(contentsOf: placeholder), conflict)
    }

    func testUnreadableOrUntrustedPlaceholdersBlockChangesAndGiveReasons() throws {
        let root = try fixture()
        let url = try write(root).deletingLastPathComponent().appending(path: "Unknown.plist")
        let service = readOnly(root)
        let empty = try PropertyListEncoder().encode([String: String]())
        for contents in [Data(), Data("broken".utf8), try PropertyListEncoder().encode(["RunAtLoad": true]), empty] {
            try contents.write(to: url, options: .atomic)
            if contents == empty {
                try fm.setAttributes([.posixPermissions: 0o666], ofItemAtPath: url.path)
            }
            let report = try service.scan()
            XCTAssertTrue(report.placeholders.isEmpty)
            XCTAssertEqual(report.issues.map(\.url), [url])
            XCTAssertFalse(try XCTUnwrap(report.issues.first).reason.isEmpty)
            XCTAssertEqual(report.skipped, 1)
            XCTAssertNotNil(report.items.first?.blocked)
            XCTAssertNil(report.baseline())
        }
    }

    func testReplacedMissingOrLinkedExecutableCannotBeEnabled() throws {
        let root = try fixture()
        let program = root.appending(path: "Helper")
        try write(root, fields: ["Disabled": true, "Program": program.path])
        let service = readOnly(root)
        XCTAssertNotNil(try service.scan().items.first?.blocked)
        try Data("first".utf8).write(to: program)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let original = try XCTUnwrap(service.scan().items.first)
        XCTAssertNil(original.blocked)
        try Data("second".utf8).write(to: program, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        XCTAssertThrowsError(try service.setEnabled(true, for: original))
        try fm.removeItem(at: program)
        try fm.createSymbolicLink(atPath: program.path, withDestinationPath: "/usr/bin/true")
        XCTAssertNotNil(try service.scan().items.first?.blocked)
    }

    func testNonUserAgentsProtectedLabelsAndUnsafeFilesRemainReadOnly() throws {
        let root = try fixture()
        try write(root, label: "org.example.Shared", source: "Shared/LaunchAgents")
        try write(root, label: "org.example.Service", source: "Shared/LaunchDaemons")
        try write(root, label: "com.apple.System")
        try write(root, label: "org.example.Mismatch", name: "Other")
        try write(root, label: "org.example.Bad/Target", name: "Invalid")
        try write(root, label: "org.example.Bundle", fields: ["BundleProgram": "Contents/MacOS/Example"])
        let url = try write(root)
        try fm.setAttributes([.posixPermissions: 0o666], ofItemAtPath: url.path)
        let service = readOnly(root)
        let items = try service.scan().items
        XCTAssertEqual(items.count, 7)
        for item in items {
            XCTAssertNotNil(item.blocked)
            XCTAssertThrowsError(try service.setEnabled(false, for: item))
        }
    }

    func testUnknownPolicyOverridesAndManagedMachinePreventChanges() throws {
        let root = try fixture()
        try write(root, fields: ["Disabled": true])
        let service = readOnly(root)
        let item = try XCTUnwrap(service.scan().items.first)
        XCTAssertEqual(item.enabled, false)
        let managed = readOnly(root, managed: true)
        XCTAssertThrowsError(try managed.setEnabled(true, for: item))
        let report = try readOnly(root, state: Self.output("other")).scan()
        XCTAssertNil(report.items.first?.enabled)
        XCTAssertNotNil(report.items.first?.blocked)
        XCTAssertFalse(report.warnings.isEmpty)
        XCTAssertThrowsError(try StartupItems.overrides(""))
        XCTAssertThrowsError(try StartupItems.overrides("disabled services = {\n\"a\" => enabled\n\"a\" => disabled\n}"))
        XCTAssertFalse(StartupItems.unmanagedStatus(""))
        XCTAssertFalse(StartupItems.unmanagedStatus("Enrolled via DEP: No\nMDM enrollment: Yes (User Approved)"))
        XCTAssertTrue(StartupItems.unmanagedStatus("Enrolled via DEP: No\nMDM enrollment: No\n"))
    }

    func testSuccessExitWithoutStateChangeIsUnconfirmed() throws {
        let root = try fixture()
        try write(root)
        let service = StartupItems(home: root, library: root.appending(path: "Shared")) { _ in Self.output("enabled") }
        let item = try XCTUnwrap(service.scan().items.first)
        XCTAssertThrowsError(try service.setEnabled(false, for: item))
    }

    func testChangeDuringFinalPolicyCheckPreventsMutation() throws {
        let root = try fixture()
        try write(root)
        let queries = OSAllocatedUnfairLock(initialState: 0)
        let service = StartupItems(home: root, library: root.appending(path: "Shared")) { args in
            XCTAssertEqual(args.first, "print-disabled")
            return queries.withLock { count in
                count += 1
                return Self.output(count <= 2 ? "enabled" : "disabled")
            }
        }
        let item = try XCTUnwrap(service.scan().items.first)
        XCTAssertThrowsError(try service.setEnabled(false, for: item))
        XCTAssertEqual(queries.withLock { $0 }, 3)
    }
}
