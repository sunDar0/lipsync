import AppKit
import ScreenCaptureKit

/// 화면의 좁은 곳을 빠르게 지켜보다가 정해 둔 변화가 보이면 바로 입력을 보낸다.
/// 무엇을 보고 무엇을 누를지는 모델이 정한다. 여기서는 그것을 사람의 반사 신경만큼 빠르게 되풀이할 뿐이다.
final class Reflex: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct Rule {
        /// 지켜볼 곳. 모니터 안의 자리(포인트).
        var area: CGRect
        /// 1초마다 area 가 얼마나 옮겨지고 커지는지.
        var drift = CGRect.zero
        /// true: 바탕과 다른 것이 들어오면. false: 처음 모습과 달라지면.
        var object = true
        var percent = 4.0
        var key: CGKeyCode?
        var flags: CGEventFlags = []
        /// 누를 자리. 화면 전체 좌표.
        var click: CGPoint?
        var delay: TimeInterval = 0
        var cooldown: TimeInterval = 0.25
    }

    private let display: Display
    private var rules: [Rule]
    private let still: (area: CGRect, after: TimeInterval)?
    private let limit: TimeInterval
    private let queue = DispatchQueue(label: "moonwalk.reflex", qos: .userInteractive)
    private let hand = DispatchQueue(label: "moonwalk.reflex.hand", qos: .userInteractive)
    private var stream: SCStream?
    private var whole = CGRect.zero
    private var began = Date()
    private var firstFrame: Date?
    private var baseline: [[UInt8]?]
    private var lastFire: [Date]
    private var fired: [[Double]]
    private var lastStill: [UInt8] = []
    private var lastMotion = Date()
    private var frames = 0
    private var ending: String?

    init(display: Display, rules: [Rule], still: (area: CGRect, after: TimeInterval)?, limit: TimeInterval) {
        self.display = display
        self.rules = rules
        self.still = still
        self.limit = limit
        baseline = Array(repeating: nil, count: rules.count)
        lastFire = Array(repeating: .distantPast, count: rules.count)
        fired = Array(repeating: [], count: rules.count)
    }

    /// 끝났으면 그 까닭.
    var ended: String? { queue.sync { ending } }

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let target = content.displays.first(where: { $0.displayID == display.id }) else {
            throw Failure("모니터 \(display.number) 을(를) 찾지 못했습니다.")
        }
        let bounds = CGRect(origin: .zero, size: display.bounds.size)
        var all = still?.area ?? .null
        for r in rules { all = all.union(r.area).union(Self.moved(r, by: limit)) }
        whole = all.intersection(bounds).integral
        guard whole.width >= 4, whole.height >= 4 else { throw Failure("지켜볼 곳이 화면 밖이거나 너무 작습니다.") }
        let me = content.applications.filter { $0.processID == getpid() }
        let config = SCStreamConfiguration()
        config.sourceRect = whole
        config.width = Int(whole.width)
        config.height = Int(whole.height)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 3
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        let s = SCStream(filter: SCContentFilter(display: target, excludingApplications: me, exceptingWindows: []), configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        queue.sync { began = Date(); lastMotion = Date() }
        try await s.startCapture()
        stream = s
    }

    func stop(_ why: String) async {
        queue.sync { if ending == nil { ending = why } }
        try? await stream?.stopCapture()
        stream = nil
    }

    /// 무슨 일이 있었는지. 모델이 다음에 값을 고칠 수 있게 사실만 적는다.
    func summary() -> String {
        queue.sync {
            let ran = Date().timeIntervalSince(firstFrame ?? began)
            var lines = [String(format: "%.1f초 동안 지켜봤다(화면 %d장, 초당 %.0f장). 끝난 까닭: %@", ran, frames, Double(frames) / max(ran, 0.1), ending ?? "")]
            for (i, times) in fired.enumerated() {
                let shown = times.suffix(12).map { String(format: "%.1f", $0) }.joined(separator: ", ")
                lines.append("규칙 \(i + 1): \(times.count)번 눌렀다" + (times.isEmpty ? "" : " (누른 때, 초: \(times.count > 12 ? "… " : "")\(shown))"))
            }
            return lines.joined(separator: "\n")
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        if ending == nil { ending = "화면 캡처가 멈춤: \(error.localizedDescription)" }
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
        if t >= limit { ending = "정한 시간이 다 됨"; return }
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }

        for i in rules.indices {
            let r = rules[i]
            let now8 = samples(pixels, Self.moved(r, by: t))
            guard !now8.isEmpty else { continue }
            let share: Double
            if r.object {
                share = Self.offBackground(now8)
            } else if let old = baseline[i], old.count == now8.count {
                share = Self.differing(now8, old)
            } else {
                baseline[i] = now8
                continue
            }
            guard share >= r.percent, now.timeIntervalSince(lastFire[i]) >= r.cooldown else { continue }
            lastFire[i] = now
            fired[i].append(t)
            hand.asyncAfter(deadline: .now() + r.delay) { [weak self] in self?.send(r) }
        }

        if let still {
            let s = samples(pixels, still.area)
            if s.count != lastStill.count || Self.differing(s, lastStill) > 0.5 { lastMotion = now }
            lastStill = s
            if now.timeIntervalSince(lastMotion) >= still.after { ending = String(format: "지켜보던 곳이 %.1f초 동안 움직이지 않음", still.after) }
        }
    }

    private func send(_ r: Rule) {
        guard queue.sync(execute: { ending == nil }) else { return }
        if let key = r.key {
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
                e?.flags = r.flags
                e?.setIntegerValueField(.eventSourceUserData, value: Hands.mark)
                e?.post(tap: .cghidEventTap)
                usleep(12_000)
            }
        } else if let p = r.click {
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
                e?.setIntegerValueField(.eventSourceUserData, value: Hands.mark)
                e?.post(tap: .cghidEventTap)
                usleep(12_000)
            }
        }
    }

    private static func moved(_ r: Rule, by t: TimeInterval) -> CGRect {
        let k = CGFloat(t)
        return CGRect(x: r.area.minX + r.drift.minX * k, y: r.area.minY + r.drift.minY * k,
                      width: max(2, r.area.width + r.drift.width * k), height: max(2, r.area.height + r.drift.height * k))
    }

    /// 그 자리를 격자로 훑은 밝기.
    private func samples(_ pixels: CVPixelBuffer, _ area: CGRect) -> [UInt8] {
        guard let base = CVPixelBufferGetBaseAddress(pixels)?.assumingMemoryBound(to: UInt8.self) else { return [] }
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels), row = CVPixelBufferGetBytesPerRow(pixels)
        let kx = CGFloat(width) / whole.width, ky = CGFloat(height) / whole.height
        let a = CGRect(x: (area.minX - whole.minX) * kx, y: (area.minY - whole.minY) * ky, width: area.width * kx, height: area.height * ky)
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard a.width >= 1, a.height >= 1 else { return [] }
        let nx = min(40, max(1, Int(a.width))), ny = min(40, max(1, Int(a.height)))
        var out: [UInt8] = []
        out.reserveCapacity(nx * ny)
        for j in 0..<ny {
            let y = min(height - 1, Int(a.minY + a.height * (CGFloat(j) + 0.5) / CGFloat(ny)))
            for i in 0..<nx {
                let x = min(width - 1, Int(a.minX + a.width * (CGFloat(i) + 0.5) / CGFloat(nx)))
                let p = base + y * row + x * 4
                out.append(UInt8((Int(p[0]) + Int(p[1]) * 2 + Int(p[2])) / 4))
            }
        }
        return out
    }

    /// 가장 흔한 밝기(바탕)와 뚜렷이 다른 점의 비율(%). 화면이 통째로 밝아지거나 어두워져도 흔들리지 않는다.
    private static func offBackground(_ v: [UInt8]) -> Double {
        var bins = [Int](repeating: 0, count: 16)
        for x in v { bins[Int(x) >> 4] += 1 }
        let mode = bins.indices.max { bins[$0] < bins[$1] } ?? 0
        let center = mode * 16 + 8
        let off = v.reduce(0) { $0 + (abs(Int($1) - center) > 40 ? 1 : 0) }
        return Double(off) * 100 / Double(v.count)
    }

    private static func differing(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 100 }
        let off = zip(a, b).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 28 ? 1 : 0) }
        return Double(off) * 100 / Double(a.count)
    }
}
