import Darwin
import Foundation

struct TrashCheckpoint: Codable, Sendable {
    let batch: UUID
    let index: Int
    var stage: TrashStage?
}

/// Written synchronously before rename. Neither a folder name nor a missing file proves a deletion.
struct TrashStage: Codable, Equatable, Sendable {
    let original: URL
    let token: UUID
    let bin: Stamp
    let staging: Stamp
    let file: Stamp
    let size: Int64
    let blocks: Int64
    let modified: Int
    let nanos: Int
    let mode: mode_t
    let flags: UInt32
    let previous: [URL]

    static func folder(_ token: UUID) -> String { "TidyBeacon Review \(token.uuidString)" }

    init(item: TrashReport.Item, before: stat, token: UUID, staging: stat) {
        original = item.id
        self.token = token
        bin = item.bin
        self.staging = Stamp(staging)
        file = Stamp(before)
        size = before.st_size
        blocks = before.st_blocks
        modified = before.st_mtimespec.tv_sec
        nanos = before.st_mtimespec.tv_nsec
        mode = before.st_mode
        flags = before.st_flags
        previous = item.previousLocations.map(\.original)
    }

    var folder: URL { original.deletingLastPathComponent().appending(component: Self.folder(token), directoryHint: .isDirectory) }
    var staged: URL { folder.appending(component: original.lastPathComponent, directoryHint: .notDirectory) }

    // Reject forged routes, including other users' bins and disconnected or replaced volumes.
    private func root(home: URL) -> URL? {
        let parent = original.deletingLastPathComponent()
        let name = original.lastPathComponent
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"),
              original.path.rangeOfCharacter(from: .controlCharacters) == nil,
              original == parent.appending(component: name, directoryHint: .notDirectory) else { return nil }
        let base: URL
        if parent == home.appending(path: ".Trash", directoryHint: .isDirectory) {
            base = home
        } else {
            guard let volume = TrashInventory.externalVolumes()?.first(where: {
                $0.appending(path: ".Trashes/\(getuid())", directoryHint: .isDirectory) == parent
            }) else { return nil }
            base = volume
        }
        guard let info = directoryInfo(base), info.st_dev == bin.device,
              (try? base.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true,
              file.device == bin.device, file.birth > 0, staging.birth > 0, bin.birth > 0 else { return nil }
        return parent
    }

    private func matches(_ info: stat) -> Bool {
        FileItem.eligible(info) && info.st_mode & 0o111 == 0 && TrashRecovery.sameObject(file, info) &&
            info.st_size == size && info.st_blocks == blocks && info.st_mode == mode && info.st_flags == flags &&
            info.st_mtimespec.tv_sec == modified && info.st_mtimespec.tv_nsec == nanos
    }

    // Inspect the pinned staging directory itself. Even hidden extra entries require Finder review.
    private func containsOnly(_ expected: String, in fd: Int32) -> Bool {
        let copy = dup(fd)
        guard copy >= 0 else { return false }
        guard let stream = fdopendir(copy) else { close(copy); return false }
        defer { closedir(stream) }
        var found = false
        while true {
            errno = 0
            guard let entry = readdir(stream) else { return errno == 0 && found }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
            if name == "." || name == ".." { continue }
            guard !found, name == expected else { return false }
            found = true
        }
    }

    enum Location { case untouched, stranded(Stamp), returned }

    /// Read-only unless a fresh user confirmation supplies the exact observed staged identity.
    func locate(home: URL, ignoring ignored: IgnoreList, returning expected: Stamp? = nil,
                stillCurrent: () throws -> Bool = { false }) throws -> Location {
        let problem = TrashInterruption.Failure.changed
        guard let parent = root(home: home), !ignored.overlaps(original), !ignored.overlaps(folder),
              !previous.contains(where: ignored.overlaps) else { throw problem }
        let name = original.lastPathComponent
        let dir = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard dir >= 0 else { throw problem }
        defer { close(dir) }
        func currentBin() -> Bool {
            guard let info = directoryInfo(parent) else { return false }
            return info.st_uid == getuid() && info.st_mode & 0o022 == 0 && TrashRecovery.sameObject(bin, info)
        }
        var info = stat()
        guard fstat(dir, &info) == 0, TrashRecovery.sameObject(bin, info), currentBin() else { throw problem }
        let atSource = fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0
        if atSource {
            guard expected == nil, matches(info), Stamp(info) == file else { throw problem }
        } else if errno != ENOENT { throw problem }
        let stageName = Self.folder(token)
        let stage = openat(dir, stageName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if stage < 0 && errno == ENOENT && atSource { return .untouched }
        guard stage >= 0 else { throw problem }
        defer { close(stage) }
        func isPrivate(_ info: stat) -> Bool {
            info.st_dev == bin.device && info.st_uid == getuid() && info.st_mode & S_IFMT == S_IFDIR &&
                info.st_mode & 0o7777 == 0o700 && TrashRecovery.sameObject(staging, info)
        }
        func currentStage() -> Bool {
            var current = stat()
            return fstatat(dir, stageName, &current, AT_SYMLINK_NOFOLLOW) == 0 && isPrivate(current)
        }
        guard fstat(stage, &info) == 0, isPrivate(info), currentStage() else { throw problem }
        let stageStamp = Stamp(info)
        if atSource {
            guard fstatat(stage, name, &info, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT else { throw problem }
            return .untouched
        }
        guard containsOnly(name, in: stage), currentBin(), currentStage(),
              !FileManager.default.isUbiquitousItem(at: staged),
              fstat(stage, &info) == 0, Stamp(info) == stageStamp,
              fstatat(stage, name, &info, AT_SYMLINK_NOFOLLOW) == 0, matches(info) else { throw problem }
        guard let expected else { return .stranded(Stamp(info)) }
        guard Stamp(info) == expected else { throw problem }
        try FileUseChecks.requireIdle(staged, regularFile: true)
        let fd = openat(stage, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_EXLOCK)
        guard fd >= 0 else { throw problem }
        defer { close(fd) }
        try Task.checkCancellation()
        guard try stillCurrent(), currentBin(), currentStage(), fstat(stage, &info) == 0, Stamp(info) == stageStamp,
              fstat(fd, &info) == 0, matches(info), Stamp(info) == expected,
              fstatat(stage, name, &info, AT_SYMLINK_NOFOLLOW) == 0, Stamp(info) == expected,
              renameatx_np(stage, name, dir, name, UInt32(RENAME_EXCL)) == 0,
              currentBin(), currentStage(), fstat(fd, &info) == 0, matches(info),
              fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0, matches(info) else { throw problem }
        // Only remove our still-private empty folder. Never remove its contents.
        _ = unlinkat(dir, stageName, AT_REMOVEDIR)
        return .returned
    }
}

public struct TrashInterruption: Codable, Identifiable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case none, untouched, stranded, uncertain, returned }
    public let id: UUID
    public let date: Date
    public let completed: Int
    public let failed: Int
    public let unattempted: Int
    private let stage: TrashStage?
    private var observed: Stamp?
    public private(set) var state: State
    public var untouched: Int { unattempted + (state == .untouched ? 1 : 0) }
    public var original: URL? { stage?.original }
    public var folder: URL? { stage?.folder }

    enum Failure: LocalizedError {
        case changed
        var errorDescription: String? {
            "The item, location or saved review could not be verified. Check both locations in Finder and recheck before continuing."
        }
    }

    init(header: CleanupJournal.Header, entries: [ActivityRecord], checkpoint: TrashCheckpoint) {
        id = header.id
        date = header.date
        completed = entries.count { !$0.failed }
        failed = entries.count { $0.failed && $0.unresolvedDeletion != true }
        stage = checkpoint.stage
        unattempted = max(0, header.planned - completed - failed - (stage == nil ? 0 : 1))
        state = stage == nil ? .none : .uncertain
    }

    mutating func recheck(home: URL, ignoring ignored: IgnoreList) {
        guard let stage, state != .returned else { return }
        switch try? stage.locate(home: home, ignoring: ignored) {
        case .untouched: state = .untouched
        case .stranded(let identity) where observed == nil || observed == identity:
            observed = identity
            state = .stranded
        default: state = .uncertain
        }
    }

    mutating func returnToTrash(home: URL, ignoring ignored: IgnoreList, stillCurrent: () throws -> Bool) throws {
        guard state == .stranded, let stage, let observed,
              case .returned = try stage.locate(home: home, ignoring: ignored, returning: observed, stillCurrent: stillCurrent)
        else { throw Failure.changed }
        state = .returned
    }
}
