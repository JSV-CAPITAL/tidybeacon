import Darwin
import Foundation

public struct AIReport: Sendable {
    public let items: [ToolItem]
    public let ollama: ToolItem?
    public let running: Bool
    public let skipped: Int
}

public struct AIStorage: Sendable {
    private let home: URL
    private var hub: URL { home.appending(path: ".cache/huggingface/hub", directoryHint: .isDirectory) }
    private var studio: URL { home.appending(path: ".lmstudio/models", directoryHint: .isDirectory) }
    private static let publishers = ["lmstudio-community", "bartowski", "TheBloke"]
    private static let studioIDs = ["ai.elementlabs.lmstudio", "ai.elementlabs.lmstudio.helper"]

    public init() { self.init(home: FileManager.default.homeDirectoryForCurrentUser) }
    init(home: URL) { self.home = home }

    private func safe(_ dir: URL) -> Bool {
        guard dir.isFileURL, dir.pathComponents.starts(with: home.pathComponents),
              let base = directoryInfo(home) else { return false }
        var current = dir
        while current.pathComponents.count > home.pathComponents.count {
            guard let info = directoryInfo(current), info.st_uid == getuid(), info.st_dev == base.st_dev,
                  info.st_flags & UInt32(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE) == 0,
                  metadata(current.appending(path: ".git")) == nil, errno == ENOENT else { return false }
            current.deleteLastPathComponent()
        }
        return true
    }

    private func children(_ dir: URL) -> [URL]? {
        guard safe(dir) else { return nil }
        return try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [])
    }

    // Imported models may be unique. Exclude unknown publishers, mixed folders and split downloads.
    private func studioModel(_ dir: URL) throws -> Bool {
        let author = dir.deletingLastPathComponent()
        guard author.deletingLastPathComponent().pathComponents == studio.pathComponents,
              Self.publishers.contains(author.lastPathComponent),
              dir.lastPathComponent.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]*-GGUF/) != nil,
              let files = children(dir), !files.isEmpty else { return false }
        for url in files {
            try Task.checkCancellation()
            guard url.pathExtension.lowercased() == "gguf", !url.lastPathComponent.hasPrefix("."),
                  !url.lastPathComponent.lowercased().contains("-of-"),
                  let file = FileItem.capture(url), file.size > 4,
                  try Duplicates.withFile(file, { handle, _ in try handle.read(upToCount: 4) }) == Data("GGUF".utf8)
            else { return false }
        }
        return true
    }

    private func hubModel(_ dir: URL) throws -> Bool {
        guard dir.deletingLastPathComponent().pathComponents == hub.pathComponents,
              dir.lastPathComponent.wholeMatch(of: /models--[A-Za-z0-9][A-Za-z0-9._-]*/) != nil,
              let parts = children(dir), parts.allSatisfy({ ["blobs", "snapshots", "refs", ".no_exist"].contains($0.lastPathComponent) }),
              let blobs = children(dir.appending(path: "blobs")), !blobs.isEmpty,
              let revisions = children(dir.appending(path: "snapshots")), !revisions.isEmpty else { return false }
        let ids = Set(blobs.map(\.lastPathComponent))
        for blob in blobs {
            try Task.checkCancellation()
            guard blob.lastPathComponent.wholeMatch(of: /[0-9a-f]{40}([0-9a-f]{24})?/) != nil,
                  FileItem.capture(blob) != nil else { return false }
        }
        // Snapshot links must point to blobs in this very cache. Never open their targets.
        var used = Set<String>()
        var weights = false
        for revision in revisions {
            guard revision.lastPathComponent.wholeMatch(of: /[0-9a-f]{40}/) != nil else { return false }
            var stack = [revision]
            while let folder = stack.popLast() {
                try Task.checkCancellation()
                guard let entries = children(folder), !entries.isEmpty else { return false }
                let prefix = String(repeating: "../", count: folder.pathComponents.count - dir.pathComponents.count) + "blobs/"
                for entry in entries {
                    guard let info = metadata(entry), info.st_uid == getuid() else { return false }
                    if info.st_mode & S_IFMT == S_IFDIR { stack.append(entry); continue }
                    guard info.st_mode & S_IFMT == S_IFLNK,
                          let link = try? FileManager.default.destinationOfSymbolicLink(atPath: entry.path),
                          link.hasPrefix(prefix), ids.contains(String(link.dropFirst(prefix.count))) else { return false }
                    used.insert(String(link.dropFirst(prefix.count)))
                    if ["safetensors", "gguf", "bin", "onnx", "pt", "pth", "ckpt", "h5"].contains(entry.pathExtension.lowercased()) {
                        weights = true
                    }
                }
            }
        }
        guard weights, used == ids else { return false }
        for part in parts where ["refs", ".no_exist"].contains(part.lastPathComponent) {
            var stack = [part]
            while let folder = stack.popLast() {
                try Task.checkCancellation()
                guard let entries = children(folder) else { return false }
                for entry in entries {
                    guard let info = metadata(entry), info.st_uid == getuid() else { return false }
                    if info.st_mode & S_IFMT == S_IFDIR { stack.append(entry); continue }
                    guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return false }
                    if part.lastPathComponent == "refs" {
                        guard let file = FileItem.capture(entry), file.size == 40,
                              let data = try Duplicates.withFile(file, { handle, _ in try handle.read(upToCount: 40) }),
                              revisions.contains(where: { $0.lastPathComponent == String(decoding: data, as: UTF8.self) })
                        else { return false }
                    } else if info.st_size != 0 { return false }
                }
            }
        }
        return true
    }

    private func inspect(_ dir: URL) throws -> ToolItem? {
        guard FileManager.default.isDeletableFile(atPath: dir.path) else { return nil }
        let label: String
        if try hubModel(dir) {
            let name = dir.lastPathComponent.dropFirst("models--".count).replacingOccurrences(of: "--", with: "/")
            label = "Hugging Face · \(name)"
        } else if try studioModel(dir) {
            label = "LM Studio · \(dir.deletingLastPathComponent().lastPathComponent)/\(dir.lastPathComponent)"
        } else { return nil }
        return try ToolItem.capture(dir, label: label)
    }

    public func scan(ignoring ignored: IgnoreList = .init(), isRunning: @Sendable (String) -> Bool) throws -> AIReport {
        try Task.checkCancellation()
        var items = [ToolItem]()
        var skipped = 0
        let running = Self.studioIDs.contains(where: isRunning)
        var roots = [hub]
        if !running {
            roots += Self.publishers.map { studio.appending(component: $0, directoryHint: .isDirectory) }
        }
        for root in roots {
            if ignored.contains(root) { continue }
            if metadata(root) == nil, errno == ENOENT { continue }
            guard let candidates = children(root) else { skipped += 1; continue }
            for dir in candidates {
                try Task.checkCancellation()
                if root == hub && !dir.lastPathComponent.hasPrefix("models--") { continue }
                if ignored.overlaps(dir) { continue }
                guard let item = try? inspect(dir), (item.bytes ?? 0) > 0 else { skipped += 1; continue }
                items.append(item)
            }
        }
        let models = home.appending(path: ".ollama/models", directoryHint: .isDirectory)
        var ollama: ToolItem?
        if !ignored.overlaps(models), metadata(models) != nil || errno != ENOENT {
            if safe(models) { ollama = try ToolItem.capture(models, label: "Ollama · Shared model store") }
            if ollama == nil { skipped += 1 }
        }
        try Task.checkCancellation()
        return AIReport(items: items.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) },
                        ollama: ollama, running: running, skipped: skipped)
    }

    // lsof +D can report open files AND exit 1 if another path had no match.
    private func idle(_ dir: URL) -> Bool {
        guard safe(dir) else { return false }
        let task = Process()
        let output = Pipe()
        let fd = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) >= 0 else { return false }
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        task.arguments = ["-nP", "-F", "p", "+D", dir.path]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output
        task.standardError = output
        do { try task.run() } catch { return false }
        let deadline = ContinuousClock.now + .seconds(10)
        var byte: UInt8 = 0
        while task.isRunning {
            guard !Task.isCancelled, ContinuousClock.now < deadline, Darwin.read(fd, &byte, 1) <= 0 else {
                if task.isRunning { task.terminate() }
                return false
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        return task.terminationReason == .exit && task.terminationStatus == 1
            && Darwin.read(fd, &byte, 1) == 0
    }

    public func clean(_ items: [ToolItem], isRunning: @Sendable (String) -> Bool) -> [ToolReceipt] {
        clean(items, isRunning: isRunning) { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    func clean(_ items: [ToolItem], isRunning: (String) -> Bool, move: (URL) throws -> Void) -> [ToolReceipt] {
        items.map { item in
            let dir = item.url
            let failure = ToolReceipt(item: item, failure: "Model changed, busy or unavailable. Quit model tools and scan again.")
            guard (try? inspect(dir)) == item else { return failure }
            let isHub = dir.deletingLastPathComponent().pathComponents == hub.pathComponents
            if isHub {
                let locks = hub.appending(path: ".locks").appending(component: dir.lastPathComponent)
                if metadata(locks) != nil || errno != ENOENT {
                    guard let entries = children(locks), entries.isEmpty || idle(locks) else { return failure }
                }
            } else if Self.studioIDs.contains(where: isRunning) { return failure }
            guard idle(dir), isHub || !Self.studioIDs.contains(where: isRunning),
                  safe(dir), item.isCurrent() else { return failure }
            do {
                try move(dir)
                return ToolReceipt(item: item, failure: nil)
            } catch { return ToolReceipt(item: item, failure: error.localizedDescription) }
        }
    }
}
