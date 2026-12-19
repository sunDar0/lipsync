import ImageIO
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

/// 앱 아이콘의 입술 그림 그대로. open 이 0 이면 아이콘과 똑같이 살짝 벌린 모습이고, 커질수록 가운데가 더 벌어진다.
struct PhotoLips: View, Animatable {
    var open: CGFloat
    /// 꺼져 있으면 빛을 끄고 색을 뺀다.
    var lit = true
    /// 빛의 세기. 일하는 동안 숨 쉬듯 바뀐다.
    var glow: CGFloat = 1
    var animatableData: CGFloat {
        get { open }
        set { open = newValue }
    }

    static let pink = Color(red: 1.0, green: 0.30, blue: 0.70)
    /// 보랏빛이 퍼지는 넓이. 점검할 때는 LIPSYNC_GLOW 로 키워서 빛이 어디서 잘리는지 본다.
    /// 아래 그림자의 진하기. 점검할 때는 LIPSYNC_FLOAT 로 바꿔 본다.
    static let float = ProcessInfo.processInfo.environment["LIPSYNC_FLOAT"].flatMap(Double.init) ?? 0.32
    static let spread = ProcessInfo.processInfo.environment["LIPSYNC_GLOW"].flatMap(Double.init).map { CGFloat($0) } ?? 4.5
    /// 그림에서 두 입술이 맞닿는 골의 높이. 입꼬리부터 틈까지 이 높이로 이어진다.
    private static let seam: CGFloat = 281.0 / 574.0
    /// 그림의 세로 ÷ 가로.
    static let aspect: CGFloat = 574.0 / 1072.0
    private static let picture: CGImage? = {
        let name = "lips-bar.png"
        // 묶음 앱에서는 자료 폴더에서, 직접 돌릴 때는 소스 옆의 그림을 읽는다.
        let places = [Bundle.main.resourceURL?.appending(path: name), URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../icon/\(name)")]
        for case let url? in places {
            if let src = CGImageSourceCreateWithURL(url as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) { return img }
        }
        return nil
    }()

    /// 빛이 퍼질 자리. 그림판을 입술보다 이만큼 넓게 잡고 빛을 그 안에 그린다.
    /// 빛을 그림판 밖에 덧붙이면(.shadow) 움직이기 시작할 때 그림판 크기의 네모로 잘린다.
    static let margin: CGFloat = 18

    var body: some View {
        Canvas { whole, full in
            guard let cg = Self.picture else { return }
            let m = Self.margin
            let size = CGSize(width: full.width - m * 2, height: full.height - m * 2)
            let img = whole.resolve(Image(decorative: cg, scale: 1))
            let o = min(max(open, 0), 1)
            // 벌어질 자리를 위아래에 남기고 그린다.
            let h = size.width * Self.aspect
            let top = (size.height - h) * 0.80
            let box = CGRect(x: 0, y: top, width: size.width, height: h)
            let cut = top + h * Self.seam
            let strips = max(16, Int(size.width / 1.5))
            /// 휘어 그린 입술 한 장.
            func paint(_ base: GraphicsContext) {
                var ctx = base
                ctx.translateBy(x: m, y: m)
                for i in 0..<strips {
                    let x0 = size.width * CGFloat(i) / CGFloat(strips), x1 = size.width * CGFloat(i + 1) / CGFloat(strips)
                    // 입꼬리는 그대로 두고 가운데로 갈수록 많이 움직인다. 그림을 자르지 않고 휘는 셈이다.
                    let mid = (CGFloat(i) + 0.5) / CGFloat(strips)
                    let bend: CGFloat = pow(max(sin(CGFloat.pi * mid), 0), 1.6)
                    // 주로 윗입술이 올라간다. 아랫입술이 많이 내려가면 바로 밑 알약의 글자를 가린다.
                    for (dy, part) in [(-o * h * 0.24 * bend, CGRect(x: x0, y: -size.height, width: x1 - x0 + 0.6, height: cut + size.height)),
                                       (o * h * 0.08 * bend, CGRect(x: x0, y: cut, width: x1 - x0 + 0.6, height: size.height * 2))] {
                        var c = ctx
                        c.translateBy(x: 0, y: dy)
                        c.clip(to: Path(part))
                        c.draw(img, in: box)
                    }
                }
            }
            // 아래에 옅은 그림자를 깔아 화면에서 살짝 떠 보이게 한다. 빛과 섞이지 않게 따로 먼저 그린다.
            whole.drawLayer { under in
                under.addFilter(.shadow(color: .black.opacity(Self.float), radius: 4, x: 0, y: 5, options: .shadowOnly))
                under.drawLayer { paint($0) }
            }
            whole.drawLayer { lit in
                // 꺼져 있을 때도 옅은 빛을 남긴다. 빛이 아예 없으면 밋밋하다.
                lit.addFilter(.shadow(color: PhotoLips.pink.opacity(self.lit ? 0.75 * glow : 0), radius: 3))
                // 넓게 퍼뜨리면 납작한 입술 둘레에서 얼룩처럼 보인다. 입술 모양을 따라가도록 좁게 둔다.
                lit.addFilter(.shadow(color: Color(red: 0.55, green: 0.30, blue: 1.0).opacity(self.lit ? 0.42 * glow : 0.22), radius: Self.spread))
                // 띠마다 흐리게 하면 띠가 겹친 곳이 세로줄로 보인다. 다 그린 한 장을 통째로 흐리게 한다.
                if !self.lit { lit.opacity = 0.55 }
                lit.drawLayer { paint($0) }
            }
        }
        // 꺼져 있으면 색을 뺀다. 빛은 그림판 안에 있으므로 여기서 잘리지 않는다.
        .saturation(lit ? 1 : 0)
    }
}

/// 떠 있는 캐릭터의 입술. 듣는 중에는 목소리 크기에 맞춰, 답을 읽는 중에는 말하듯이 움직이고, 일하는 중에는 빛이 숨 쉬듯 바뀐다.
struct PhotoLipsView: View {
    @ObservedObject var wave: Wave
    let mode: PanelModel.Mode
    var width: CGFloat

    var body: some View {
        // 자리는 입술 크기만 차지하고, 그림판은 빛이 퍼질 만큼 넓게 그 위에 얹는다.
        Color.clear.frame(width: width, height: width * PhotoLips.aspect * 1.32).overlay {
        Group {
            switch mode {
            case .speaking:
                TimelineView(.animation) { c in PhotoLips(open: LipsView.talking(c.date.timeIntervalSinceReferenceDate)) }
            case .working:
                TimelineView(.animation(minimumInterval: 1 / 20)) { c in
                    PhotoLips(open: 0, glow: 0.55 + 0.45 * CGFloat(sin(c.date.timeIntervalSinceReferenceDate * 2.6)))
                }
            case .listening:
                let heard = LipsView.heard(wave)
                PhotoLips(open: heard).animation(.easeOut(duration: 0.09), value: heard)
            case .off:
                PhotoLips(open: 0, lit: false)
            }
        }
        .frame(width: width + PhotoLips.margin * 2, height: width * PhotoLips.aspect * 1.32 + PhotoLips.margin * 2)
        .allowsHitTesting(false)
        }
        .accessibilityHidden(true)
    }
}

/// 상태 바의 입술. 듣는 중에는 목소리 크기에 맞춰, 답을 읽는 중에는 말하듯이 움직이고, 일하는 중에는 선을 따라 빛이 돈다.
struct LipsView: View {
    @ObservedObject var wave: Wave
    let mode: PanelModel.Mode
    /// 옆의 키보드, 스피커 그림과 같은 크기.
    var width: CGFloat = 23

    /// 방금 들린 소리 크기만큼 벌린다. 목소리가 아닌 소리에는 조금만 움직인다.
    static func heard(_ wave: Wave) -> CGFloat {
        guard let b = wave.bars.last else { return 0 }
        return min(1, (b.voiced ? 1.25 : 0.35) * b.height)
    }
    private var heard: CGFloat { Self.heard(wave) }
    /// 소리 크기를 알 수 없는 읽기는 말하는 박자를 흉내 낸다.
    static func talking(_ t: TimeInterval) -> CGFloat {
        let syllable = abs(sin(t * 9.5)), phrase = 0.55 + 0.45 * sin(t * 2.3), pause = sin(t * 0.9) > -0.85 ? 1.0 : 0.0
        return CGFloat(min(1, syllable * phrase * pause * 0.9))
    }

    var body: some View {
        Group {
            switch mode {
            case .speaking:
                TimelineView(.animation) { c in LineLips(open: Self.talking(c.date.timeIntervalSinceReferenceDate)) }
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
