import AppKit

func ink(_ rgb: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha)
}

func icon(_ pixels: Int) -> CGImage {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let c = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                      bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(pixels) / 1024
    c.scaleBy(x: scale, y: scale)

    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> CGPath {
        CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil)
    }
    func paint(_ path: CGPath, _ colors: [CGColor], across: Bool = false) {
        let b = path.boundingBoxOfPath
        c.saveGState()
        c.addPath(path)
        c.clip()
        let fill = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
        c.drawLinearGradient(fill, start: CGPoint(x: b.minX, y: b.maxY),
                             end: across ? CGPoint(x: b.maxX, y: b.maxY) : CGPoint(x: b.minX, y: b.minY),
                             options: [])
        c.restoreGState()
    }
    func polygon(_ points: [(CGFloat, CGFloat)]) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
        path.closeSubpath()
        return path
    }

    let tile = box(100, 100, 824, 824, 190)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -14 * scale), blur: 22 * scale, color: ink(0x061739, 0.32))
    c.addPath(tile)
    c.setFillColor(ink(0x2748BF))
    c.fillPath()
    c.restoreGState()
    c.addPath(tile)
    c.clip()
    paint(tile, [ink(0x64DFFF), ink(0x2175E7), ink(0x192DA0)])
    let beam = [ink(0xFFFADE, 0), ink(0xFFFADE, 0.88)]
    paint(polygon([(512, 652), (80, 764), (80, 520)]), beam, across: true)
    paint(polygon([(512, 652), (944, 764), (944, 520)]), beam.reversed(), across: true)

    c.saveGState()
    c.setShadow(offset: CGSize(width: 5 * scale, height: -12 * scale), blur: 25 * scale, color: ink(0x07175A, 0.35))
    c.beginTransparencyLayer(auxiliaryInfo: nil)
    let navy = [ink(0x1E519F), ink(0x092261)]
    let red = [ink(0xFF9271), ink(0xFF3849)]
    let pearl = [ink(0xE2F7FF), ink(0xFFFFFF), ink(0xB8DAFF)]
    paint(polygon([(365, 218), (425, 582), (599, 582), (659, 218)]), pearl, across: true)
    paint(box(483, 395, 58, 91, 28), navy)
    paint(box(410, 572, 204, 144, 15), navy)
    paint(box(441, 590, 142, 115, 8), [ink(0xFFE399), ink(0xFFFFFB), ink(0xFFCA54)])
    paint(box(368, 551, 288, 48, 18), red)
    paint(box(494, 780, 36, 61, 18), navy)
    paint(polygon([(374, 696), (512, 813), (650, 696)]), red)
    paint(box(366, 686, 292, 24, 12), [ink(0xFC4748), ink(0xDF2041)])
    c.endTransparencyLayer()
    c.restoreGState()

    func wave(_ y: CGFloat, _ lift: CGFloat, _ end: CGFloat) -> CGPath {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 90, y: y))
        p.addCurve(to: CGPoint(x: 934, y: end), control1: CGPoint(x: 360, y: y + lift),
                   control2: CGPoint(x: 627, y: end - lift))
        p.addLine(to: CGPoint(x: 934, y: 90))
        p.addLine(to: CGPoint(x: 90, y: 90))
        p.closeSubpath()
        return p
    }
    paint(wave(389, 124, 321), [ink(0xFFFFFF), ink(0xBCFBFF)])
    paint(wave(360, 115, 307), [ink(0x3EF1E1), ink(0x0079C6)])
    paint(wave(253, -132, 365), [ink(0x108CE1), ink(0x0F32A6)])
    c.addPath(tile)
    c.setLineWidth(12)
    c.setStrokeColor(ink(0xFFFFFF, 0.26))
    c.strokePath()
    return c.makeImage()!
}

precondition(CommandLine.arguments.count == 2, "Usage: swift draw-icon.swift DiskCove.iconset")
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
for size in [16, 32, 128, 256, 512] {
    for factor in 1...2 {
        let bitmap = NSBitmapImageRep(cgImage: icon(size * factor))
        let file = "icon_\(size)x\(size)\(factor == 2 ? "@2x" : "").png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(file))
    }
}
