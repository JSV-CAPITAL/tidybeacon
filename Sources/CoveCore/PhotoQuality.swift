import CoreGraphics
import Foundation

public struct PhotoQuality: Sendable, Codable {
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
        guard let best = group.max(by: { a,b in
            let left = score(a), right = score(b)
            // File size can reflect compression or metadata. Use it only to break an otherwise equal score.
            if left == right, self == .balanced, let x = a.file, let y = b.file { return x.size < y.size }
            return left < right
        }), score(best).isFinite else { return nil }
        return best
    }

    public func reason(_ keep: PhotoCandidate) -> String {
        let q = keep.quality
        let detail = q.detail.formatted(.number.precision(.fractionLength(1)))
        let size = keep.file.map { " · \($0.size.formatted()) bytes" } ?? ""
        let date = keep.date.map { " · \($0.formatted())" } ?? ""
        return "\(rawValue) · \(q.width) × \(q.height) · edge detail \(detail)\(size)\(date)"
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
    public let batchNumber: Int?
    public var date: Date? { file?.modified ?? asset?.created }
    private let measured: Int64?
    public var size: Int64? { file?.allocated ?? asset?.bytes ?? measured }
    public internal(set) var confidence: SimilarImages.Confidence?
    public var protection: String? { confidence == .possible ? "Inspect only" : asset?.protection }

    init(file: FileItem, quality: PhotoQuality) {
        id = .file(file.url)
        measured = nil
        batchNumber = nil
        name = file.url.lastPathComponent
        self.file = file
        asset = nil
        self.quality = quality
    }

    init(asset: PhotoLibrary.Item, quality: PhotoQuality, batchNumber: Int = 1, measured: Int64? = nil) {
        id = .asset(asset.id)
        self.measured = measured
        self.batchNumber = batchNumber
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
                photoDetails[file.url].map {
                    var photo = PhotoCandidate(file: file, quality: $0)
                    photo.confidence = imageConfidence[file.url]
                    return photo
                }
            }
            return items.count == group.files.count ? items : nil
        }
    }
}
