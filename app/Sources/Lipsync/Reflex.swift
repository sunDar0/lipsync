import AppKit
import ScreenCaptureKit

/// 화면의 좁은 곳을 빠르게 지켜보다가 정해 둔 변화가 보이면 바로 입력을 보낸다.
/// 무엇을 보고 무엇을 누를지는 모델이 정한다. 여기서는 그것을 사람의 반사 신경만큼 빠르게 되풀이하고,
/// 그동안 무슨 일이 있었는지를 그림과 함께 사실대로 남길 뿐이다.
final class Reflex: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    enum Mode { case object, change, color }

    struct Rule {
        /// 지켜볼 곳. 모니터 안의 자리(포인트).
        var area: CGRect
        /// 1초마다 area 가 얼마나 옮겨지고 커지는지.
        var drift = CGRect.zero
        var mode = Mode.object
        /// color 일 때 찾을 색(파랑, 초록, 빨강).
        var color: (UInt8, UInt8, UInt8) = (0, 0, 0)
        var tolerance = 90
        var percent = 4.0
        var key: CGKeyCode?
        var flags: CGEventFlags = []
        /// 누를 자리. 화면 전체 좌표.
        var click: CGPoint?
        /// 정해 둔 자리가 아니라, 찾은 것이 있는 그 자리를 누른다.
        var aim = false
        var delay: TimeInterval = 0
        var cooldown: TimeInterval = 0.25
        /// change 일 때: 0이면 처음 모습과 견주고, 0보다 크면 이만큼 전의 모습과 견준다. 천천히 변하는 것은 지나치고 갑자기 변한 것만 잡는다.
        var window: TimeInterval = 0
        /// 키를 누르고 있을 시간. 0이면 눌렀다 바로 뗀다.
        var hold: TimeInterval = 0
        /// 누르지 않고 지켜보기만 하는 규칙인지.
        var watches: Bool { key == nil && click == nil && !aim }
    }

    /// 줄여 둔 화면 한 장.
    private struct Thumb {
        var t: Double
        var bytes: [UInt8]
    }

    private struct Event {
        var t: Double
        var rule: Int
        var area: CGRect
        var thumb: Thumb?
        /// 지켜만 보는 규칙일 때, 그보다 조금 더 전의 화면.
        var earlier: Thumb?
        /// 사용자가 직접 한 것이면 무엇을 했는지.
        var user: String?
    }

    let display: Display
    /// 모델이 쓰는 좌표 1이 몇 포인트인지. 기록 그림의 눈금을 모델의 좌표로 적는 데 쓴다.
    var unit: CGFloat = 1
    /// 찍는 범위. 모니터 안의 자리(포인트). 규칙의 자리는 모두 이 안에 있어야 한다.
    let view: CGRect
    private var rules: [Rule] = []
    private var still: (area: CGRect, after: TimeInterval)?
    /// 새 지시 없이 이만큼 지나면 스스로 멈춘다.
    private let idle: TimeInterval
    private let queue = DispatchQueue(label: "lipsync.reflex", qos: .userInteractive)
    private let hand = DispatchQueue(label: "lipsync.reflex.hand", qos: .userInteractive)
    private var stream: SCStream?
    /// 규칙을 마지막으로 정한 때. 기록의 시각은 여기서부터 잰다.
    private var began = Date()
    private var touched = Date()
    private var firstFrame: Date?
    private var baseline: [[UInt8]?] = []
    /// 규칙마다, 조금 전의 모습들.
    private var past: [[(t: Double, v: [UInt8])]] = []
    private var lastFire: [Date] = []
    private var fired: [[Double]] = []
    /// 이 규칙들을 건 뒤로 규칙마다 움직인 횟수. 기록을 새로 시작해도 이어 센다.
    private var totals: [Int] = []
    private var ruleSince = Date()
    private var downUntil: [Date?] = []
    private var lastStill: [UInt8] = []
    private var lastMotion = Date()
    private var frames = 0
    private var ending: String?
    private var events: [Event] = []
    private var ring: [Thumb] = []
    private var periodic: [Thumb] = []
    private var thumbSize = (w: 0, h: 0)
    /// 마지막으로 뽑은 점들의 가로·세로 수와 그 범위(모니터 안의 포인트).
    private var grid = (nx: 0, ny: 0, area: CGRect.zero)
    /// 사용자가 직접 누른 것: 언제, 무엇을, 얼마나 오래.
    private var userDid: [(t: Double, what: String, held: Double?)] = []
    private var userDown: [String: Int] = [:]

    init(display: Display, view: CGRect, idle: TimeInterval) {
        self.display = display
        self.view = view
        self.idle = idle
    }

    /// 끝났으면 그 까닭.
    var ended: String? { queue.sync { ending } }

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let target = content.displays.first(where: { $0.displayID == display.id }) else {
            throw Failure("모니터 \(display.number) 을(를) 찾지 못했습니다.")
        }
        guard view.width >= 4, view.height >= 4 else { throw Failure("지켜볼 곳이 화면 밖이거나 너무 작습니다.") }
        let me = content.applications.filter { $0.processID == getpid() }
        let config = SCStreamConfiguration()
        config.sourceRect = view
        config.width = Int(view.width)
        config.height = Int(view.height)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 3
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        let s = SCStream(filter: SCContentFilter(display: target, excludingApplications: me, exceptingWindows: []), configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }

    /// 규칙을 정하거나 바꾼다. 돌아가는 채로 바꿔도 지켜보는 것이 끊기지 않는다.
    func set(_ new: [Rule], still: (area: CGRect, after: TimeInterval)?) {
        queue.sync {
            releaseAll()
            rules = new
            self.still = still
            baseline = Array(repeating: nil, count: new.count)
            past = Array(repeating: [], count: new.count)
            lastFire = Array(repeating: .distantPast, count: new.count)
            fired = Array(repeating: [], count: new.count)
            totals = Array(repeating: 0, count: new.count)
            ruleSince = Date()
            downUntil = Array(repeating: nil, count: new.count)
            began = Date()
            touched = began
            lastMotion = began
            firstFrame = nil
            frames = 0
            events = []
            periodic = []
            lastStill = []
            userDid = []
            userDown = [:]
        }
    }

    /// 규칙은 그대로 두고 기록만 새로 시작한다.
    func again() {
        queue.sync {
            fired = Array(repeating: [], count: rules.count)
            began = Date()
            touched = began
            firstFrame = nil
            frames = 0
            events = []
            periodic = []
            userDid = []
            userDown = [:]
        }
    }

    var ruleCount: Int { queue.sync { rules.count } }

    /// 사용자가 직접 무엇을 눌렀거나 뗐다. 해 보이는 것을 지켜볼 때, 그 순간의 화면과 함께 남긴다.
    func user(_ what: String, down: Bool) {
        queue.async { [self] in
            guard ending == nil, let first = firstFrame else { return }
            let t = Date().timeIntervalSince(first)
            if down {
                guard userDown[what] == nil, userDid.count < 400 else { return }
                userDown[what] = userDid.count
                userDid.append((t, what, nil))
                events.append(Event(t: t, rule: -1, area: .null, thumb: ring.last, user: what))
                if events.count > 80 { events = events.enumerated().filter { $0.offset % 2 == 1 }.map(\.element) }
            } else if let i = userDown.removeValue(forKey: what), userDid.indices.contains(i) {
                userDid[i].held = t - userDid[i].t
            }
        }
    }

    /// 비서가 아직 지켜보고 있다고 알린다. 알리지 않은 채 오래 지나면 스스로 멈춘다.
    func touch() { queue.sync { touched = Date() } }

    func stop(_ why: String) async {
        queue.sync {
            if ending == nil { ending = why }
            releaseAll()
        }
        try? await stream?.stopCapture()
        stream = nil
    }

    /// 무슨 일이 있었는지. 모델이 다음에 값을 고칠 수 있게 사실만 적는다.
    func summary() -> String {
        queue.sync {
            let ran = Date().timeIntervalSince(firstFrame ?? began)
            var lines = [String(format: "%.1f초 동안 지켜봤다(화면 %d장, 초당 %.0f장).", ran, frames, Double(frames) / max(ran, 0.1))
                + (ending.map { " 끝난 까닭: \($0)" } ?? " 규칙은 지금도 돌아가고 있다.")]
            for (i, times) in fired.enumerated() {
                let shown = times.suffix(12).map { String(format: "%.1f", $0) }.joined(separator: ", ")
                let did = rules[i].watches ? "달라졌다" : rules[i].hold > 0 ? "눌러 잡았다" : "눌렀다"
                let c = rules[i].color
                let tint = rules[i].mode == .color ? String(format: " [찾는 색 #%02X%02X%02X]", c.2, c.1, c.0) : ""
                lines.append("규칙 \(i + 1)\(tint): \(times.count)번 \(did)" + (times.isEmpty ? "" : " (그때, 초: \(times.count > 12 ? "… " : "")\(shown))"))
            }
            // 규칙을 바꾸기 전과 견줄 수 있게, 같은 규칙으로 지금까지 얼마나 움직였는지도 적는다.
            let whole = Date().timeIntervalSince(ruleSince)
            if !rules.isEmpty, whole > ran + 2 {
                let per = totals.enumerated().map { String(format: "규칙 %d은 %d번(10초에 %.1f번)", $0.offset + 1, $0.element, Double($0.element) * 10 / whole) }.joined(separator: ", ")
                lines.append(String(format: "이 규칙들을 건 뒤 %.0f초 동안: %@", whole, per))
            }
            if rules.isEmpty { lines.append("규칙 없이 지켜보기만 했다. 기록 그림에 그동안 지나간 화면이 시간 차례로 있다.") }
            if !userDid.isEmpty {
                var by: [String: (n: Int, held: Double, k: Int)] = [:]
                for u in userDid { var b = by[u.what] ?? (0, 0, 0); b.n += 1; if let h = u.held { b.held += h; b.k += 1 }; by[u.what] = b }
                let each = by.sorted { $0.value.n > $1.value.n }.map { String(format: "%@ %d번(평균 %.2f초 누름)", $0.key, $0.value.n, $0.value.k > 0 ? $0.value.held / Double($0.value.k) : 0) }.joined(separator: ", ")
                lines.append("사용자가 직접 누른 것: " + each)
                let list = userDid.prefix(60).map { String(format: "%.1f %@%@", $0.t, $0.what, ($0.held ?? 0) >= 0.25 ? String(format: "(%.1f초)", $0.held!) : "") }.joined(separator: ", ")
                lines.append("누른 때(초): " + list + (userDid.count > 60 ? " …" : ""))
            }
            return lines.joined(separator: "\n")
        }
    }

    /// 그동안의 화면을 시간 차례로 모은 그림. 규칙이 움직인 순간과, 그 사이의 화면이 들어 있다.
    func film() -> CGImage? {
        let (cells, rects, source, names): ([(Thumb, String, CGRect?)], [CGRect], (w: Int, h: Int), [Bool]) = queue.sync {
            var picked: [(Thumb, String, CGRect?)] = []
            // 지켜만 보는 규칙이 달라진 때는 결과(부딪힘, 줄어듦)를 알려 주므로 먼저 넣는다.
            // 사용자가 직접 누른 순간은 무엇을 보고 눌렀는지를 보여 주므로 가장 먼저 넣는다.
            for e in Self.spread(events.filter { $0.thumb != nil && $0.user != nil }, 10) { picked.append((e.thumb!, String(format: "%.1f초 · 사용자가 %@ 누름", e.t, e.user!), nil)) }
            let seen = events.filter { $0.thumb != nil && rules.indices.contains($0.rule) && rules[$0.rule].watches }
            let acted = events.filter { $0.thumb != nil && rules.indices.contains($0.rule) && !rules[$0.rule].watches }
            // 누르는 규칙이 없으면 지켜본 것이 전부이니 더 많이 넣는다.
            for e in Self.spread(seen, acted.isEmpty ? 5 : 3) {
                if let b = e.earlier { picked.append((b, String(format: "%.1f초 · 규칙 %d 달라지기 %.1f초 전", b.t, e.rule + 1, e.t - b.t), e.area)) }
                picked.append((e.thumb!, String(format: "%.1f초 · 규칙 %d 달라지기 직전", e.thumb!.t, e.rule + 1), e.area))
            }
            for e in Self.spread(acted, picked.count >= 10 ? 0 : max(3, 9 - picked.count)) { picked.append((e.thumb!, String(format: "%.1f초 · 규칙 %d 누름", e.t, e.rule + 1), e.area)) }
            for p in Self.spread(periodic, 12 - picked.count) { picked.append((p, String(format: "%.1f초", p.t), nil)) }
            picked.sort { $0.0.t < $1.0.t }
            return (picked, rules.map(\.area), thumbSize, rules.map(\.watches))
        }
        guard !cells.isEmpty, source.w > 0 else { return nil }
        let columns = cells.count > 8 ? 3 : cells.count > 1 ? 2 : 1, rows = (cells.count + columns - 1) / columns
        // 칸마다 위에 설명 한 줄과 가로 눈금 한 줄을 둔다.
        let gap = 4, label = 34
        // 칸이 많으면 칸을 줄여 그림 전체의 크기를 지킨다.
        let size = (w: columns == 3 ? source.w * 2 / 3 : source.w, h: columns == 3 ? source.h * 2 / 3 : source.h)
        let width = columns * size.w + (columns - 1) * gap, height = rows * (size.h + label) + (rows - 1) * gap
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let kx = CGFloat(size.w) / view.width, ky = CGFloat(size.h) / view.height
        for (n, cell) in cells.enumerated() {
            let x = CGFloat((n % columns) * (size.w + gap))
            // 위에서 아래로 놓는다. 그리는 판은 아래가 0이다.
            let top = CGFloat((n / columns) * (size.h + label + gap))
            let y = CGFloat(height) - top - CGFloat(label + size.h)
            if let image = Self.image(cell.0.bytes, source.w, source.h) { ctx.draw(image, in: CGRect(x: x, y: y, width: CGFloat(size.w), height: CGFloat(size.h))) }
            func box(_ r: CGRect, _ color: CGColor, _ line: CGFloat) {
                ctx.setStrokeColor(color)
                ctx.setLineWidth(line)
                ctx.stroke(CGRect(x: x + (r.minX - view.minX) * kx, y: y + CGFloat(size.h) - (r.maxY - view.minY) * ky, width: r.width * kx, height: r.height * ky))
            }
            if let hit = cell.2 { box(hit, CGColor(red: 1, green: 0.9, blue: 0, alpha: 1), 2) }
            else { for (i, r) in rects.enumerated() { box(r, names[i] ? CGColor(red: 0.3, green: 0.9, blue: 1, alpha: 0.9) : CGColor(red: 1, green: 1, blue: 1, alpha: 0.8), 1) } }
            // 세로는 칸이 낮아 눈금을 그릴 자리가 없으니, 맨 위와 맨 아래의 좌표를 글로 적는다.
            let span = String(format: " · 세로 %.0f~%.0f", view.minY / unit, view.maxY / unit)
            let text = NSAttributedString(string: cell.1 + span, attributes: [.font: NSFont.boldSystemFont(ofSize: 13), .foregroundColor: NSColor.white])
            let line = CTLineCreateWithAttributedString(text)
            ctx.textPosition = CGPoint(x: x + 6, y: y + CGFloat(size.h) + 17)
            CTLineDraw(line, ctx)
            // 눈금: 모델이 쓰는 좌표 그대로다. 거리와 자리를 수치로 읽을 수 있다.
            let across = view.width / unit
            let step = [10, 20, 50, 100, 200, 500, 1000].first { CGFloat($0) / across * CGFloat(size.w) >= 56 } ?? 1000
            func mark(_ v: Int, _ at: CGPoint) {
                let t = CTLineCreateWithAttributedString(NSAttributedString(string: "\(v)", attributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor(white: 0.75, alpha: 1)]))
                ctx.textPosition = at
                CTLineDraw(t, ctx)
            }
            ctx.setStrokeColor(CGColor(gray: 0.75, alpha: 1))
            ctx.setLineWidth(1)
            var v = Int((view.minX / unit / CGFloat(step)).rounded(.up)) * step
            while CGFloat(v) * unit <= view.maxX {
                let px = x + (CGFloat(v) * unit - view.minX) * kx
                ctx.stroke(CGRect(x: px, y: y + CGFloat(size.h), width: 0, height: 4))
                if px + 24 < x + CGFloat(size.w) { mark(v, CGPoint(x: px + 2, y: y + CGFloat(size.h) + 4)) }
                v += step
            }
        }
        return ctx.makeImage()
    }

    private static func spread<T>(_ list: [T], _ n: Int) -> [T] {
        guard n > 0, !list.isEmpty else { return [] }
        if list.count <= n { return list }
        return (0..<n).map { list[$0 * (list.count - 1) / max(n - 1, 1)] }
    }

    private static func image(_ bytes: [UInt8], _ w: Int, _ h: Int) -> CGImage? {
        guard bytes.count == w * h * 4, let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        if ending == nil { ending = "화면 캡처가 멈춤: \(error.localizedDescription)" }
        releaseAll()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, ending == nil,
              let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = buffer.imageBuffer else { return }
        let now = Date()
        if firstFrame == nil { firstFrame = now; lastMotion = now }
        frames += 1
        let t = now.timeIntervalSince(firstFrame ?? now)
        if now.timeIntervalSince(touched) >= idle {
            ending = String(format: "새 지시 없이 %.0f초가 지남", idle)
            releaseAll()
            return
        }
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }

        // 줄인 화면을 조금씩 남겨 둔다. 무엇을 보고 눌렀는지, 누르지 않은 사이 무엇이 지나갔는지 보여 주는 데 쓴다.
        var current: Thumb?
        func thumb() -> Thumb? {
            if current == nil { current = shrink(pixels).map { Thumb(t: t, bytes: $0) } }
            return current
        }
        if ring.last.map({ t - $0.t >= 0.1 || t < $0.t }) ?? true, let s = thumb() {
            ring.append(s)
            if ring.count > 8 { ring.removeFirst() }
        }
        if periodic.last.map({ t - $0.t >= 1 }) ?? (t >= 0.3), let s = thumb() {
            periodic.append(s)
            // 길어지면 하나 걸러 하나씩 남겨 고르게 줄인다.
            if periodic.count > 24 { periodic = periodic.enumerated().filter { $0.offset % 2 == 1 }.map(\.element) }
        }

        for i in rules.indices {
            var r = rules[i]
            let area = Self.moved(r, by: now.timeIntervalSince(began))
            let now8 = samples(pixels, area)
            guard !now8.isEmpty else { continue }
            let share: Double
            switch r.mode {
            case .object: share = Self.offBackground(now8)
            case .color: share = Self.matching(now8, r.color, r.tolerance)
            case .change where r.window > 0:
                // 조금 전의 모습과 견준다. 그만큼 지난 것이 없으면 아직 견줄 수 없다.
                past[i].append((t, now8))
                while past[i].count > 2, t - past[i][1].t >= r.window { past[i].removeFirst() }
                guard let old = past[i].first, t - old.t >= r.window, old.v.count == now8.count else { continue }
                share = Self.differing(now8, old.v)
            case .change:
                guard let old = baseline[i], old.count == now8.count else {
                    baseline[i] = now8
                    continue
                }
                share = Self.differing(now8, old)
            }
            guard share >= r.percent, now.timeIntervalSince(lastFire[i]) >= r.cooldown else { continue }
            lastFire[i] = now
            // 찾은 것이 있는 자리를 누르는 규칙이면 그 한가운데를 구한다.
            if r.aim {
                guard let p = found(now8, r) else { continue }
                r.click = p
            }
            // 누르고 있는 동안 다시 보이면 새로 누르지 않고 더 오래 잡는다.
            if r.hold > 0, let until = downUntil[i], until > now {
                downUntil[i] = now.addingTimeInterval(r.delay + r.hold)
                continue
            }
            fired[i].append(t)
            totals[i] += 1
            // 지켜만 보는 규칙은 달라지기 조금 전의 화면들이 까닭을 보여 준다.
            if r.watches {
                events.append(Event(t: t, rule: i, area: area, thumb: ring.last { t - $0.t >= 0.1 } ?? ring.last, earlier: ring.last { t - $0.t >= 0.5 }))
            } else {
                events.append(Event(t: t, rule: i, area: area, thumb: thumb()))
            }
            // 길어지면 하나 걸러 하나씩 남겨, 처음부터 끝까지 고르게 남긴다.
            if events.count > 80 { events = events.enumerated().filter { $0.offset % 2 == 1 }.map(\.element) }
            if r.watches { continue }
            if r.hold > 0, r.key != nil {
                downUntil[i] = now.addingTimeInterval(r.delay + r.hold)
                hand.asyncAfter(deadline: .now() + r.delay) { [weak self] in self?.press(i, r) }
            } else {
                hand.asyncAfter(deadline: .now() + r.delay) { [weak self] in self?.tap(r) }
            }
        }

        if let still {
            let s = samples(pixels, still.area)
            if s.count != lastStill.count || Self.differing(s, lastStill) > 0.5 { lastMotion = now }
            lastStill = s
            if now.timeIntervalSince(lastMotion) >= still.after {
                ending = String(format: "지켜보던 곳이 %.1f초 동안 움직이지 않음", still.after)
                releaseAll()
            }
        }
    }

    private func key(_ r: Rule, down: Bool) {
        guard let key = r.key else { return }
        let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
        e?.flags = r.flags
        e?.setIntegerValueField(.eventSourceUserData, value: Hands.mark)
        e?.post(tap: .cghidEventTap)
    }

    private func tap(_ r: Rule) {
        guard queue.sync(execute: { ending == nil }) else { return }
        if r.key != nil {
            key(r, down: true)
            usleep(12_000)
            key(r, down: false)
        } else if let p = r.click {
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
                e?.setIntegerValueField(.eventSourceUserData, value: Hands.mark)
                e?.post(tap: .cghidEventTap)
                usleep(12_000)
            }
        }
    }

    /// 키를 누르고, 놓을 때가 되면 놓는다. 그사이 더 잡으라고 했으면 그때까지 기다린다.
    private func press(_ i: Int, _ r: Rule) {
        guard queue.sync(execute: { ending == nil && downUntil.indices.contains(i) && downUntil[i] != nil }) else { return }
        key(r, down: true)
        release(i, r)
    }

    private func release(_ i: Int, _ r: Rule) {
        let until: Date? = queue.sync { downUntil.indices.contains(i) ? downUntil[i] : nil }
        guard let until else { return }
        let left = until.timeIntervalSinceNow
        if left > 0.005 {
            hand.asyncAfter(deadline: .now() + left) { [weak self] in self?.release(i, r) }
            return
        }
        key(r, down: false)
        queue.sync { if downUntil.indices.contains(i), downUntil[i] == until { downUntil[i] = nil } }
    }

    /// 잡고 있던 키를 모두 놓는다. queue 안에서 부른다.
    private func releaseAll() {
        for i in downUntil.indices where downUntil[i] != nil {
            downUntil[i] = nil
            let r = rules[i]
            hand.async { [weak self] in self?.key(r, down: false) }
        }
    }

    private static func moved(_ r: Rule, by t: TimeInterval) -> CGRect {
        let k = CGFloat(t)
        return CGRect(x: r.area.minX + r.drift.minX * k, y: r.area.minY + r.drift.minY * k,
                      width: max(2, r.area.width + r.drift.width * k), height: max(2, r.area.height + r.drift.height * k))
    }

    /// 화면 전체를 줄인다. 가로 640까지.
    private func shrink(_ pixels: CVPixelBuffer) -> [UInt8]? {
        guard let base = CVPixelBufferGetBaseAddress(pixels)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels), row = CVPixelBufferGetBytesPerRow(pixels)
        guard width > 0, height > 0 else { return nil }
        let w = min(640, width), h = max(1, height * w / width)
        thumbSize = (w, h)
        var out = [UInt8](repeating: 0, count: w * h * 4)
        out.withUnsafeMutableBufferPointer { o in
            for j in 0..<h {
                let y = min(height - 1, j * height / h)
                for i in 0..<w {
                    let x = min(width - 1, i * width / w)
                    let p = base + y * row + x * 4, q = (j * w + i) * 4
                    o[q] = p[0]; o[q + 1] = p[1]; o[q + 2] = p[2]; o[q + 3] = 255
                }
            }
        }
        return out
    }

    /// 그 자리를 격자로 훑은 색. 점마다 파랑, 초록, 빨강.
    private func samples(_ pixels: CVPixelBuffer, _ area: CGRect) -> [UInt8] {
        guard let base = CVPixelBufferGetBaseAddress(pixels)?.assumingMemoryBound(to: UInt8.self) else { return [] }
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels), row = CVPixelBufferGetBytesPerRow(pixels)
        let kx = CGFloat(width) / view.width, ky = CGFloat(height) / view.height
        let a = CGRect(x: (area.minX - view.minX) * kx, y: (area.minY - view.minY) * ky, width: area.width * kx, height: area.height * ky)
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard a.width >= 1, a.height >= 1 else { return [] }
        let nx = min(40, max(1, Int(a.width))), ny = min(40, max(1, Int(a.height)))
        var out: [UInt8] = []
        out.reserveCapacity(nx * ny * 3)
        grid = (nx, ny, CGRect(x: a.minX / kx + view.minX, y: a.minY / ky + view.minY, width: a.width / kx, height: a.height / ky))
        for j in 0..<ny {
            let y = min(height - 1, Int(a.minY + a.height * (CGFloat(j) + 0.5) / CGFloat(ny)))
            for i in 0..<nx {
                let x = min(width - 1, Int(a.minX + a.width * (CGFloat(i) + 0.5) / CGFloat(nx)))
                let p = base + y * row + x * 4
                out.append(p[0]); out.append(p[1]); out.append(p[2])
            }
        }
        return out
    }

    private static func light(_ v: [UInt8], _ i: Int) -> Int { (Int(v[i]) + Int(v[i + 1]) * 2 + Int(v[i + 2])) / 4 }

    /// 가장 흔한 밝기(바탕)와 뚜렷이 다른 점의 비율(%). 화면이 통째로 밝아지거나 어두워져도 흔들리지 않는다.
    private static func offBackground(_ v: [UInt8]) -> Double {
        var bins = [Int](repeating: 0, count: 16)
        let n = v.count / 3
        for i in 0..<n { bins[light(v, i * 3) >> 4] += 1 }
        let mode = bins.indices.max { bins[$0] < bins[$1] } ?? 0
        let center = mode * 16 + 8
        var off = 0
        for i in 0..<n where abs(light(v, i * 3) - center) > 40 { off += 1 }
        return Double(off) * 100 / Double(max(n, 1))
    }

    /// 찾은 점들의 한가운데. 화면 전체 좌표. 색을 찾는 규칙은 그 색인 점, 나머지는 바탕과 다른 점.
    private func found(_ v: [UInt8], _ r: Rule) -> CGPoint? {
        let (nx, ny, area) = grid
        guard nx > 0, ny > 0, v.count == nx * ny * 3 else { return nil }
        var center = 0
        if r.mode != .color {
            var bins = [Int](repeating: 0, count: 16)
            for i in 0..<(nx * ny) { bins[Self.light(v, i * 3) >> 4] += 1 }
            center = (bins.indices.max { bins[$0] < bins[$1] } ?? 0) * 16 + 8
        }
        var sx = 0.0, sy = 0.0, n = 0.0
        for j in 0..<ny {
            for i in 0..<nx {
                let k = (j * nx + i) * 3
                let hit = r.mode == .color
                    ? abs(Int(v[k]) - Int(r.color.0)) + abs(Int(v[k + 1]) - Int(r.color.1)) + abs(Int(v[k + 2]) - Int(r.color.2)) <= r.tolerance
                    : abs(Self.light(v, k) - center) > 40
                if hit { sx += Double(i) + 0.5; sy += Double(j) + 0.5; n += 1 }
            }
        }
        guard n > 0 else { return nil }
        return CGPoint(x: display.bounds.minX + area.minX + area.width * sx / n / Double(nx),
                       y: display.bounds.minY + area.minY + area.height * sy / n / Double(ny))
    }

    /// 찾는 색과 가까운 점의 비율(%).
    private static func matching(_ v: [UInt8], _ c: (UInt8, UInt8, UInt8), _ tolerance: Int) -> Double {
        let n = v.count / 3
        var hit = 0
        for i in 0..<n {
            let d = abs(Int(v[i * 3]) - Int(c.0)) + abs(Int(v[i * 3 + 1]) - Int(c.1)) + abs(Int(v[i * 3 + 2]) - Int(c.2))
            if d <= tolerance { hit += 1 }
        }
        return Double(hit) * 100 / Double(max(n, 1))
    }

    private static func differing(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 100 }
        let n = a.count / 3
        var off = 0
        for i in 0..<n where abs(light(a, i * 3) - light(b, i * 3)) > 28 { off += 1 }
        return Double(off) * 100 / Double(max(n, 1))
    }
}
