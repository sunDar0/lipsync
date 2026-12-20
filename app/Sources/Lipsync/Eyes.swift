import AppKit
import CoreImage
import ScreenCaptureKit

/// 연결된 모니터 하나. 번호는 왼쪽부터 매긴다.
struct Display: Equatable {
    /// 모델에 보내는 그림의 긴 변. 세로로 세운 모니터도 같은 크기로 맞춘다.
    static let imageSide: CGFloat = 1440

    let id: CGDirectDisplayID
    let number: Int
    let bounds: CGRect
    var isMain: Bool { id == CGMainDisplayID() }
    /// 그림의 픽셀 하나가 화면 몇 포인트인지.
    var pointsPerPixel: CGFloat { max(bounds.width, bounds.height) / Self.imageSide }

    static var all: [Display] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        return ids.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) }
            .sorted { ($0.1.minX, $0.1.minY) < ($1.1.minX, $1.1.minY) }
            .enumerated().map { Display(id: $1.0, number: $0 + 1, bounds: $1.1) }
    }
    static var main: Display { all.first(where: \.isMain) ?? Display(id: CGMainDisplayID(), number: 1, bounds: CGDisplayBounds(CGMainDisplayID())) }

    static func containing(_ p: CGPoint) -> Display? { all.first { $0.bounds.contains(p) } }
    /// 창이 가장 많이 걸쳐 있는 모니터.
    static func holding(_ r: CGRect) -> Display? {
        all.map { ($0, $0.bounds.intersection(r)) }.filter { !$0.1.isNull && !$0.1.isEmpty }
            .max { $0.1.width * $0.1.height < $1.1.width * $1.1.height }?.0
    }
}

/// 모니터마다 하나씩 눈을 둔다. 필요해진 모니터부터 켠다.
@MainActor
final class Eyes {
    struct Shot {
        let image: CGImage
        let display: Display
    }

    /// 사용자가 보지 말라고 한 것. 찍을 때부터 빼서, 그 창은 그림에 들어오지 않는다.
    struct Hidden: Equatable, Sendable {
        var bundles: Set<String> = []
        var windows: Set<CGWindowID> = []
    }

    private var lenses: [CGDirectDisplayID: Lens] = [:]
    private var current: Lens?
    private(set) var hidden = Hidden()

    func hide(_ h: Hidden) async {
        guard h != hidden else { return }
        hidden = h
        await stop()
    }

    func shot(_ display: Display, region: CGRect? = nil) async throws -> Shot {
        let l = lens(display)
        // 창 하나만 가릴 때는 뺄 창을 미리 정해 두므로, 그 뒤에 새로 뜬 창이 있으면 다시 정한다.
        if !hidden.windows.isEmpty, l.running, !Self.onScreen(hidden).isSubset(of: l.excluded) { await l.stop() }
        return Shot(image: try await l.picture(region: region), display: display)
    }

    /// 지금 화면에 있는 창 가운데 그림에서 빼야 하는 것.
    private static func onScreen(_ h: Hidden) -> Set<CGWindowID> {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        var known: [pid_t: Bool] = [:]
        return Set(list.compactMap { w in
            guard let id = w[kCGWindowNumber as String] as? CGWindowID, let pid = w[kCGWindowOwnerPID as String] as? pid_t else { return nil }
            if h.windows.contains(id) { return id }
            if known[pid] == nil {
                known[pid] = pid == getpid() || h.bundles.contains(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "")
            }
            return known[pid] == true ? id : nil
        })
    }

    /// 이 모니터의 이 창이 바뀌는지 지켜본다.
    func watch(_ window: CGRect?, on display: Display) {
        current = lens(display)
        current?.watch(window)
    }

    func settle(quiet: TimeInterval = 0.2, first: TimeInterval = 0.35, limit: TimeInterval = 1.5) async {
        await current?.settle(quiet: quiet, first: first, limit: limit)
    }

    func stop() async {
        let old = lenses.values
        lenses = [:]
        current = nil
        for l in old { await l.stop() }
    }

    func changed(_ d: Display, since: Date) -> Bool { lenses[d.id].map { $0.changed(since: since) } ?? true }

    private func lens(_ d: Display) -> Lens {
        if let l = lenses[d.id], l.display == d { return l }
        let l = Lens(d, hidden)
        lenses[d.id] = l
        return l
    }

    static func jpeg(_ image: CGImage) -> String? {
        NSBitmapImageRep(cgImage: image)
            .representation(using: .jpeg, properties: [.compressionFactor: 0.7])?
            .base64EncodedString()
    }
}

/// 모니터 하나를 계속 지켜보며 최신 장면을 들고 있는다. 화면이 바뀔 때만 새 장면이 온다.
final class Lens: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let display: Display
    let hidden: Eyes.Hidden
    /// 창을 하나씩 골라 뺐을 때, 뺀 창들.
    private(set) var excluded: Set<CGWindowID> = []
    init(_ display: Display, _ hidden: Eyes.Hidden = .init()) {
        self.display = display
        self.hidden = hidden
    }

    private let queue = DispatchQueue(label: "lipsync.eyes")
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var stream: SCStream?
    private var latest: CVPixelBuffer?
    private var lastChange = Date.distantPast
    private var watched: CGRect?
    private var seen: [UInt8] = []
    private(set) var running = false

    func start() async throws {
        guard !running else { return }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let target = content.displays.first(where: { $0.displayID == display.id }) else {
            throw Failure("모니터 \(display.number) 을(를) 찾지 못했습니다.")
        }
        let out = content.applications.filter { $0.processID == getpid() || hidden.bundles.contains($0.bundleIdentifier) }
        let filter: SCContentFilter
        if hidden.windows.isEmpty {
            filter = SCContentFilter(display: target, excludingApplications: out, exceptingWindows: [])
            excluded = []
        } else {
            let pids = Set(out.map(\.processID))
            let gone = content.windows.filter { w in hidden.windows.contains(w.windowID) || w.owningApplication.map { pids.contains($0.processID) } == true }
            filter = SCContentFilter(display: target, excludingWindows: gone)
            excluded = Set(gone.map(\.windowID))
        }
        let config = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        config.width = Int(CGFloat(target.width) * scale)
        config.height = Int(CGFloat(target.height) * scale)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        config.queueDepth = 4
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        running = true
    }

    func changed(since: Date) -> Bool { queue.sync { lastChange > since } }

    func stop() async {
        running = false
        try? await stream?.stopCapture()
        stream = nil
        queue.sync { latest = nil }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("화면 캡처가 멈춤: \(error.localizedDescription)")
        running = false
        self.stream = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = buffer.imageBuffer else { return }
        latest = pixels
        // 회전 표시나 깜박이는 커서 같은 작은 움직임은 화면이 바뀐 것으로 치지 않는다.
        let now = samples(pixels)
        let moved = zip(now, seen).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 12 ? 1 : 0) }
        if now.count != seen.count || moved * 100 > now.count { lastChange = Date() }
        seen = now
    }

    /// 현재 화면. region 은 전체 화면 이미지의 픽셀 기준이며, 주면 그 부분을 원본 해상도로 자른다.
    func picture(region: CGRect?) async throws -> CGImage {
        if !running { try await start() }
        let deadline = Date().addingTimeInterval(2)
        while queue.sync(execute: { latest == nil }) {
            guard Date() < deadline else { throw Failure("화면을 받지 못했습니다. 화면 및 시스템 오디오 녹음 권한을 확인해 주세요.", fix: .screen) }
            try await Task.sleep(for: .milliseconds(30))
        }
        return try queue.sync {
            guard let latest else { throw Failure("화면이 없습니다.") }
            var picture = CIImage(cvPixelBuffer: latest)
            let full = picture.extent
            let toSource = max(full.width, full.height) / Display.imageSide
            if let region {
                let r = CGRect(x: region.minX * toSource, y: full.height - region.maxY * toSource,
                               width: region.width * toSource, height: region.height * toSource)
                    .intersection(full)
                guard r.width > 8, r.height > 8 else { throw Failure("region 이 화면 밖이거나 너무 작습니다.") }
                picture = picture.cropped(to: r).transformed(by: .init(translationX: -r.minX, y: -r.minY))
            }
            let shrink = min(1, Display.imageSide / max(picture.extent.width, picture.extent.height))
            let out = picture.transformed(by: .init(scaleX: shrink, y: shrink), highQualityDownsample: true)
            guard let image = context.createCGImage(out, from: out.extent.integral) else {
                throw Failure("화면 이미지를 만들지 못했습니다.")
            }
            return image
        }
    }

    /// 지켜보는 영역을 격자로 훑은 녹색 값.
    private func samples(_ pixels: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels)?.assumingMemoryBound(to: UInt8.self) else { return [] }
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        let row = CVPixelBufferGetBytesPerRow(pixels)
        let scale = CGFloat(width) / display.bounds.width
        let whole = CGRect(x: 0, y: 0, width: width, height: height)
        let area = (watched?.applying(.init(scaleX: scale, y: scale)) ?? whole).intersection(whole)
        guard area.width > 1, area.height > 1 else { return [] }
        let side = 64
        var out: [UInt8] = []
        out.reserveCapacity(side * side)
        for j in 0..<side {
            let y = min(height - 1, Int(area.minY + area.height * (CGFloat(j) + 0.5) / CGFloat(side)))
            for i in 0..<side {
                let x = min(width - 1, Int(area.minX + area.width * (CGFloat(i) + 0.5) / CGFloat(side)))
                out.append(base[y * row + x * 4 + 1])
            }
        }
        return out
    }

    /// 앞쪽 창만 지켜본다. 뒤에서 계속 움직이는 다른 창 때문에 기다리지 않는다.
    func watch(_ window: CGRect?) {
        let d = display.bounds
        let area = window?.offsetBy(dx: -d.minX, dy: -d.minY)
        queue.sync {
            guard area != watched else { return }
            watched = area
            // 비교 기준만 새 영역으로 바꾼다. 영역이 바뀐 것은 화면 변화가 아니다.
            if let latest { seen = samples(latest) }
        }
    }

    /// 화면이 잠잠해질 때까지 기다린다. 계속 움직이는 화면이면 limit 에서 끝낸다.
    func settle(quiet: TimeInterval, first: TimeInterval, limit: TimeInterval) async {
        let begin = Date()
        while Date().timeIntervalSince(begin) < limit {
            try? await Task.sleep(for: .milliseconds(30))
            let changed = queue.sync { lastChange }
            if changed < begin {
                if Date().timeIntervalSince(begin) > first { return }
            } else if Date().timeIntervalSince(changed) > quiet {
                return
            }
        }
    }

    /// 두 장면에서 한 점 둘레가 얼마나 다른지 (0~255).
    static func difference(_ a: CGImage, _ b: CGImage, around p: CGPoint, radius: CGFloat = 20) -> Double {
        let area = CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2)
        guard let x = gray(a, area), let y = gray(b, area), x.count == y.count else { return 255 }
        return zip(x, y).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(x.count)
    }

    /// 앞 장면의 한 점 둘레에 있던 것이 뒤 장면의 어디로 갔는지 찾는다. 움직이는 것을 누를 때 쓴다.
    /// off 는 찾은 자리가 앞 장면의 모습과 얼마나 다른지(0~255), rest 는 다른 자리들의 평균 다름,
    /// detail 은 찾는 그림 안의 밝기가 얼마나 고르지 않은지다. 밋밋한 그림은 어디에나 맞으므로 믿지 않는다.
    static func follow(_ old: CGImage, _ now: CGImage, from p: CGPoint, within: CGRect, half: CGFloat = 16) -> (point: CGPoint, off: Double, rest: Double, detail: Double)? {
        let whole = CGRect(x: 0, y: 0, width: now.width, height: now.height)
        let area = within.intersection(whole).integral
        let patch = CGRect(x: p.x - half, y: p.y - half, width: half * 2, height: half * 2)
        guard patch.intersection(CGRect(x: 0, y: 0, width: old.width, height: old.height)) == patch,
              area.width > patch.width * 2, area.height > patch.height * 2 else { return nil }
        // 반으로 줄여서 견준다. 빠르고, 깃털 같은 잔 움직임에 덜 흔들린다.
        let (tw, th) = (Int(patch.width / 2), Int(patch.height / 2))
        let (aw, ah) = (Int(area.width / 2), Int(area.height / 2))
        guard let t = map(old, patch, tw, th), let a = map(now, area, aw, ah) else { return nil }
        var best = Int.max, at = (0, 0), sum = 0, count = 0
        t.withUnsafeBufferPointer { t in
            a.withUnsafeBufferPointer { a in
                for y in 0...(ah - th) {
                    for x in 0...(aw - tw) {
                        var d = 0
                        for j in 0..<th {
                            let row = (y + j) * aw + x, mine = j * tw
                            for i in 0..<tw { d += abs(Int(a[row + i]) - Int(t[mine + i])) }
                            if d >= best, (x + y) % 7 != 0 { break }
                        }
                        if d < best { best = d; at = (x, y) }
                        if (x + y) % 7 == 0 { sum += d; count += 1 }
                    }
                }
            }
        }
        guard best < Int.max, count > 0 else { return nil }
        let n = Double(tw * th)
        let mean = t.reduce(0) { $0 + Int($1) } / t.count
        let detail = Double(t.reduce(0) { $0 + abs(Int($1) - mean) }) / n
        return (CGPoint(x: area.minX + CGFloat(at.0 * 2) + half, y: area.minY + CGFloat(at.1 * 2) + half), Double(best) / n, Double(sum) / Double(count) / n, detail)
    }

    /// 찾은 것이 같은 것이라고 믿을 만한가. 그림 안의 무늬에 견주어 충분히 닮았고, 다른 자리들보다 뚜렷이 나아야 한다.
    static func trusts(_ hit: (point: CGPoint, off: Double, rest: Double, detail: Double)) -> Bool {
        hit.detail >= 8 && hit.off <= hit.detail * 0.45 && hit.off <= hit.rest * 0.4
    }

    private static func map(_ image: CGImage, _ area: CGRect, _ w: Int, _ h: Int) -> [UInt8]? {
        guard w > 0, h > 0, let part = image.cropping(to: area) else { return nil }
        var bytes = [UInt8](repeating: 0, count: w * h)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let c = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            c.interpolationQuality = .low
            c.draw(part, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? bytes : nil
    }

    private static func gray(_ image: CGImage, _ area: CGRect) -> [UInt8]? {
        guard let part = image.cropping(to: area) else { return nil }
        let side = 20
        var bytes = [UInt8](repeating: 0, count: side * side)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let c = CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                    bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                    bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            c.draw(part, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return ok ? bytes : nil
    }
}

struct Failure: LocalizedError {
    let message: String
    /// 이 권한을 켜면 풀리는 문제일 때. 알릴 때 그 설정을 여는 단추를 함께 보여 준다.
    var fix: OnboardingModel.Permission?
    init(_ message: String, fix: OnboardingModel.Permission? = nil) { self.message = message; self.fix = fix }
    var errorDescription: String? { message }
}
