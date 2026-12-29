import CoreGraphics
import CoreServices
import Foundation
import ImageIO

public enum SimilarImages {
    private static let extensions: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "webp"]
    private static let types: Set<String> = ["public.jpeg", "public.heic", "public.heif", "public.png", "org.webmproject.webp"]

    public static func preview(_ file: FileItem, maxPixelSize: Int) -> (image: CGImage, width: Int, height: Int)? {
        guard (1...2048).contains(maxPixelSize), file.size <= 48 * 1024 * 1024,
              extensions.contains(file.url.pathExtension.lowercased()) else { return nil }
        return try? Duplicates.withFile(file) { handle, _ -> (CGImage, Int, Int)? in
            guard let data = try handle.read(upToCount: Int(file.size)), data.count == file.size,
                  !Task.isCancelled,
                  let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let type = CGImageSourceGetType(source), types.contains(type as String),
                  CGImageSourceGetCount(source) == 1,
                  let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = info[kCGImagePropertyPixelWidth] as? Int, (1...16384).contains(width),
                  let height = info[kCGImagePropertyPixelHeight] as? Int, (1...16384).contains(height),
                  width * height <= 64_000_000 else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
            let rotated = (5...8).contains(info[kCGImagePropertyOrientation] as? Int ?? 1)
            return rotated ? (image, height, width) : (image, width, height)
        }
    }

    struct Fingerprint: Equatable, Sendable {
        let aspect: Double
        let pixels: [UInt8]
        let hash: UInt64

        init?(_ file: FileItem) {
            guard let preview = SimilarImages.preview(file, maxPixelSize: 128) else { return nil }
            self.init(preview.image, width: preview.width, height: preview.height)
        }

        init?(_ image: CGImage, width: Int, height: Int) {
            guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
                      bytesPerRow: 64, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let buffer = context.data else { return nil }
            context.interpolationQuality = .high
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            aspect = log(Double(width) / Double(height))
            pixels = withExtendedLifetime(context) {
                Array(UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: 1024))
            }

            // Average each 2x2 block for the index. Always compare full color samples before grouping.
            var light = [Int](repeating: 0, count: 64)
            for pixel in 0..<256 {
                let p = pixel * 4
                let luminance = (3 * Int(pixels[p]) + 6 * Int(pixels[p + 1]) + Int(pixels[p + 2])) / 10
                light[(pixel / 32) * 8 + (pixel % 16) / 2] += luminance
            }
            let mean = light.reduce(0, +) / light.count
            guard light.reduce(0, { $0 + abs($1 - mean) }) >= 4 * 10 * light.count else { return nil }
            var bits: UInt64 = 0
            for value in light { bits = (bits << 1) | (value > mean ? 1 : 0) }
            hash = bits
        }

        func close(to other: Self, radius: Int) -> Bool {
            guard abs(aspect - other.aspect) <= Double(radius) * 0.025,
                  (hash ^ other.hash).nonzeroBitCount <= 8 * radius else { return false }
            let limit = pixels.count * 8 * 8 * radius * radius
            var error = 0
            for i in pixels.indices {
                let delta = Int(pixels[i]) - Int(other.pixels[i])
                error += delta * delta
                if error > limit { return false }
            }
            return true
        }
    }

    public static func matches(_ a: FileItem, _ b: FileItem) -> Bool {
        guard a.url != b.url, let first = metadata(a.url), let second = metadata(b.url),
              first.st_dev != second.st_dev || first.st_ino != second.st_ino,
              let left = Fingerprint(a), let right = Fingerprint(b) else { return false }
        return left.close(to: right, radius: 2) && a.isCurrent() && b.isCurrent()
    }

    struct Index<Item: Sendable>: Sendable {
        private(set) var groups: [[Item]] = []
        private var anchors: [Fingerprint] = []
        private var index: [Int: [Int]] = [:]

        private static func keys(_ image: Fingerprint, screenshot: Bool) -> [Int] {
            (0..<4).map { band in
                (screenshot ? 1 << 19 : 0) | (band << 16) | Int((image.hash >> (band * 16)) & 0xffff)
            }
        }

        // Carry whole groups with their original anchors. Re-clustering could split a verified set.
        func retaining(_ keep: Set<Int>, screenshot: (Item) -> Bool) -> Self {
            var result = Self()
            for id in groups.indices where keep.contains(id) {
                for key in Self.keys(anchors[id], screenshot: screenshot(groups[id][0])) {
                    result.index[key, default: []].append(result.groups.count)
                }
                result.anchors.append(anchors[id])
                result.groups.append(groups[id])
            }
            return result
        }

        mutating func insert(_ item: Item, image: Fingerprint, screenshot: Bool) {
            // Limit work in crowded buckets. A half-radius around one anchor keeps every pair close.
            let keys = Self.keys(image, screenshot: screenshot)
            var match: Int?
            for key in keys {
                if let id = index[key]?.suffix(128).first(where: { anchors[$0].close(to: image, radius: 1) }) {
                    match = id
                    break
                }
            }
            if let match {
                groups[match].append(item)
            } else {
                for key in keys { index[key, default: []].append(groups.count) }
                anchors.append(image)
                groups.append([item])
            }
        }
    }

    public static func find(
        in files: [FileItem], measured: (URL, PhotoQuality) -> Void = { _, _ in },
        progress: @Sendable (Int) -> Void = { _ in }
    ) throws -> (groups: [[FileItem]], skipped: Int) {
        var index = Index<(FileItem, PhotoQuality)>()
        var seen = Set<Stamp>()
        var examined = 0
        var skipped = 0
        for file in files {
            try CarePacing.checkpoint()
            guard extensions.contains(file.url.pathExtension.lowercased()) else { continue }
            examined += 1
            if examined.isMultiple(of: 8) { progress(examined) }
            guard let info = metadata(file.url), file.matches(info) else { skipped += 1; continue }
            guard seen.insert(Stamp(info)).inserted else { continue }
            guard let preview = autoreleasepool(invoking: { preview(file, maxPixelSize: 128) }),
                  let image = Fingerprint(preview.image, width: preview.width, height: preview.height)
            else { skipped += 1; continue }

            let name = file.url.deletingPathExtension().lastPathComponent.lowercased()
            let screenshot = name.hasPrefix("screenshot") || name.hasPrefix("screen shot ")
                || MDItemCreateWithURL(nil, file.url as CFURL).flatMap {
                    MDItemCopyAttribute($0, "kMDItemIsScreenCapture" as CFString) as? Bool
                } == true
            let detail = PhotoQuality(preview.image, width: preview.width, height: preview.height, screenshot: screenshot)
            index.insert((file, detail), image: image, screenshot: screenshot)
        }
        progress(examined)
        try Task.checkCancellation()
        var result: [[FileItem]] = []
        for group in index.groups where group.count > 1 {
            var current: [FileItem] = []
            for (file, detail) in group {
                try Task.checkCancellation()
                if file.isCurrent() { current.append(file); measured(file.url, detail) } else { skipped += 1 }
            }
            if current.count > 1 { result.append(current.sorted { $0.size > $1.size }) }
        }
        return (result.sorted { $0[0].size > $1[0].size }, skipped)
    }
}
