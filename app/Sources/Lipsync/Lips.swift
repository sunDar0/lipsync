import AppKit
import SwiftUI

/// 앱 아이콘의 입술에서 뽑은 선. 가로를 같은 간격으로 나눈 자리마다의 높이(그림 높이에 대한 비율)다.
enum LipsOutline {
    /// 그림의 세로 ÷ 가로.
    static let aspect: CGFloat = 574.0 / 1072.0
    static let top: [CGFloat] = [0.438, 0.423, 0.393, 0.370, 0.345, 0.320, 0.293, 0.265, 0.233, 0.202, 0.173, 0.144, 0.118, 0.093, 0.073, 0.053, 0.038, 0.023, 0.014, 0.008, 0.004, 0.003, 0.004, 0.009, 0.017, 0.029, 0.043, 0.056, 0.062, 0.060, 0.051, 0.038, 0.026, 0.016, 0.009, 0.005, 0.004, 0.006, 0.013, 0.023, 0.036, 0.052, 0.071, 0.093, 0.118, 0.144, 0.173, 0.202, 0.232, 0.262, 0.291, 0.319, 0.345, 0.371, 0.396, 0.425, 0.440]
    static let bottom: [CGFloat] = [0.510, 0.530, 0.572, 0.606, 0.639, 0.672, 0.706, 0.737, 0.768, 0.796, 0.822, 0.846, 0.865, 0.885, 0.900, 0.916, 0.929, 0.942, 0.952, 0.961, 0.969, 0.975, 0.981, 0.984, 0.988, 0.991, 0.994, 0.995, 0.996, 0.995, 0.994, 0.991, 0.988, 0.984, 0.979, 0.974, 0.968, 0.960, 0.951, 0.940, 0.929, 0.916, 0.900, 0.885, 0.865, 0.844, 0.820, 0.794, 0.765, 0.734, 0.703, 0.669, 0.637, 0.602, 0.568, 0.527, 0.506]
    /// 두 입술 사이 틈의 위아래. 틈이 없는 자리는 -1.
    static let gapTop: [CGFloat] = [-1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, 0.446, 0.438, 0.424, 0.410, 0.398, 0.389, 0.384, 0.381, 0.383, 0.387, 0.393, 0.399, 0.405, 0.409, 0.411, 0.411, 0.409, 0.405, 0.399, 0.394, 0.389, 0.387, 0.387, 0.390, 0.398, 0.409, 0.422, 0.436, 0.444, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1]
    static let gapBottom: [CGFloat] = [-1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, 0.484, 0.486, 0.490, 0.494, 0.499, 0.506, 0.514, 0.521, 0.529, 0.537, 0.546, 0.554, 0.562, 0.565, 0.568, 0.568, 0.565, 0.560, 0.553, 0.545, 0.536, 0.527, 0.518, 0.510, 0.502, 0.495, 0.490, 0.486, 0.484, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1]

    /// 바깥 선과 안쪽 선. open 이 0 이면 아이콘과 같은 모양이고, 커질수록 입꼬리는 그대로 둔 채 가운데가 벌어진다.
    static func paths(in box: CGRect, open: CGFloat) -> (outer: Path, inner: Path) {
        let o = min(max(open, 0), 1), n = top.count - 1
        func x(_ i: Int) -> CGFloat { box.minX + box.width * CGFloat(i) / CGFloat(n) }
        func bend(_ i: Int) -> CGFloat { pow(max(sin(CGFloat.pi * CGFloat(i) / CGFloat(n)), 0), 1.6) }
        func up(_ v: CGFloat, _ i: Int) -> CGPoint { .init(x: x(i), y: box.minY + (v - o * 0.07 * bend(i)) * box.height) }
        func down(_ v: CGFloat, _ i: Int) -> CGPoint { .init(x: x(i), y: box.minY + (v + o * 0.30 * bend(i)) * box.height) }
        var outer = Path()
        outer.addLines((0...n).map { up(top[$0], $0) } + (0...n).reversed().map { down(bottom[$0], $0) })
        outer.closeSubpath()

        let gap = (0...n).filter { gapTop[$0] >= 0 }
        guard let a = gap.first, let b = gap.last else { return (outer, Path()) }
        // 입꼬리에서 틈이 시작되는 곳까지는 두 입술이 맞닿은 한 줄이다.
        let left = CGPoint(x: x(0), y: box.minY + (top[0] + bottom[0]) / 2 * box.height)
        let right = CGPoint(x: x(n), y: box.minY + (top[n] + bottom[n]) / 2 * box.height)
        let from = CGPoint(x: x(a), y: box.minY + (gapTop[a] + gapBottom[a]) / 2 * box.height)
        let to = CGPoint(x: x(b), y: box.minY + (gapTop[b] + gapBottom[b]) / 2 * box.height)
        // 틈의 양 끝은 움직이지 않으니, 끝으로 갈수록 덜 벌어지게 해서 꺾이지 않게 한다.
        func ease(_ i: Int) -> CGFloat { pow(max(sin(CGFloat.pi * CGFloat(i - a) / CGFloat(b - a)), 0), 0.7) }
        func upIn(_ i: Int) -> CGPoint { .init(x: x(i), y: box.minY + (gapTop[i] - o * 0.07 * bend(i) * ease(i)) * box.height) }
        func downIn(_ i: Int) -> CGPoint { .init(x: x(i), y: box.minY + (gapBottom[i] + o * 0.30 * bend(i) * ease(i)) * box.height) }
        var inner = Path()
        inner.addLines([left, from] + (a + 1..<b).map(upIn) + [to, right])
        inner.addLines([from] + (a + 1..<b).map(downIn) + [to])
        return (outer, inner)
    }

    /// 메뉴 막대에 놓을 그림. 꺼져 있으면 빗금을 긋는다.
    static func menuImage(open: CGFloat, off: Bool) -> NSImage {
        let size = NSSize(width: 22, height: 16)
        let image = NSImage(size: size, flipped: true) { _ in
            let w: CGFloat = 20, h = w * aspect
            let box = CGRect(x: 1, y: (size.height - h) / 2 - open * 1.2, width: w, height: h)
            let p = paths(in: box, open: open)
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setStrokeColor(NSColor.black.cgColor)
            ctx.setLineJoin(.round)
            ctx.setLineCap(.round)
            ctx.setLineWidth(1.25)
            ctx.addPath(p.outer.cgPath)
            ctx.addPath(p.inner.cgPath)
            ctx.strokePath()
            if off {
                // 빗금 둘레를 지워 선이 겹쳐 보이지 않게 한다.
                ctx.setBlendMode(.clear)
                ctx.setLineWidth(3.6)
                ctx.move(to: .init(x: 4, y: 1.5)); ctx.addLine(to: .init(x: 18, y: 14.5)); ctx.strokePath()
                ctx.setBlendMode(.normal)
                ctx.setLineWidth(1.25)
                ctx.move(to: .init(x: 4, y: 1.5)); ctx.addLine(to: .init(x: 18, y: 14.5)); ctx.strokePath()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// 선으로 그린 입술. 글 없이 모양과 색으로 상태를 알린다.
struct LineLips: View, Animatable {
    var open: CGFloat
    /// 꺼져 있으면 회색 선에 빗금을 긋는다.
    var off = false
    /// 0...1 이면 그 자리에서 바깥 선을 따라 빛이 돈다(일하는 중). nil 이면 돌지 않는다.
    var orbit: CGFloat?
    var animatableData: CGFloat {
        get { open }
        set { open = newValue }
    }

    /// 아이콘의 색: 왼쪽은 다홍, 가운데는 분홍, 오른쪽은 보라.
    static let colors = [Color(red: 1.0, green: 0.48, blue: 0.42), Color(red: 1.0, green: 0.26, blue: 0.72), Color(red: 0.56, green: 0.36, blue: 1.0)]

    var body: some View {
        GeometryReader { g in
            let h = g.size.width * LipsOutline.aspect
            let box = CGRect(x: 1, y: (g.size.height - h) * 0.38, width: g.size.width - 2, height: h)
            let p = LipsOutline.paths(in: box, open: open)
            let line = StrokeStyle(lineWidth: max(1.4, g.size.width / 24), lineCap: .round, lineJoin: .round)
            let both = Path { $0.addPath(p.outer); $0.addPath(p.inner) }
            ZStack {
                if off {
                    both.stroke(Color.secondary, style: line)
                    let slash = Path { $0.move(to: .init(x: g.size.width * 0.20, y: g.size.height * 0.06)); $0.addLine(to: .init(x: g.size.width * 0.80, y: g.size.height * 0.94)) }
                    slash.stroke(style: StrokeStyle(lineWidth: line.lineWidth * 3, lineCap: .round)).blendMode(.destinationOut)
                    slash.stroke(Color.secondary, style: line)
                } else {
                    both.stroke(LinearGradient(colors: Self.colors, startPoint: .leading, endPoint: .trailing), style: line)
                        .shadow(color: Self.colors[1].opacity(0.7), radius: g.size.width / 16)
                    if let orbit {
                        // 한 바퀴의 끝에서 처음으로 넘어갈 때는 두 토막으로 잇는다.
                        let length: CGFloat = 0.16, end = orbit + length
                        Group {
                            p.outer.trimmedPath(from: orbit, to: min(end, 1)).stroke(.white, style: line)
                            if end > 1 { p.outer.trimmedPath(from: 0, to: end - 1).stroke(.white, style: line) }
                        }
                        .shadow(color: .white.opacity(0.9), radius: g.size.width / 14)
                    }
                }
            }
            .compositingGroup()
        }
    }
}

/// 상태 바의 입술. 듣는 중에는 목소리 크기에 맞춰, 답을 읽는 중에는 말하듯이 움직이고, 일하는 중에는 선을 따라 빛이 돈다.
struct LipsView: View {
    @ObservedObject var wave: Wave
    let mode: PanelModel.Mode
    /// 옆의 키보드, 스피커 그림과 같은 크기.
    var width: CGFloat = 23

    /// 방금 들린 소리 크기만큼 벌린다. 목소리가 아닌 소리에는 조금만 움직인다.
    private var heard: CGFloat {
        guard let b = wave.bars.last else { return 0 }
        return min(1, (b.voiced ? 1.25 : 0.35) * b.height)
    }
    /// 소리 크기를 알 수 없는 읽기는 말하는 박자를 흉내 낸다.
    private func talking(_ t: TimeInterval) -> CGFloat {
        let syllable = abs(sin(t * 9.5)), phrase = 0.55 + 0.45 * sin(t * 2.3), pause = sin(t * 0.9) > -0.85 ? 1.0 : 0.0
        return CGFloat(min(1, syllable * phrase * pause * 0.9))
    }

    var body: some View {
        Group {
            switch mode {
            case .speaking:
                TimelineView(.animation) { c in LineLips(open: talking(c.date.timeIntervalSinceReferenceDate)) }
            case .working:
                TimelineView(.animation) { c in
                    LineLips(open: 0, orbit: CGFloat((c.date.timeIntervalSinceReferenceDate / 1.6).truncatingRemainder(dividingBy: 1)))
                }
            case .listening:
                LineLips(open: heard).animation(.easeOut(duration: 0.09), value: heard)
            case .off:
                LineLips(open: 0, off: true)
            }
        }
        .frame(width: width, height: width * LipsOutline.aspect * 1.32)
        .accessibilityHidden(true)
    }
}
