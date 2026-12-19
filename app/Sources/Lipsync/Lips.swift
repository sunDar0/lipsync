import ImageIO
import SwiftUI

/// 앱 아이콘의 입술 그림 그대로. open 이 0 이면 아이콘과 똑같이 살짝 벌린 모습이고, 커질수록 가운데가 더 벌어진다.
struct Lips: View, Animatable {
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

    var body: some View {
        Canvas { ctx, size in
            guard let cg = Self.picture else { return }
            let img = ctx.resolve(Image(decorative: cg, scale: 1))
            let o = min(max(open, 0), 1)
            // 벌어질 자리를 위아래에 남기고 그린다.
            let h = size.width * Self.aspect
            let top = (size.height - h) * 0.38
            let box = CGRect(x: 0, y: top, width: size.width, height: h)
            let cut = top + h * Self.seam
            let strips = max(16, Int(size.width / 1.5))
            for i in 0..<strips {
                let x0 = size.width * CGFloat(i) / CGFloat(strips), x1 = size.width * CGFloat(i + 1) / CGFloat(strips)
                // 입꼬리는 그대로 두고 가운데로 갈수록 많이 움직인다. 그림을 자르지 않고 휘는 셈이다.
                let mid = (CGFloat(i) + 0.5) / CGFloat(strips)
                let bend: CGFloat = pow(max(sin(CGFloat.pi * mid), 0), 1.6)
                for (dy, part) in [(-o * h * 0.07 * bend, CGRect(x: x0, y: -size.height, width: x1 - x0 + 0.6, height: cut + size.height)),
                                   (o * h * 0.30 * bend, CGRect(x: x0, y: cut, width: x1 - x0 + 0.6, height: size.height * 2))] {
                    var c = ctx
                    c.translateBy(x: 0, y: dy)
                    c.clip(to: Path(part))
                    c.draw(img, in: box)
                }
            }
        }
        .saturation(lit ? 1 : 0)
        .opacity(lit ? 1 : 0.55)
        .shadow(color: Lips.pink.opacity(lit ? 0.75 * glow : 0), radius: 3)
        .shadow(color: Color(red: 0.55, green: 0.30, blue: 1.0).opacity(lit ? 0.45 * glow : 0), radius: 8)
    }
}

/// 상태 바의 입술. 듣는 중에는 목소리 크기에 맞춰, 답을 읽는 중에는 말하듯이 움직인다.
struct LipsView: View {
    @ObservedObject var wave: Wave
    let mode: PanelModel.Mode
    var width: CGFloat = 38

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
                TimelineView(.animation) { c in Lips(open: talking(c.date.timeIntervalSinceReferenceDate)) }
            case .working:
                TimelineView(.animation(minimumInterval: 1 / 20)) { c in
                    Lips(open: 0, glow: 0.55 + 0.45 * CGFloat(sin(c.date.timeIntervalSinceReferenceDate * 2.6)))
                }
            case .listening:
                Lips(open: heard).animation(.easeOut(duration: 0.09), value: heard)
            case .off:
                Lips(open: 0, lit: false)
            }
        }
        .frame(width: width, height: width * Lips.aspect * 1.32)
        .accessibilityHidden(true)
    }
}
