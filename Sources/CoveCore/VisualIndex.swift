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
        // The same representative may share all nine bands. Decode and compare it only once.
        var checked = Set<Data>()
        let decoder = JSONDecoder()
        for key in keys {
            try CarePacing.checkpoint()
            var examined = 0
            try db.rows("""
                SELECT anchors.id,visual.sample FROM anchors JOIN visual USING(path)
                WHERE band=\(key) ORDER BY anchors.path LIMIT 513
                """) { row in
                examined += 1
                if examined > 512 { limited = true; return false }
                guard let id = row.data(0), checked.insert(id).inserted else { return true }
                let other = try decoder.decode(Sample.self, from: row.data(1) ?? Data())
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

extension SimilarImages {
    public enum Confidence: String, Sendable {
        case exact = "Identical content and metadata"
        case strong = "Strong visual match"
        case possible = "Possible rotation, mirror or crop · inspect only"
    }

    // Compare quarter turns and modest centered crops. The low-resolution
    // comparison can only nominate a pair for inspection.
    static func transformed(_ a: Fingerprint, _ b: Fingerprint) -> Bool {
        for transform in 0..<8 {
            let turn = transform % 4
            guard abs(a.aspect - (turn.isMultiple(of: 2) ? b.aspect : -b.aspect)) < 0.06 else { continue }
            for crop in [0, 1, -1, 2, -2] {
                var error = 0
                let limit = 16 * 16 * 3 * 19 * 19
                let inset = abs(crop)
                for i in 0..<256 {
                    let x = i % 16, y = i / 16
                    let u = inset + (x * (16 - inset * 2) + 8) / 16
                    let v = inset + (y * (16 - inset * 2) + 8) / 16
                    let left = crop < 0 ? v * 16 + u : i
                    var (rx, ry) = crop > 0 ? (u,v) : (x,y)
                    for _ in 0..<turn { (rx,ry) = (15-ry,rx) }
                    if transform >= 4 { rx = 15 - rx }
                    for channel in 0..<3 {
                        let delta = Int(a.pixels[4*left+channel]) - Int(b.pixels[4*(ry*16+rx)+channel])
                        error += delta * delta
                    }
                    if error > limit { break }
                }
                if error <= limit { return true }
            }
        }
        return false
    }

    struct DeepCursor: Codable {
        var after = ""
        var comparisons = 0
        var reused: Int?
        var indexed: Bool?
    }

    // A transaction advances at most 256 comparisons or 32 files. A failed
    // transaction leaves the previous anchor cursor and decisions together.
    static func deepen(_ db: ReviewDatabase, cursor: inout DeepCursor, budget: Int) throws {
        guard (0...Int.max).contains(cursor.comparisons), (0...cursor.comparisons).contains(cursor.reused ?? 0)
        else { throw ReviewDatabase.Problem.storage }
        var remaining = min(256, budget)
        let decode = JSONDecoder()
        func fingerprint(_ row: ReviewDatabase.Record) throws -> Fingerprint {
            guard let data = row.data(1), let value = try decode.decode(Sample.self, from: data).fingerprint else {
                throw ReviewDatabase.Problem.storage
            }
            return value
        }
        // A transaction visits at most 256 anchors. Adjacent files often visit the same prefix.
        var decoded = [String: Fingerprint]()
        var batch = [(String, Fingerprint, Int)]()
        try db.rows("""
            SELECT entries.path,visual.sample,visual.screen FROM entries LEFT JOIN visual USING(path)
            WHERE seen=1 AND failed=0 AND digest IS NULL ORDER BY entries.path LIMIT \(min(32,budget))
            """) { file in
            batch.append((file.text(0), try fingerprint(file), file.integer(2)))
            return true
        }
        for (path, image, screen) in batch {
            try CarePacing.checkpoint()
            var group = path
            var more = false
            // Turning an image negates log aspect. A tolerance below 0.1 spans at most one neighboring band.
            let band = Int(min(100, abs(image.aspect)) * 10)
            let source = cursor.indexed == true ? "aspectBands" : "deepanchors"
            let filter = cursor.indexed == true ? "AND band=\(band)" : ""
            try db.rows("""
                SELECT path,sample FROM \(source) JOIN visual USING(path) WHERE path>? AND path<? AND \(source).screen=\(screen) \(filter)
                ORDER BY path LIMIT \(remaining+1)
                """, [.text(cursor.after), .text(path)]) { row in
                try CarePacing.checkpoint()
                if remaining == 0 { more = true; return false }
                remaining -= 1
                guard cursor.comparisons < Int.max else { throw ReviewDatabase.Problem.storage }
                cursor.comparisons += 1
                cursor.after = row.text(0)
                if decoded[cursor.after] != nil { cursor.reused = (cursor.reused ?? 0) + 1 }
                let candidate = try decoded[cursor.after] ?? fingerprint(row)
                decoded[cursor.after] = candidate
                if image.close(to: candidate, radius: 1) || transformed(image, candidate) {
                    group = cursor.after
                    return false
                }
                return true
            }
            if more { break }
            cursor.after = ""
            if group == path, cursor.indexed == true {
                try db.rows("INSERT INTO aspectBands VALUES(\(screen),\(band-1),?1),(\(screen),\(band),?1),(\(screen),\(band+1),?1)", [.text(path)])
            } else if group == path {
                try db.rows("INSERT INTO deepanchors VALUES(?,\(screen))", [.text(path)])
            }
            try db.rows("UPDATE entries SET digest=? WHERE path=?", [.blob(Data(group.utf8)), .text(path)])
            if remaining == 0 { break }
        }
    }
}
