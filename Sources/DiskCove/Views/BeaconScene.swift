import SwiftUI

/// The beam tracks the pointer. The illustration communicates no status on its own.
struct BeaconScene: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tilt: CGFloat = 0
    var scanning = false

    var body: some View {
        GeometryReader { geometry in
            TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !scanning || reduceMotion)) { time in
                let angle = scanning && !reduceMotion ? sin(time.date.timeIntervalSinceReferenceDate * 1.4) * 46 : tilt
                Canvas { context, size in
                    let scale = min(size.height / 220, size.width / 355)
                    context.translateBy(x: size.width - 378 * scale, y: (size.height - scale * 220) / 2)
                    context.scaleBy(x: scale, y: scale)
                    draw(in: context, tilt: angle)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                guard !reduceMotion && !scanning else { return }
                if case .active(let point) = phase {
                    tilt = 95 * (point.y / max(1, geometry.size.height) - 0.48)
                } else { withAnimation(.easeOut(duration: 0.25)) { tilt = 0 } }
            }
        }.clipped().accessibilityHidden(true)
    }

    private func draw(in c: GraphicsContext, tilt: CGFloat) {
        let mint = Color.lantern
        let mist = Color(red: 0.60, green: 0.80, blue: 0.86)
        let night = Color.ink
        func line(_ points: [(CGFloat, CGFloat)], _ color: Color, _ width: CGFloat = 1, fill: Color? = nil) {
            var path = Path()
            path.addLines(points.map { CGPoint(x: $0.0, y: $0.1) })
            if let fill {
                path.closeSubpath()
                c.fill(path, with: .color(fill))
            }
            c.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
        }
        func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: Color) {
            c.fill(Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: 1), with: .color(color))
        }
        for i in 0..<26 {
            let x = CGFloat((i * 137 + 35) % 355)
            let y = CGFloat((i * 31 + 18) % 111)
            if abs(x - 230) > 28 { rect(x, y, i % 4 == 0 ? 2 : 1, 1.5, mist.opacity(0.5)) }
        }
        for r in [74.0, 104, 138] {
            c.stroke(Path(ellipseIn: CGRect(x: 230-r, y: 65-r, width: 2*r, height: 2*r)),
                     with: .color(mist.opacity(0.12)), lineWidth: 0.7)
        }
        var beam = Path()
        beam.move(to: CGPoint(x: 230, y: 65))
        beam.addLine(to: CGPoint(x: -18, y: 10 + tilt))
        beam.addLine(to: CGPoint(x: -18, y: 104 + tilt))
        beam.closeSubpath()
        c.fill(beam, with: .linearGradient(Gradient(colors: [mint.opacity(0.72), mint.opacity(0)]),
                                            startPoint: CGPoint(x: 230, y: 65), endPoint: CGPoint(x: 0, y: 65)))
        line([(230,65),(399,35-tilt/2),(399,92-tilt/2)], .clear, fill: mint.opacity(0.09))
        line([(12,151),(55,145),(96,127),(108,129),(133,118),(173,137),(200,142),
              (304,134),(351,110),(376,117),(403,102),(403,158),(12,158)], .clear, fill: mist.opacity(0.12))
        for i in 0..<14 {
            let y = CGFloat(148+i*6)
            var path = Path()
            for j in 0...85 {
                let x = CGFloat(j*5)
                let h = y + sin(x/33 + CGFloat(i)/3) * CGFloat(i+1) * 0.47
                if j == 0 { path.move(to: CGPoint(x: x, y: h)) }
                else { path.addLine(to: CGPoint(x: x, y: h)) }
            }
            c.stroke(path, with: .color(mint.opacity(0.36)), lineWidth: 0.8)
        }
        line([(92,181),(137,159),(161,152),(179,130),(211,122),(248,127),(270,136),
              (291,137),(336,169),(389,188),(389,202),(319,184),(240,186),(208,173),(154,184)],
             mint.opacity(0.76), 1.1, fill: night)
        line([(99,179),(151,163),(177,157),(183,147),(196,140),(214,137),(233,144),(256,143),(276,151),(320,172)], mist.opacity(0.68))
        line([(149,183),(202,151),(225,158),(266,152),(309,181)], mist.opacity(0.55))
        line([(179,130),(188,138),(173,151),(153,154)], mist.opacity(0.5))
        line([(210,173),(233,162),(283,176),(308,177)], mint.opacity(0.45))
        for x in [291, 309, 321] {
            let h = CGFloat(x-290) * 0.6
            line([(CGFloat(x)-7,138+h),(CGFloat(x),110+h),(CGFloat(x)+7,138+h)], mint.opacity(0.62), fill: night)
        }
        let pearl = Color(red: 0.88, green: 1, blue: 0.96)
        line([(207,131),(217,77),(243,77),(252,131),(233,136)], pearl, 1, fill: pearl)
        line([(233,135),(233,78),(243,78),(252,131)], .clear, fill: Color(red: 0.34, green: 0.65, blue: 0.67))
        line([(214,96),(233,100),(246,96),(248,107),(233,111),(212,107)], .clear, fill: .action)
        rect(221, 84, 4, 8, night)
        rect(219, 117, 7, 16, night)
        rect(214, 54, 32, 22, night)
        rect(217, 57, 26, 16, mint)
        rect(222, 57, 1.5, 16, night)
        rect(236, 57, 1.5, 16, night)
        rect(226, 60, 7, 10, .white)
        rect(207, 75, 46, 4, mint)
        line([(208,75),(208,69),(251,69),(251,75)], pearl, 1)
        rect(229, 32, 2, 15, pearl)
        line([(210,54),(221,45),(230,41),(238,45),(250,54)], mint, 1, fill: .action)
        rect(209, 53, 42, 2, pearl)
        line([(105,103),(112,104),(116,108),(122,104),(128,104)], mist, 1.3)
        line([(136,89),(143,92),(151,89)], mist, 1.2)
    }
}
