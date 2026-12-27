import AppKit
import Photos

public enum PhotoLibrary {
    public struct Item: Identifiable, Hashable, Sendable {
        public let id: String
        public let name: String
        public let width: Int
        public let height: Int
        public let created: Date?
        public let bytes: Int64?
        public let isScreenshot: Bool
        public let protection: String?
        let modified: Date?

        init(id: String, name: String, width: Int, height: Int, created: Date? = nil,
             bytes: Int64? = nil, isScreenshot: Bool = false, protection: String? = nil, modified: Date? = nil) {
            self.id = id
            self.name = name
            self.width = width
            self.height = height
            self.created = created
            self.bytes = bytes
            self.isScreenshot = isScreenshot
            self.protection = protection
            self.modified = modified
        }
    }

    private enum Problem: LocalizedError {
        case access, selection, changed

        var errorDescription: String? {
            switch self {
            case .access: "Photos access is unavailable. Check System Settings → Privacy & Security → Photos."
            case .selection: "Select only eligible photos and keep at least one image in every group."
            case .changed: "A photo changed, is unavailable or no longer matches a retained image. Scan Photos again."
            }
        }
    }

    /// Call only when the user chooses Apple Photos. Returns true for limited access.
    public static func requestAccess() async throws -> Bool {
        try Task.checkCancellation()
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        try Task.checkCancellation()
        return try limitedAccess()
    }

    private static func limitedAccess() throws -> Bool {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: return false
        case .limited: return true
        default: throw Problem.access
        }
    }

    private static func snapshot(_ asset: PHAsset) -> Item? {
        guard asset.mediaType == .image, !asset.isHidden, asset.sourceType == .typeUserLibrary,
              asset.pixelWidth > 0, asset.pixelHeight > 0 else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let original = resources.first(where: { $0.type == .photo }) else { return nil }
        var name: String
        var bytes: Int64?
        var rated = false
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            name = original.filename ?? ""
            rated = asset.rating != .unset
            if resources.count == 1, let size = original.dataSize, size > 0 { bytes = Int64(size) }
        } else { name = original.originalFilename }
        #else
        name = original.originalFilename
        #endif
        if name.isEmpty || name.rangeOfCharacter(from: .controlCharacters) != nil { name = "Photo" }
        let reason: String?
        if asset.isFavorite || rated { reason = "Favorite or rated" }
        else if asset.hasAdjustments { reason = "Edited photo" }
        else if asset.burstIdentifier != nil || asset.representsBurst { reason = "Burst" }
        else if asset.mediaSubtypes.contains(.photoLive) { reason = "Live Photo" }
        else if asset.playbackStyle != .image || !asset.mediaSubtypes.subtracting(.photoScreenshot).isEmpty ||
                    resources.count != 1 || !["public.jpeg", "public.heic", "public.heif", "public.png"].contains(original.uniformTypeIdentifier) {
            reason = "Special format or multiple resources"
        } else if asset.modificationDate == nil || !asset.canPerform(.delete) { reason = "Unavailable for removal" }
        else { reason = nil }
        return Item(id: asset.localIdentifier, name: name, width: asset.pixelWidth, height: asset.pixelHeight,
                    created: asset.creationDate, bytes: bytes, isScreenshot: asset.mediaSubtypes.contains(.photoScreenshot),
                    protection: reason, modified: asset.modificationDate)
    }

    private static func image(_ asset: PHAsset, size: Int) -> CGImage? {
        guard !Task.isCancelled, (1...2048).contains(size) else { return nil }
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = false
        options.isSynchronous = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        var result: CGImage?
        PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: size, height: size),
                                              contentMode: .aspectFit, options: options) { image, info in
            guard info?[PHImageErrorKey] == nil, info?[PHImageCancelledKey] as? Bool != true,
                  info?[PHImageResultIsDegradedKey] as? Bool != true, info?[PHImageResultIsInCloudKey] as? Bool != true
            else { return }
            result = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        return result
    }

    /// Run off the main thread. Decode one local thumbnail at a time and stop between requests.
    public static func scan(_ visit: (Item, CGImage) -> Void, progress: (Int, Int) -> Void = { _, _ in }) throws
        -> (examined: Int, skipped: Int, truncated: Bool) {
        let limited = try limitedAccess()
        let limit = 10_000
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        options.includeAssetSourceTypes = .typeUserLibrary
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = limit + 1
        let assets = PHAsset.fetchAssets(with: .image, options: options)
        let count = min(assets.count, limit)
        var skipped = 0
        for index in 0..<count {
            try Task.checkCancellation()
            if index.isMultiple(of: 16) {
                guard try limitedAccess() == limited else { throw Problem.access }
                progress(index, count)
            }
            autoreleasepool {
                let asset = assets.object(at: index)
                guard let item = snapshot(asset), let thumbnail = image(asset, size: 128) else { skipped += 1; return }
                visit(item, thumbnail)
            }
        }
        try Task.checkCancellation()
        guard try limitedAccess() == limited else { throw Problem.access }
        progress(count, count)
        return (count, skipped, assets.count > count)
    }

    /// Run off the main thread. A stale Photos result must never preview a different revision.
    public static func preview(_ item: Item, maxPixelSize: Int) -> CGImage? {
        guard !Task.isCancelled, (try? limitedAccess()) != nil,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [item.id], options: nil).firstObject,
              snapshot(asset) == item else { return nil }
        return image(asset, size: maxPixelSize)
    }

    static func review(groups: [[Item]], selected: Set<String>) throws -> [[Item]] {
        guard !selected.isEmpty else { throw Problem.selection }
        var seen = Set<String>()
        let touched = groups.filter { $0.contains { selected.contains($0.id) } }
        for group in touched {
            guard let keeper = group.first(where: { !selected.contains($0.id) }) else { throw Problem.selection }
            for item in group {
                guard !item.id.isEmpty, item.isScreenshot == keeper.isScreenshot,
                      seen.insert(item.id).inserted, !selected.contains(item.id) || item.protection == nil
                else { throw Problem.selection }
            }
        }
        guard selected.isSubset(of: seen) else { throw Problem.selection }
        return touched
    }

    private static func current(_ items: [Item]) throws -> [String: PHAsset] {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: items.map(\.id), options: nil)
        guard assets.count == items.count else { throw Problem.changed }
        var byID = [String: PHAsset]()
        for index in 0..<assets.count {
            let asset = assets.object(at: index)
            byID[asset.localIdentifier] = asset
        }
        for item in items {
            try Task.checkCancellation()
            guard let asset = byID[item.id], autoreleasepool(invoking: { snapshot(asset) }) == item
            else { throw Problem.changed }
        }
        return byID
    }

    static func verifyImages(_ touched: [[Item]], selected: Set<String>, thumbnail: (Item) -> CGImage?) throws {
        for group in touched {
            var retained = [SimilarImages.Fingerprint]()
            var removing = [SimilarImages.Fingerprint]()
            for item in group {
                try Task.checkCancellation()
                guard let sample = autoreleasepool(invoking: {
                    thumbnail(item).flatMap { SimilarImages.Fingerprint($0, width: item.width, height: item.height) }
                }) else { throw Problem.changed }
                if selected.contains(item.id) { removing.append(sample) } else { retained.append(sample) }
            }
            for sample in removing {
                try Task.checkCancellation()
                guard retained.contains(where: { sample.close(to: $0, radius: 2) }) else { throw Problem.changed }
            }
        }
    }

    /// The caller must present the full selection and sync warning before requesting this Photos change.
    public static func delete(groups: [[Item]], selected: Set<String>) async throws {
        let touched = try review(groups: groups, selected: selected)
        let items = touched.flatMap { $0 }
        let limited = try limitedAccess()
        let assets = try current(items)
        try verifyImages(touched, selected: selected) { item in
            assets[item.id].flatMap { image($0, size: 128) }
        }
        // Re-fetch keepers as well as deletion targets after the potentially long image checks.
        let fresh = try current(items)
        let targets = selected.compactMap { fresh[$0] }
        guard targets.count == selected.count, try limitedAccess() == limited else { throw Problem.changed }
        try Task.checkCancellation()
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(targets as NSArray)
        }
    }
}
