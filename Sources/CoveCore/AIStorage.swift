import Darwin
import Foundation

public struct AIReport: Sendable {
    public let items: [ToolItem]
    public let ollama: ToolItem?
    public let running: Bool
    public let skipped: Int
    public let comparisons: [AIModel]

    // Hub metadata alone is a hint. Even one repeated shard doesn't justify removing an entire folder.
    public var repeatedWeights: Set<URL> {
        var first = [AIModel.Weight: URL]()
        var repeated = Set<URL>()
        for model in comparisons {
            for weight in model.weights {
                if let other = first[weight], other != model.url {
                    repeated.insert(other)
                    repeated.insert(model.url)
                } else { first[weight] = model.url }
            }
        }
        return repeated
    }

    // Ollama tags can point to shared blobs. Two tags alone never count as copies.
    public var possibleCopies: Set<URL> {
        let groups = Dictionary(grouping: comparisons, by: \.match)
        return Set(groups.values.filter { $0.count > 1 && $0.contains { !$0.shared } }
            .flatMap { $0.map(\.url) }).union(repeatedWeights)
    }
}

public struct AIModel: Identifiable, Sendable {
    public var id: URL { url }
    public let url: URL
    public let label: String
    public let shared: Bool
    public var weightCount: Int { match.sizes.count }
    public var weightBytes: Int64? { CleanupOutcome.total(match.sizes.map(Optional.some)) }

    fileprivate struct Match: Hashable {
        let family: String
        let sizes: [Int64]
    }
    fileprivate let match: Match
    struct Weight: Hashable, Sendable {
        let blob: String
        let size: Int64
    }
    let weights: [Weight]

    init(url: URL, label: String, name: String, sizes: [Int64], weights: [Weight] = [], shared: Bool = false) {
        self.url = url
        self.label = label
        self.shared = shared
        self.weights = weights
        let lower = name.lowercased()
        let family = lower.hasSuffix("-gguf") ? String(lower.dropLast(5)) : lower
        match = Match(family: family, sizes: sizes.sorted())
    }
}

public struct AIStorage: Sendable {
    let home: URL
    let now: @Sendable () -> Date
    private var hub: URL { home.appending(path: ".cache/huggingface/hub", directoryHint: .isDirectory) }
    private var studio: URL { home.appending(path: ".lmstudio/models", directoryHint: .isDirectory) }
    private static let publishers = ["lmstudio-community", "bartowski", "TheBloke"]
    private static let studioIDs = ["ai.elementlabs.lmstudio", "ai.elementlabs.lmstudio.helper"]

    public init() { self.init(home: FileManager.default.homeDirectoryForCurrentUser) }
    init(home: URL, now: @escaping @Sendable () -> Date = { .now }) {
        self.home = home
        self.now = now
    }

    func safe(_ dir: URL) -> Bool {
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

    func children(_ dir: URL) -> [URL]? {
        guard safe(dir) else { return nil }
        return try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [])
    }

    // Imported models may be unique. Exclude unknown publishers, mixed folders and split downloads.
    private func studioModel(_ dir: URL, sizes: inout [Int64]) throws -> Bool {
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
            sizes.append(file.size)
        }
        return true
    }

    private func hubModel(_ dir: URL, weights: inout [AIModel.Weight]) throws -> Bool {
        guard dir.deletingLastPathComponent().pathComponents == hub.pathComponents,
              dir.lastPathComponent.wholeMatch(of: /models--[A-Za-z0-9][A-Za-z0-9._-]*/) != nil,
              let parts = children(dir), parts.allSatisfy({ ["blobs", "snapshots", "refs", ".no_exist"].contains($0.lastPathComponent) }),
              let blobs = children(dir.appending(path: "blobs")), !blobs.isEmpty,
              let revisions = children(dir.appending(path: "snapshots")), !revisions.isEmpty else { return false }
        var lengths = [String: Int64]()
        for blob in blobs {
            try Task.checkCancellation()
            guard blob.lastPathComponent.wholeMatch(of: /[0-9a-f]{40}([0-9a-f]{24})?/) != nil,
                  let file = FileItem.capture(blob) else { return false }
            lengths[blob.lastPathComponent] = file.size
        }
        // Snapshot links must point to blobs in this very cache. Never open their targets.
        var used = Set<String>()
        var weightIDs = Set<String>()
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
                          link.hasPrefix(prefix), lengths[String(link.dropFirst(prefix.count))] != nil else { return false }
                    used.insert(String(link.dropFirst(prefix.count)))
                    if ["safetensors", "gguf", "bin", "onnx", "pt", "pth", "ckpt", "h5",
                        "mlmodel", "msgpack", "tflite", "ggml", "onnx_data"].contains(entry.pathExtension.lowercased()) {
                        weightIDs.insert(String(link.dropFirst(prefix.count)))
                    }
                }
            }
        }
        guard !weightIDs.isEmpty, used.count == lengths.count else { return false }
        for id in weightIDs {
            guard let size = lengths[id] else { return false }
            weights.append(AIModel.Weight(blob: id, size: size))
        }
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

    private func inspect(_ dir: URL) throws -> (item: ToolItem, model: AIModel)? {
        guard FileManager.default.isDeletableFile(atPath: dir.path) else { return nil }
        var sizes = [Int64]()
        var weights = [AIModel.Weight]()
        let label: String
        let name: String
        if try hubModel(dir, weights: &weights) {
            sizes = weights.map(\.size)
            name = dir.lastPathComponent.dropFirst("models--".count).replacingOccurrences(of: "--", with: "/")
            label = "Hugging Face · \(name)"
        } else if try studioModel(dir, sizes: &sizes) {
            name = dir.lastPathComponent
            label = "LM Studio · \(dir.deletingLastPathComponent().lastPathComponent)/\(dir.lastPathComponent)"
        } else { return nil }
        guard let item = try ToolItem.capture(dir, label: label) else { return nil }
        let family = name.split(separator: "/").last.map(String.init) ?? name
        return (item, AIModel(url: dir, label: label, name: family, sizes: sizes, weights: weights))
    }

    func retryLocks(for dir: URL) throws -> URL? {
        guard dir.deletingLastPathComponent().pathComponents == hub.pathComponents else { return nil }
        let locks = hub.appending(path: ".locks").appending(component: dir.lastPathComponent)
        if metadata(locks) == nil && errno == ENOENT { return nil }
        guard let entries = children(locks) else { throw FileUseFailure.unverified }
        return entries.isEmpty ? nil : locks
    }

    func retryCandidate(_ url: URL, isRunning: (String) -> Bool) throws -> ToolItem? {
        guard safe(url) else { return nil }
        if let cache = assistantCache(at: url) {
            guard !cache.running(isRunning), let item = try inspectCache(cache), !cache.running(isRunning) else { return nil }
            return item
        }
        if url.deletingLastPathComponent().pathComponents == hub.pathComponents {
            do { _ = try retryLocks(for: url) } catch { return nil }
        } else if Self.studioIDs.contains(where: isRunning) { return nil }
        return try inspect(url)?.item
    }

    public func scan(ignoring ignored: IgnoreList = .init(), isRunning: @Sendable (String) -> Bool) throws -> AIReport {
        try scan(under: nil, ignoring: ignored, isRunning: isRunning)
    }

    func scan(under rootFilter: URL?, ignoring ignored: IgnoreList, isRunning: @Sendable (String) -> Bool) throws -> AIReport {
        try Task.checkCancellation()
        var items = [ToolItem]()
        var comparisons = [AIModel]()
        var skipped = 0
        let checkStudio = rootFilter == nil || rootFilter == studio
        let running = checkStudio && Self.studioIDs.contains(where: isRunning)
        var roots = rootFilter == nil || rootFilter == hub ? [hub] : []
        if checkStudio && !running {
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
                guard let result = try? inspect(dir), (result.item.bytes ?? 0) > 0 else { skipped += 1; continue }
                items.append(result.item)
                comparisons.append(result.model)
            }
        }
        let models = home.appending(path: ".ollama/models", directoryHint: .isDirectory)
        var ollama: ToolItem?
        if rootFilter == nil, !ignored.overlaps(models), metadata(models) != nil || errno != ENOENT {
            if safe(models) { ollama = try ToolItem.capture(models, label: "Ollama · Shared model store") }
            if ollama == nil { skipped += 1 }
            else { comparisons += try ollamaModels(models) }
        }
        try Task.checkCancellation()
        return AIReport(items: items.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) },
                        ollama: ollama, running: running, skipped: skipped,
                        comparisons: comparisons.sorted {
                            if $0.match.family != $1.match.family { return $0.match.family < $1.match.family }
                            if $0.match.sizes != $1.match.sizes { return $0.match.sizes.lexicographicallyPrecedes($1.match.sizes) }
                            return $0.label < $1.label
                        })
    }

    public func clean(_ items: [ToolItem], isRunning: @Sendable (String) -> Bool) -> [ToolReceipt] {
        clean(items, isRunning: isRunning) { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    func clean(_ items: [ToolItem], isRunning: (String) -> Bool, move: (URL) throws -> Void) -> [ToolReceipt] {
        items.map { item in
            let dir = item.url
            do {
                try FileUseChecks.checkCancellation()
                if let cache = assistantCache(at: dir) {
                    let failure = ToolReceipt(item: item, failure: "Cache changed or unavailable. Quit the assistant and scan again.")
                    guard !cache.running(isRunning), (try? inspectCache(cache)) == item, safe(dir) else { return failure }
                    try FileUseChecks.requireIdle(dir)
                    guard !cache.running(isRunning), safe(dir), item.isCurrent() else { return failure }
                } else {
                    let failure = ToolReceipt(item: item, failure: "Model changed or unavailable. Quit model tools and scan again.")
                    guard let result = try? inspect(dir), result.item == item, safe(dir) else { return failure }
                    let isHub = dir.deletingLastPathComponent().pathComponents == hub.pathComponents
                    let locks = hub.appending(path: ".locks").appending(component: dir.lastPathComponent)
                    var lockTree: URL?
                    var stamp: Stamp?
                    if isHub {
                        if let info = metadata(locks) {
                            guard safe(locks), let entries = children(locks) else { return failure }
                            stamp = Stamp(info)
                            if !entries.isEmpty { lockTree = locks }
                        } else if errno != ENOENT { return failure }
                    } else if Self.studioIDs.contains(where: isRunning) { return failure }
                    try FileUseChecks.requireIdle(dir, locks: lockTree)
                    guard isHub || !Self.studioIDs.contains(where: isRunning),
                          safe(dir), item.isCurrent() else { return failure }
                    if isHub {
                        let after = metadata(locks).map(Stamp.init)
                        guard after == stamp, after != nil || errno == ENOENT else { return failure }
                    }
                }
                try FileUseChecks.checkCancellation()
                try CleanupJournal.current?.prepareFolder(item)
                try move(dir)
                return ToolReceipt(item: item, failure: nil)
            } catch let reason as FileUseFailure {
                return .held(item, reason)
            } catch { return ToolReceipt(item: item, failure: error.localizedDescription) }
        }
    }
}
