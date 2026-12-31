import Foundation

extension SimilarImages {
    struct Sample: Codable {
        let pixels: Data
        let aspect: Double
        let hash: UInt64
        let screenshot: Bool

        var fingerprint: Fingerprint? { Fingerprint(pixels: pixels, aspect: aspect, hash: hash) }

        init?(_ file: FileItem) {
            guard let image = Fingerprint(file) else { return nil }
            pixels = Data(image.pixels)
            aspect = image.aspect
            hash = image.hash
            screenshot = SimilarImages.isScreenshot(file)
        }
    }

    // Nine disjoint bands guarantee a shared key for up to eight bit differences.
    // A key only nominates an anchor. Always check aspect and color as well.
    static func index(_ file: FileItem, db: ReviewDatabase, reuse: Bool) throws -> Data? {
        var sample: Sample?
        if reuse {
            try db.rows("SELECT sample FROM visual WHERE path=?", [.text(file.url.path)]) {
                sample = try JSONDecoder().decode(Sample.self, from: $0.data(0) ?? Data())
                return false
            }
        }
        guard let sample = sample ?? Sample(file), let image = sample.fingerprint else { return nil }
        let keys = (0..<9).map { band in
            let bits = Int((image.hash >> (7 * band)) & (band == 8 ? 255 : 127))
            return bits + 256 * band + (sample.screenshot ? 4096 : 0)
        }
        var match: Data?
        var limited = false
        for key in keys {
            try CarePacing.checkpoint()
            var examined = 0
            try db.rows("""
                SELECT anchors.id,visual.sample FROM anchors JOIN visual USING(path)
                WHERE band=\(key) ORDER BY anchors.path LIMIT 513
                """) { row in
                examined += 1
                if examined > 512 { limited = true; return false }
                let other = try JSONDecoder().decode(Sample.self, from: row.data(1) ?? Data())
                if let candidate = other.fingerprint, candidate.close(to: image, radius: 1) {
                    match = row.data(0)
                    return false
                }
                return true
            }
            if match != nil { break }
        }
        let path = ReviewDatabase.Value.text(file.url.path)
        try db.rows("INSERT OR REPLACE INTO visual VALUES(?,?,\(sample.screenshot ? 1 : 0),\(limited && match == nil ? 1 : 0))",
                    [path, .blob(try JSONEncoder().encode(sample))])
        if let match { return match }
        let id = Data(file.url.path.utf8)
        for key in keys {
            try db.rows("INSERT INTO anchors VALUES(\(key),?,?)", [path,.blob(id)])
        }
        return id
    }
}
