import AppKit
import Photos
import os

public enum PhotoLibrary {
    public struct Item: Identifiable, Hashable, Sendable, Codable {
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

    public enum Submission: LocalizedError {
        case uncertain
        public var errorDescription: String? {
            "Photos didn’t confirm the change. Check Photos and Recently Deleted. This batch won’t be replayed."
        }
    }

    enum Problem: LocalizedError {
        case access, selection, changed

        var errorDescription: String? {
            switch self {
            case .access: "Photos access is unavailable. Check System Settings → Privacy & Security → Photos."
            case .selection: "Select only eligible photos. Keep a checked original in each group and each exact set. Check more originals if needed."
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

    static func limitedAccess() throws -> Bool {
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

    public static func dateRange(from: Date, through: Date, calendar: Calendar = .current) -> Range<Date>? {
        let start = calendar.startOfDay(for: from)
        guard let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: through)),
              start < end else { return nil }
        return start..<end
    }

    // Continue within one lazy fetch result. Dates alone cannot paginate ties or undated assets.
    public struct Batch: Sendable {
        fileprivate let assets: PHFetchResult<PHAsset>
        let limited: Bool
        public let dates: Range<Date>?
        public let positions: Range<Int>
        public var total: Int { assets.count }
        public var next: Self? {
            guard positions.upperBound < total else { return nil }
            return Self(assets: assets, limited: limited, dates: dates,
                        positions: Self.positions(start: positions.upperBound, count: total))
        }

        static func positions(start: Int, count: Int) -> Range<Int> {
            start..<min(count, start + 10_000)
        }

        static func first(dates: Range<Date>?, limited: Bool) -> Self {
            let options = PHFetchOptions()
            options.includeHiddenAssets = false
            options.includeAssetSourceTypes = .typeUserLibrary
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            if let dates {
                options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate < %@",
                                                dates.lowerBound as NSDate, dates.upperBound as NSDate)
            }
            let assets = PHAsset.fetchAssets(with: .image, options: options)
            return Self(assets: assets, limited: limited, dates: dates, positions: positions(start: 0, count: assets.count))
        }
    }

    static func scan(_ batch: Batch, excluding: Set<Data>, visit: (Item, CGImage) throws -> Void, progress: (Int, Int) -> Void) throws
        -> (unsupported: Int, unavailable: Int) {
        var fresh = [String: PHAsset]()
        var unsupported = 0
        var unavailable = 0
        let count = batch.positions.count
        for (offset, index) in batch.positions.enumerated() {
            try Task.checkCancellation()
            if offset.isMultiple(of: 16) {
                guard try limitedAccess() == batch.limited else { throw Problem.access }
                progress(offset, count)
            }
            // A later batch can outlive a permission change, edit or removal. Preserve its positions only.
            if offset.isMultiple(of: 128) {
                let ids = (index..<min(index + 128, batch.positions.upperBound)).map {
                    batch.assets.object(at: $0).localIdentifier
                }
                let current = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
                fresh.removeAll(keepingCapacity: true)
                for position in 0..<current.count {
                    let asset = current.object(at: position)
                    fresh[asset.localIdentifier] = asset
                }
            }
            try autoreleasepool {
                let saved = batch.assets.object(at: index)
                if !excluding.isEmpty && excluding.contains(PhotoDraft.key(saved.localIdentifier)) { return }
                guard let asset = fresh[saved.localIdentifier], asset.creationDate == saved.creationDate,
                      asset.modificationDate == saved.modificationDate, let item = snapshot(asset)
                else { unsupported += 1; return }
                guard let thumbnail = image(asset, size: 128) else { unavailable += 1; return }
                try visit(item, thumbnail)
            }
        }
        try Task.checkCancellation()
        guard try limitedAccess() == batch.limited else { throw Problem.access }
        progress(count, count)
        return (unsupported, unavailable)
    }

    /// Access can narrow without leaving limited mode. Check metadata again before using prior previews.
    static func changed(_ items: [Item], limited: Bool, progress: (Int) -> Void) throws -> Set<String> {
        var stale = Set<String>()
        for start in stride(from: 0, to: items.count, by: 128) {
            try Task.checkCancellation()
            guard try limitedAccess() == limited else { throw Problem.access }
            progress(start)
            autoreleasepool {
                let page = items[start..<min(items.endIndex, start + 128)]
                var missing = Set(page)
                let current = PHAsset.fetchAssets(withLocalIdentifiers: page.map(\.id), options: nil)
                for index in 0..<current.count {
                    if let item = snapshot(current.object(at: index)) { missing.remove(item) }
                }
                stale.formUnion(missing.map(\.id))
            }
        }
        return stale
    }

    private struct Transfer {
        var id: PHAssetResourceDataRequestID?
        var data: Data? = Data()
    }

    /// Read only a single, local, unedited original. Cap memory even when its size is unknown.
    static func original(_ item: Item) async -> Data? {
        guard !Task.isCancelled, item.protection == nil, (item.bytes ?? 0) <= PhotoOriginals.maxBytes,
              (try? limitedAccess()) != nil,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [item.id], options: nil).firstObject,
              snapshot(asset) == item else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        guard resources.count == 1, let resource = resources.first, resource.type == .photo else { return nil }
        let manager = PHAssetResourceManager.default()
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        let state = OSAllocatedUnfairLock(initialState: Transfer())
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let request = manager.requestData(for: resource, options: options) { chunk in
                    let stop = state.withLock { transfer -> PHAssetResourceDataRequestID? in
                        guard let count = transfer.data?.count else { return nil }
                        guard chunk.count <= PhotoOriginals.maxBytes - count else {
                            transfer.data = nil
                            return transfer.id
                        }
                        transfer.data?.append(chunk)
                        return nil
                    }
                    if let stop { manager.cancelDataRequest(stop) }
                } completionHandler: { error in
                    let data = state.withLock { transfer in
                        transfer.id = nil
                        return transfer.data
                    }
                    continuation.resume(returning: error == nil ? data : nil)
                }
                let stop = state.withLock { transfer in
                    transfer.id = request
                    return transfer.data == nil
                }
                if stop { manager.cancelDataRequest(request) }
            }
        } onCancel: {
            let id = state.withLock { transfer in
                transfer.data = nil
                return transfer.id
            }
            if let id { manager.cancelDataRequest(id) }
        }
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
    static func delete(groups: [[Item]], selected: Set<String>, originals: PhotoOriginals, limited: Bool,
                       beforeSubmit: @Sendable () throws -> Void) async throws {
        let touched = try review(groups: groups, selected: selected)
        let items = touched.flatMap { $0 }
        guard try limitedAccess() == limited else { throw Problem.access }
        let assets = try current(items)
        try verifyImages(touched, selected: selected) { item in
            assets[item.id].flatMap { image($0, size: 128) }
        }
        try await originals.verify(items, selected: selected, read: original)
        try beforeSubmit()
        // Re-fetch keepers as well as deletion targets after the potentially long image checks.
        let fresh = try current(items)
        let targets = selected.compactMap { fresh[$0] }
        guard targets.count == selected.count, try limitedAccess() == limited else { throw Problem.changed }
        try Task.checkCancellation()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(targets as NSArray)
            }
        } catch { throw Submission.uncertain }
    }
}
