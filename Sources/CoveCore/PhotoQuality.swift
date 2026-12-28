import CoreGraphics
import Foundation

public struct PhotoQuality: Sendable {
    public let width: Int
    public let height: Int
    public let screenshot: Bool
    public let detail: Double
    var pixels: Double { Double(width) * Double(height) }

    init(_ image: CGImage, width: Int, height: Int, screenshot: Bool) {
        self.width = width
        self.height = height
        self.screenshot = screenshot
        detail = Self.edgeStrength(image)
    }

    // Compare edge contrast at the same scale. Noise, text and sharpening can all raise this value.
    private static func edgeStrength(_ image: CGImage) -> Double {
        let n = 64
        guard let context = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let buffer = context.data else { return 0 }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
        return withExtendedLifetime(context) {
            let p = buffer.assumingMemoryBound(to: UInt8.self)
            var sum = 0
            for y in 1..<(n - 1) {
                for x in 1..<(n - 1) {
                    let i = y * n + x
                    let neighbors = Int(p[i - n]) + Int(p[i + n]) + Int(p[i - 1]) + Int(p[i + 1])
                    sum += abs(4 * Int(p[i]) - neighbors)
                }
            }
            return Double(sum) / Double((n - 2) * (n - 2))
        }
    }
}

public enum PhotoPreference: String, CaseIterable, Sendable {
    case balanced = "Best balance"
    case resolution = "Most pixels"
    case sharpest = "Sharpest"
    case newest = "Newest"
    case oldest = "Oldest"

    public func keeper(in group: [PhotoCandidate]) -> PhotoCandidate? {
        let pixels = group.map(\.quality.pixels).max() ?? 0
        let detail = group.map(\.quality.detail).max() ?? 0
        func score(_ photo: PhotoCandidate) -> Double {
            switch self {
            case .balanced:
                return 0.55 * photo.quality.pixels / max(pixels, 1) + 0.45 * photo.quality.detail / max(detail, 1)
            case .resolution: return photo.quality.pixels
            case .sharpest: return photo.quality.detail
            case .newest, .oldest:
                guard let date = photo.date else { return -.infinity }
                return date.timeIntervalSinceReferenceDate * (self == .newest ? 1 : -1)
            }
        }
        guard let best = group.max(by: { score($0) < score($1) }), score(best).isFinite else { return nil }
        return best
    }

    public func extras(in groups: [[PhotoCandidate]], keeping selected: Set<PhotoCandidate.ID>) -> [PhotoCandidate] {
        var result = [PhotoCandidate]()
        for group in groups where group.count > 1 && !group.contains(where: { selected.contains($0.id) }) {
            guard let keep = keeper(in: group) else { continue }
            result += group.filter { $0.id != keep.id && $0.protection == nil }
        }
        return result
    }
}

public struct PhotoCandidate: Identifiable, Sendable {
    public enum ID: Hashable, Sendable {
        case file(URL), asset(String)
    }
    public let file: FileItem?
    public let asset: PhotoLibrary.Item?
    public let quality: PhotoQuality
    public let id: ID
    public let name: String
    public var date: Date? { file?.modified ?? asset?.created }
    public var size: Int64? { file?.allocated ?? asset?.bytes }
    public var protection: String? { asset?.protection }

    init(file: FileItem, quality: PhotoQuality) {
        id = .file(file.url)
        name = file.url.lastPathComponent
        self.file = file
        asset = nil
        self.quality = quality
    }

    init(asset: PhotoLibrary.Item, quality: PhotoQuality) {
        id = .asset(asset.id)
        name = asset.name
        self.asset = asset
        file = nil
        self.quality = quality
    }
}

extension Report {
    public var photoGroups: [[PhotoCandidate]] {
        groups.compactMap { group in
            guard group.kind == .similar else { return nil }
            let items = group.files.compactMap { file in
                photoDetails[file.url].map { PhotoCandidate(file: file, quality: $0) }
            }
            return items.count == group.files.count ? items : nil
        }
    }
}

public struct LibraryScan: Sendable {
    public let groups: [[PhotoCandidate]]
    public let batch: PhotoLibrary.Batch
    public let originals: PhotoOriginals
    public let unsupported: Int
    public let unavailable: Int
    public let lowDetail: Int
    public var examined: Int { batch.positions.count }
    public var skipped: Int { unsupported + unavailable + lowDetail }
    public var limited: Bool { batch.limited }
    public let date = Date()

    public func delete(selected: Set<String>) async throws {
        try await PhotoLibrary.delete(groups: groups.map { $0.compactMap(\.asset) }, selected: selected,
                                      originals: originals, limited: limited)
    }

    public static func scan(dates: Range<Date>? = nil, continuing next: PhotoLibrary.Batch? = nil,
                            progress: @Sendable (String, Int) -> Void) async throws -> Self {
        progress("Waiting for Photos access", 0)
        let limited = try await PhotoLibrary.requestAccess()
        try Task.checkCancellation()
        let batch = next ?? PhotoLibrary.Batch.first(dates: dates, limited: limited)
        guard batch.limited == limited else { throw PhotoLibrary.Problem.access }
        var index = SimilarImages.Index<PhotoCandidate>()
        var lowDetail = 0
        let stats = try PhotoLibrary.scan(batch, visit: { item, image in
            guard let fingerprint = SimilarImages.Fingerprint(image, width: item.width, height: item.height) else {
                lowDetail += 1
                return
            }
            let quality = PhotoQuality(image, width: item.width, height: item.height, screenshot: item.isScreenshot)
            index.insert(PhotoCandidate(asset: item, quality: quality), image: fingerprint, screenshot: item.isScreenshot)
        }, progress: { checked, total in
            if checked <= 1 || checked.isMultiple(of: 10) || checked == total {
                progress("Comparing Apple Photos · \(total.formatted()) images", checked)
            }
        })
        try Task.checkCancellation()
        let groups = index.groups.filter { $0.count > 1 }
        progress("Checking local originals in matching groups", 0)
        let originals = try await PhotoOriginals.compare(groups.map { $0.compactMap(\.asset) }, read: PhotoLibrary.original)
        guard try PhotoLibrary.limitedAccess() == limited else { throw PhotoLibrary.Problem.access }
        return Self(groups: groups, batch: batch, originals: originals, unsupported: stats.unsupported,
                    unavailable: stats.unavailable, lowDetail: lowDetail)
    }
}
