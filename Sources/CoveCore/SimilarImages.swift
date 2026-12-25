import CoreGraphics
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

    private struct Fingerprint {
        let aspect: Double
        let pixels: [UInt8]
        let hash: UInt64

        init?(_ file: FileItem) {
            guard let preview = SimilarImages.preview(file, maxPixelSize: 128),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
                      bytesPerRow: 64, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let buffer = context.data else { return nil }
            context.interpolationQuality = .high
            context.setBlendMode(.copy)
            context.draw(preview.image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            aspect = log(Double(preview.width) / Double(preview.height))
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

    public static func find(
        in files: [FileItem], progress: @Sendable (Int) -> Void = { _ in }
    ) throws -> (groups: [[FileItem]], skipped: Int) {
        var groups: [[FileItem]] = []
        var anchors: [Fingerprint] = []
        var index: [Int: [Int]] = [:]
        var seen = Set<Stamp>()
        var examined = 0
        var skipped = 0
        for file in files {
            try Task.checkCancellation()
            guard extensions.contains(file.url.pathExtension.lowercased()) else { continue }
            examined += 1
            if examined.isMultiple(of: 8) { progress(examined) }
            guard let info = metadata(file.url), file.matches(info) else { skipped += 1; continue }
            guard seen.insert(Stamp(info)).inserted else { continue }
            guard let image = autoreleasepool(invoking: { Fingerprint(file) }) else { skipped += 1; continue }

            // Limit work in crowded buckets. A half-radius around one anchor keeps every pair close.
            let keys = (0..<4).map { band in
                (band << 16) | Int((image.hash >> (band * 16)) & 0xffff)
            }
            var match: Int?
            for key in keys {
                if let id = index[key]?.suffix(128).first(where: { anchors[$0].close(to: image, radius: 1) }) {
                    match = id
                    break
                }
            }
            if let match {
                groups[match].append(file)
            } else {
                for key in keys { index[key, default: []].append(groups.count) }
                anchors.append(image)
                groups.append([file])
            }
        }
        progress(examined)
        try Task.checkCancellation()
        var result: [[FileItem]] = []
        for group in groups where group.count > 1 {
            var current: [FileItem] = []
            for file in group {
                try Task.checkCancellation()
                if file.isCurrent() { current.append(file) } else { skipped += 1 }
            }
            if current.count > 1 { result.append(current.sorted { $0.size > $1.size }) }
        }
        return (result.sorted { $0[0].size > $1[0].size }, skipped)
    }
}
