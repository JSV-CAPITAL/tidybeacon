import Foundation

extension AIStorage {
    private struct Manifest: Decodable {
        let layers: [Layer]
        struct Layer: Decodable {
            let mediaType: String
            let digest: String
            let size: Int64
        }
    }

    // Resolve metadata in the default registry only. Never open the model blobs or
    // expose manifest contents (which can include prompt templates and settings).
    func ollamaModels(_ store: URL) throws -> [AIModel] {
        let registry = store.appending(path: "manifests/registry.ollama.ai", directoryHint: .isDirectory)
        let blobs = store.appending(path: "blobs", directoryHint: .isDirectory)
        guard safe(blobs) else { return [] }
        var models = [AIModel]()
        func entries(_ folder: URL) -> [URL] {
            (children(folder) ?? []).filter {
                $0.lastPathComponent.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]*/) != nil
            }
        }
        for author in entries(registry) {
            try Task.checkCancellation()
            for repo in entries(author) {
                try Task.checkCancellation()
                for tag in entries(repo) {
                    try Task.checkCancellation()
                    guard let file = FileItem.capture(tag), file.size > 0, file.size <= 131_072,
                          let data = try? Duplicates.withFile(file, { handle, _ in try handle.read(upToCount: Int(file.size)) }),
                          let manifest = try? JSONDecoder().decode(Manifest.self, from: data)
                    else { continue }
                    let weights = manifest.layers.filter { $0.mediaType == "application/vnd.ollama.image.model" }
                    var sizes = [String: Int64]()
                    for layer in weights {
                        try Task.checkCancellation()
                        guard layer.digest.wholeMatch(of: /sha256:[0-9a-f]{64}/) != nil else { continue }
                        let path = layer.digest.replacingOccurrences(of: ":", with: "-")
                        guard let blob = FileItem.capture(blobs.appending(component: path)),
                              blob.size > 0, blob.size == layer.size else { continue }
                        sizes[path] = blob.size
                    }
                    guard !sizes.isEmpty, sizes.count == weights.count else { continue }
                    let label = "Ollama · \(author.lastPathComponent)/\(repo.lastPathComponent):\(tag.lastPathComponent)"
                    models.append(AIModel(url: tag, label: label, name: repo.lastPathComponent,
                                          sizes: Array(sizes.values), shared: true))
                }
            }
        }
        return models
    }
}
