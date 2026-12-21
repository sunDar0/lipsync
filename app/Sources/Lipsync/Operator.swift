import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers
import Vision

/// 모델이 보낸 단계를 실제 조작으로 바꾼다. 누르기 직전에 대상이 그대로인지 다시 확인한다.
@MainActor
final class Operator {
    let eyes = Eyes()
    let hands = Hands()
    let elements = Elements()
    /// 승인 창을 띄우고 답을 기다린다.
    /// 승인을 받는다. 둘째 값은 사용자가 바로 이 일을 시켰다고 비서가 알린 것인지: 승인 창에서 어느 단추를 앞세울지에 쓴다.
    var approve: (String, Bool) async -> Bool = { _, _ in false }
    /// 이번 조작 묶음에서 비서가 되돌릴 수 없다고 적은 일을 사용자가 직접 시켰는지.
    private var askedByUser = false
    /// 우리 상태 바가 그 점을 가리면 비켜 준다.
    var clearWay: (CGPoint) -> Void = { _ in }
    /// 점검 실행에서 단계별 시간을 남긴다.
    var trace: (String) -> Void = { _ in }
    var onPoint: (CGPoint) -> Void = { _ in }
    /// 그 자리 옆에 글을 띄운다.
    var onNote: (CGPoint, String) -> Void = { _, _ in }
    var onStep: (String) -> Void = { _ in }
    /// 지금 보고 있는 모니터가 정해졌다.
    var onView: (Display) -> Void = { _ in }
    /// 사용자가 새로 말하면 올라간다. 묶음 실행을 다음 단계 전에 끊는다.
    var voiceCount = 0 { didSet { heardAt = Date() } }
    /// 사용자가 마지막으로 말한 때. 그 뒤에 손을 댔는지 가리는 데 쓴다.
    private var heardAt = Date.distantPast
    /// 점검용: 실제 입력은 하지 않고 검사까지만 한다.
    var dryRun = false

    private var scene = Elements.Scene()
    private var shot: Eyes.Shot?
    private var lastApp: NSRunningApplication?
    private var touched: Display?
    /// 이번 조작 묶음을 사용자가 이미 승인했는지. 한 묶음에 두 번 묻지 않는다.
    private var cleared = false
    /// 이번 묶음에서 사용자가 승인한 것. 결과에 적어 두뇌가 밖으로 나간 것으로 남기게 한다.
    private var approved: [String] = []
    /// 방금 사용자가 승인한, 비서가 스스로 알린 일. 같은 일의 확인 단계에서 다시 묻지 않는 데 쓴다.
    private var lastApproval: (what: String, at: Date)?
    /// 비서가 마지막으로 조작한 창.
    private var myWindow: Int?
    /// 비서가 마지막으로 화면을 조작한 때.
    private(set) var actedAt = Date.distantPast

    struct Report {
        var text: String
        var image: String?
        /// 그동안의 일을 시간 차례로 모은 그림. 있으면 image 뒤에 함께 보낸다.
        var film: String?
        var failed = false
        /// 조작이 끝났을 때 앞에 있던 앱, 창, 문서. 작업 기록에 남긴다.
        var place: [String: String]?
    }

    private var seenAt = Date.distantPast
    private var seenApp: pid_t?
    private var actVoice = 0
    /// 게임처럼 버튼 정보가 없는 창에서 그림으로 읽은 글자. 자리는 전체 그림의 픽셀 기준.
    private var written: [(text: String, box: CGRect)] = []
    private var canvas = false
    /// 모델에 보낸 그림이 모니터 전체가 아니라 앞 창만 크게 본 것일 때, 그 창의 자리(모니터 그림의 픽셀)와 확대 배율.
    /// 모델이 주고받는 좌표는 보낸 그림 기준이고, 안에서는 모두 모니터 그림 기준으로 다룬다.
    private var zoom: (origin: CGPoint, scale: CGFloat, size: CGSize)?
    /// 그때 모델에 보낸 크게 본 그림. 움직이는 것을 다시 찾을 때 견준다.
    private var near: CGImage?

    /// 모델이 보낸 좌표를 모니터 그림 기준으로 바꾼다. drift 는 움직임의 크기라 자리는 옮기지 않는다.
    private func plain(_ v: Any, key: String = "") -> Any {
        guard let z = zoom else { return v }
        if let list = v as? [Any] { return list.map { plain($0, key: key) } }
        guard var d = v as? [String: Any] else { return v }
        for (k, inner) in d where inner is [String: Any] || inner is [Any] { d[k] = plain(inner, key: k) }
        let moves = key != "drift"
        func turn(_ a: String, _ origin: CGFloat) { if let n = number(d[a]) { d[a] = NSNumber(value: Double((moves ? origin : 0) + n / z.scale)) } }
        if number(d["x"]) != nil, number(d["y"]) != nil {
            turn("x", z.origin.x); turn("y", z.origin.y)
            for a in ["width", "height"] { if let n = number(d[a]) { d[a] = NSNumber(value: Double(n / z.scale)) } }
        }
        turn("to_x", z.origin.x); turn("to_y", z.origin.y)
        return d
    }
    /// 모니터 그림의 좌표를 모델에 보낸 그림의 좌표로 바꾼다.
    private func shown(_ x: CGFloat, _ y: CGFloat) -> (Int, Int) {
        guard let z = zoom else { return (Int(x), Int(y)) }
        return (Int((x - z.origin.x) * z.scale), Int((y - z.origin.y) * z.scale))
    }
    private var heldFrom = Date.distantPast
    private var heldUntil = Date.distantPast
    private var ahead: (at: Date, work: Task<(image: String?, text: String), Error>)?

    private var front: NSRunningApplication? {
        if let a = NSWorkspace.shared.frontmostApplication, a.processIdentifier != getpid() { lastApp = a }
        return lastApp
    }

    private struct Window {
        let id: Int
        let pid: pid_t
        let app: String
        let title: String
        let frame: CGRect
        /// 사용자가 보지 말라고 한 창. 제목도 알리지 않는다.
        var hidden = false
    }

    // MARK: - 가려 둔 창

    private static let veilFile = URL(filePath: ProcessInfo.processInfo.environment["LIPSYNC_GUIDES"] ?? Brain.guides.path).appending(path: "hidden.json")
    /// 통째로 가린 프로그램. 묶음 이름 → 보여 줄 이름. 다시 켜도 남는다.
    private var veiledApps: [String: String] = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: Operator.veilFile))) ?? [:]
    /// 하나만 가린 창. 창 번호 → 프로그램 이름. 그 창이 닫히면 끝난다.
    private var veiledWindows: [Int: String] = [:]
    private var veilSynced = false

    private func syncVeil() async {
        veilSynced = true
        await eyes.hide(.init(bundles: Set(veiledApps.keys), windows: Set(veiledWindows.keys.map { CGWindowID($0) })))
    }

    private var veilText: String {
        let alive = Set(windows().map(\.id))
        veiledWindows = veiledWindows.filter { alive.contains($0.key) }
        let all = veiledApps.values.sorted().map { "\($0) 전체" } + veiledWindows.values.sorted().map { "\($0) 의 창 하나" }
        return all.isEmpty ? "지금 가려 둔 것은 없다." : "지금 가려 둔 것: " + all.joined(separator: ", ")
    }

    /// 화면을 가로 240 칸의 흑백으로 줄인 것. 줄은 위에서 아래로 놓인다.
    private struct Gray {
        static let w = 240
        let display: Display
        let h: Int
        let cells: [UInt8]
    }
    /// 일을 시작할 때의 화면. 끝났을 때와 견주어 어디가 바뀌었는지(결과물이 어디인지) 안다.
    private var began: Gray?

    private func gray(_ display: Display) async -> Gray? {
        guard let image = try? await eyes.shot(display).image else { return nil }
        let w = Gray.w, h = max(1, Int(CGFloat(w) * display.bounds.height / display.bounds.width))
        var raw = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &raw, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        // 비트맵의 첫 줄이 화면의 맨 위가 되도록 맞춘다. 줄 순서는 한 줄을 칠해 보아 확인한다.
        var probe = [UInt8](repeating: 0, count: w * 2)
        if let c = CGContext(data: &probe, width: w, height: 2, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                             bitmapInfo: CGImageAlphaInfo.none.rawValue) {
            c.setFillColor(gray: 1, alpha: 1)
            c.fill(CGRect(x: 0, y: 1, width: w, height: 1))
            // 위쪽 줄(y = 1)을 칠했는데 배열의 뒤쪽이 밝으면 배열은 아래에서 위로 놓인 것이다.
            if probe[0] == 0 { raw = stride(from: h - 1, through: 0, by: -1).flatMap { raw[$0 * w..<($0 + 1) * w] } }
        }
        return Gray(display: display, h: h, cells: raw)
    }

    /// 일을 시작할 때 화면을 기억해 둔다.
    func remember() async { began = await gray(shot?.display ?? frontDisplay()) }

    /// 답을 띄울 자리를 고른다. 돌려주는 것은 왼쪽 위 좌표다.
    /// 일하던 창이 화면을 다 채우지 않으면 창 바깥 옆에 둔다. 화면을 채운 창이면 결과물(일하는 동안 바뀐 곳)에서 가장 가까운 빈 곳에 두고,
    /// 빈 곳이 없으면 마우스 근처에 둔다. near 는 마지막으로 누른 자리다.
    func quietSpot(for size: CGSize, near: CGPoint?, avoiding busy: [CGRect]) async -> CGPoint {
        let display = near.flatMap { Display.containing($0) } ?? shot?.display ?? frontDisplay()
        let b = display.bounds
        let fallback = CGPoint(x: b.midX - size.width / 2, y: b.minY + 150)
        guard let now = await gray(display) else { return fallback }
        let w = Gray.w, h = now.h
        let sx = CGFloat(w) / b.width, sy = CGFloat(h) / b.height
        // 칸마다 이웃과의 밝기 차이를 누적 합으로 모은다. 차이가 없는 곳이 빈 곳이다.
        var sum = [Int](repeating: 0, count: (w + 1) * (h + 1))
        for y in 0..<h {
            var row = 0
            for x in 0..<w {
                let v = Int(now.cells[y * w + x])
                let right = x + 1 < w ? Int(now.cells[y * w + x + 1]) : v
                let below = y + 1 < h ? Int(now.cells[(y + 1) * w + x]) : v
                row += abs(v - right) + abs(v - below)
                sum[(y + 1) * (w + 1) + x + 1] = sum[y * (w + 1) + x + 1] + row
            }
        }
        func clutter(_ r: CGRect) -> Double {
            let x0 = max(0, Int((r.minX - b.minX) * sx)), x1 = min(w, Int((r.maxX - b.minX) * sx) + 1)
            let y0 = max(0, Int((r.minY - b.minY) * sy)), y1 = min(h, Int((r.maxY - b.minY) * sy) + 1)
            guard x1 > x0, y1 > y0 else { return .infinity }
            let total = sum[y1 * (w + 1) + x1] - sum[y0 * (w + 1) + x1] - sum[y1 * (w + 1) + x0] + sum[y0 * (w + 1) + x0]
            return Double(total) / Double((x1 - x0) * (y1 - y0))
        }
        // 일하는 동안 바뀐 곳을 감싸는 네모. 화면이 통째로 바뀌었으면(창을 옮겨 간 경우) 어디가 결과물인지 알 수 없다.
        var changed: CGRect?
        if let was = began, was.display == display, was.h == h {
            var x0 = w, x1 = -1, y0 = h, y1 = -1, n = 0
            for y in 0..<h {
                for x in 0..<w where abs(Int(was.cells[y * w + x]) - Int(now.cells[y * w + x])) > 28 {
                    (x0, x1, y0, y1, n) = (min(x0, x), max(x1, x), min(y0, y), max(y1, y), n + 1)
                }
            }
            if n >= 4 {
                let r = CGRect(x: b.minX + CGFloat(x0) / sx, y: b.minY + CGFloat(y0) / sy, width: CGFloat(x1 - x0 + 1) / sx, height: CGFloat(y1 - y0 + 1) / sy)
                if r.width * r.height < b.width * b.height * 0.5 { changed = r }
            }
        }
        let room = CGRect(x: b.minX + 8, y: b.minY + 34, width: b.width - 16, height: b.height - 42)
        let pointer = CGEvent(source: nil).flatMap { b.contains($0.location) ? $0.location : nil }
        let win = windows().first { $0.id == myWindow }?.frame.intersection(b)
        // 결과물이 있는 곳. 마우스는 기준으로 삼지 않는다. 마우스는 대개 작업물 위에 있다.
        let anchor = near ?? changed.map { CGPoint(x: $0.midX, y: $0.midY) } ?? win.flatMap { $0.isEmpty ? nil : CGPoint(x: $0.midX, y: $0.midY) }
            ?? CGPoint(x: b.midX, y: b.minY + b.height * 0.4)
        /// 네모(around)의 네 옆에 붙인 자리 가운데, 화면 안에 들어가고 그려진 것이 가장 적은 곳.
        func beside(_ around: CGRect, gap: CGFloat, toward: CGPoint) -> CGPoint? {
            // 결과물 높이에 맞추되, 그 네모의 옆을 벗어나지 않게 한다.
            let ay = min(max(toward.y, around.minY + size.height / 2), max(around.maxY - size.height / 2, around.minY + size.height / 2))
            let ax = min(max(toward.x, around.minX), around.maxX)
            let y = min(max(ay - size.height / 2, room.minY), room.maxY - size.height)
            let x = min(max(ax - size.width / 2, room.minX), room.maxX - size.width)
            // 오른쪽, 왼쪽, 아래, 위 차례로 조금씩 덜 좋게 친다.
            let spots = [CGPoint(x: around.maxX + gap, y: y), CGPoint(x: around.minX - gap - size.width, y: y),
                         CGPoint(x: x, y: around.maxY + gap), CGPoint(x: x, y: around.minY - gap - size.height)]
            var found: CGPoint?, score = Double.infinity
            for (n, p) in spots.enumerated() {
                let r = CGRect(origin: p, size: size)
                guard room.contains(r), !r.intersects(around), !busy.contains(where: r.intersects) else { continue }
                let s = clutter(r) + Double(n) * 0.6
                if s < score { (found, score) = (p, s) }
            }
            return found
        }
        // 1. 창 모드: 창 바깥 옆.
        if let win, !win.isEmpty, win.width * win.height < b.width * b.height * 0.7, let p = beside(win, gap: 6, toward: anchor) {
            trace("답 자리: 창 옆")
            return p
        }
        // 2. 결과물에서 가장 가까운 빈 곳. 결과물과 마우스 위는 피한다.
        let keepOff = [changed?.insetBy(dx: -6, dy: -6), pointer.map { CGRect(x: $0.x - 16, y: $0.y - 16, width: 32, height: 32) },
                       near.map { CGRect(x: $0.x - 12, y: $0.y - 12, width: 24, height: 24) }].compactMap { $0 } + busy
        var best: CGPoint?, bestFar = CGFloat.infinity
        for y in stride(from: room.minY, through: room.maxY - size.height, by: 16) {
            for x in stride(from: room.minX, through: room.maxX - size.width, by: 16) {
                let r = CGRect(origin: .init(x: x, y: y), size: size)
                let far = hypot(r.midX - anchor.x, r.midY - anchor.y)
                guard far < bestFar, !keepOff.contains(where: r.intersects), clutter(r) < Self.blank else { continue }
                (best, bestFar) = (r.origin, far)
            }
        }
        if let best {
            trace("답 자리: 빈 곳")
            return best
        }
        // 3. 빈 곳이 없다. 마우스 근처에 두되 결과물은 되도록 덮지 않는다.
        trace("답 자리: 빈 곳이 없어 마우스 근처")
        let at = pointer ?? anchor
        let box = CGRect(x: at.x - 14, y: at.y - 14, width: 28, height: 28)
        let away = changed.map { c in CGPoint(x: at.x + (at.x - c.midX), y: at.y + (at.y - c.midY)) } ?? at
        return beside(changed.map { box.union($0) }.flatMap { $0.width < b.width * 0.6 && $0.height < b.height * 0.6 ? $0 : nil } ?? box, gap: 6, toward: away)
            ?? beside(box, gap: 6, toward: at) ?? fallback
    }
    /// 이웃 칸과의 밝기 차이가 평균 이만큼보다 작으면 빈 곳으로 친다.
    private static let blank = 0.9

    /// 점검용: 지금 앞에 있는 창을 일하던 창으로 삼는다.
    func claimFront() { myWindow = frontWindow()?.id }

    /// 지금 가려 둔 것. 설정 창이 보여 준다.
    var veiled: [(key: String, name: String, whole: Bool)] {
        veiledApps.map { ($0.key, $0.value, true) } + veiledWindows.map { (String($0.key), $0.value, false) }
    }
    func unveil(_ key: String, whole: Bool) async {
        if whole { veiledApps[key] = nil } else if let id = Int(key) { veiledWindows[id] = nil }
        try? JSONEncoder().encode(veiledApps).write(to: Self.veilFile, options: .atomic)
        await syncVeil()
    }

    /// 사용자가 보지 말라고 한 창을 가리거나 다시 보인다. 가린 창은 그림에도 글자 목록에도 들어오지 않고, 누를 수도 없다.
    func hide(_ args: [String: Any]) async -> Report {
        let on = args["on"] as? Bool ?? true
        let name = (args["app"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let title = (args["window"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let url = name.isEmpty ? front?.bundleURL : findApp(name)
        let bundle = url.flatMap { Bundle(url: $0)?.bundleIdentifier }
        let shown = NSWorkspace.shared.runningApplications.first { $0.bundleURL == url && url != nil }?.localizedName
            ?? url.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? name
        if !on, name.isEmpty {
            veiledApps = [:]
            veiledWindows = [:]
        } else {
            guard let bundle else { return Report(text: "'\(name)' 프로그램을 찾지 못했다. " + veilText, failed: true) }
            let mine = windows(raw: true).filter { NSRunningApplication(processIdentifier: $0.pid)?.bundleIdentifier == bundle }
            if !on {
                veiledApps[bundle] = nil
                for w in mine { veiledWindows[w.id] = nil }
            } else if title.isEmpty {
                veiledApps[bundle] = shown
            } else {
                let hit = mine.filter { $0.title.localizedCaseInsensitiveContains(title) }
                guard !hit.isEmpty else {
                    return Report(text: "\(shown) 에 제목에 '\(title)' 이(가) 든 창이 없다. 열린 창: " + mine.map { "'\($0.title)'" }.joined(separator: ", "), failed: true)
                }
                for w in hit { veiledWindows[w.id] = shown }
            }
        }
        try? JSONEncoder().encode(veiledApps).write(to: Self.veilFile, options: .atomic)
        await syncVeil()
        return Report(text: veilText + (on ? " 가린 창은 그림과 글자 목록에 나오지 않고 누를 수도 없다." : ""))
    }

    private func veiled(at p: CGPoint) -> Bool { windows().first { $0.frame.contains(p) }?.hidden == true }

    /// 화면에 보이는 보통 창들. 앞에 있는 것부터.
    private func windows(raw: Bool = false) -> [Window] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { w in
            guard w[kCGWindowLayer as String] as? Int == 0, let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let f = CGRect(dictionaryRepresentation: b),
                  f.width > 40, f.height > 40 else { return nil }
            let id = w[kCGWindowNumber as String] as? Int ?? 0
            let hidden = veiledWindows[id] != nil || (!veiledApps.isEmpty && veiledApps[NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""] != nil)
            return Window(id: id, pid: pid, app: w[kCGWindowOwnerName as String] as? String ?? "",
                          title: hidden && !raw ? "(가려 둔 창)" : w[kCGWindowName as String] as? String ?? "", frame: f, hidden: hidden)
        }
    }

    private func frontWindow() -> Window? {
        let pid = front?.processIdentifier
        return windows().first { $0.pid == pid }
    }

    /// 앞쪽 창이 있는 모니터. 창이 없으면 마우스가 있는 모니터.
    private func frontDisplay() -> Display {
        frontWindow().flatMap { Display.holding($0.frame) }
            ?? CGEvent(source: nil).flatMap { Display.containing($0.location) } ?? .main
    }

    /// 마지막으로 화면을 본 뒤 사용자가 끼어들었거나 앞쪽 앱이 바뀌었으면 입력을 보내지 않는다.
    private func checkUndisturbed() throws {
        if voiceCount != actVoice { throw Failure("사용자가 새로 말했다. 이어서 전달되는 말을 확인한다.") }
        if hands.lastUserPress > seenAt {
            throw Failure("사용자가 직접 마우스나 키보드를 써서 멈췄다. 새 화면에서 달라진 것을 확인하고 이어 간다.")
        }
        if let seenApp, let now = front, now.processIdentifier != seenApp {
            throw Failure("앞쪽 앱이 '\(now.localizedName ?? "다른 앱")' 로 바뀌어서 멈췄다. 새 화면을 확인하고 원래 앱으로 돌아가 이어 간다.")
        }
    }

    /// 사용자가 직접 손을 댔으면 마우스와 자리를 뺏지 않고 기다린다.
    /// 설정의 시간만큼 입력이 없거나 사용자가 말할 때까지. 같은 창을 쓰고 있어도 마찬가지다: 손을 잠깐 멈춘 틈에 마우스를 도로 가져가지 않는다.
    private func standBy(mine: Int?, voice: Int) async throws -> String? {
        let began = Date()
        var away = false
        while true {
            try Task.checkCancellation()
            if voiceCount != voice { return nil }
            if frontWindow()?.id != mine { away = true }
            if hands.userIdle > Self.awayLimit { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let waited = Int(Date().timeIntervalSince(began))
        let limit = Int(Self.awayLimit)
        guard away else { return "사용자가 이 창에서 직접 마우스나 키보드를 쓰다가 \(limit)초 동안 입력이 없었다(\(waited)초 기다림). 새 화면에서 달라진 것을 확인하고 이어 간다." }
        return frontWindow()?.id == mine
            ? "사용자가 다른 창을 직접 쓰다가 돌아와 \(limit)초 동안 입력이 없었다(\(waited)초 기다림). 새 화면에서 달라진 것을 확인하고 이어 간다."
            : "사용자가 다른 창을 직접 쓰다가 \(limit)초 동안 입력이 없었다(\(waited)초 기다림). 사용자가 쓰던 창과 적던 글은 건드리지 않고 이어 간다."
    }
    static var awayLimit: TimeInterval { Double(ProcessInfo.processInfo.environment["LIPSYNC_AWAY_SEC"] ?? "") ?? Prefs.awaySec }

    /// 사용자가 말하는 동안 손을 멈춘다. 말이 이어지면 늘어나고, 배경 소리에 묶이지 않게 8초를 넘기지 않는다.
    func hold() {
        if heldUntil < Date() { heldFrom = Date() }
        guard Date().timeIntervalSince(heldFrom) < 8 else { return }
        heldUntil = Date().addingTimeInterval(2)
    }

    func release() { heldUntil = .distantPast }

    /// 빠른 규칙이 돌고 있어 때를 맞춰 조작하는 중인지.
    var realtime: Bool { running.map { $0.ended == nil } ?? false }

    private func listenFirst() async throws {
        guard heldUntil > Date() else { return }
        trace("말씀을 듣느라 손을 멈춤")
        onStep("듣고 있어요")
        while heldUntil > Date() { try await Task.sleep(for: .milliseconds(30)) }
    }

    private func guardInput() async throws {
        try await listenFirst()
        try checkUndisturbed()
    }

    private func ready() async throws {
        try await guardInput()
        // 비서가 마지막으로 조작한 뒤, 그리고 시킨 말 뒤에 사용자가 손을 댔고 아직 쓰는 중이면 기다린다.
        // 그 사이 화면을 다시 보았더라도 마찬가지다. 손을 잠깐 멈춘 틈에 마우스를 도로 가져가지 않는다.
        if hands.lastUserPress > max(actedAt, heardAt), hands.userIdle < Self.awayLimit {
            onStep(PanelModel.yielding)
            let fact = try await standBy(mine: myWindow ?? frontWindow()?.id, voice: voiceCount)
            throw Failure(fact ?? "사용자가 새로 말했다. 이어서 전달되는 말을 확인한다.")
        }
        try await hands.yieldToUser()
        try checkUndisturbed()
    }

    /// 새 명령이 시작될 때: 사용자가 쓰고 있는 모니터를 본다.
    func observe() async throws -> (image: String?, text: String) { try await observe(frontDisplay()) }

    /// 말이 끝나기 전에 화면을 미리 읽어 둔다.
    func prepare() {
        ahead = (Date(), Task { try await observe() })
    }

    /// 미리 읽은 화면이 아직 그대로면 그것을, 아니면 새로 읽은 것을 준다.
    func prepared() async throws -> (image: String?, text: String) {
        defer { ahead = nil }
        if let ahead, Date().timeIntervalSince(ahead.at) < 1.5, let o = try? await ahead.work.value,
           hands.lastUserPress < seenAt, front?.processIdentifier == seenApp, let d = shot?.display, !eyes.changed(d, since: ahead.at) {
            return o
        }
        return try await observe()
    }

    /// Claude 를 거치지 않는 동작 하나.
    func quick(_ step: [String: Any]) async throws -> [String: String]? {
        actVoice = voiceCount
        seenAt = Date()
        seenApp = front?.processIdentifier
        trace(try await run(step))
        return await place()
    }

    var frontBundle: String { front?.bundleIdentifier ?? "" }
    func hasApp(_ name: String) -> Bool { findApp(name) != nil }

    func observe(_ display: Display, whole: Bool = false) async throws -> (image: String?, text: String) {
        seenAt = Date()
        seenApp = front?.processIdentifier
        if !veilSynced { await syncVeil() }
        let all = windows()
        let active = frontWindow()
        async let picture = eyes.shot(display)
        if let a = active, a.hidden, Display.holding(a.frame) == display {
            // 가려 둔 창이 앞에 있다. 안에 든 것을 읽지 않는다.
            scene = .init(app: a.app, window: a.title)
        } else if let app = front, veiledApps[app.bundleIdentifier ?? ""] == nil, active == nil || Display.holding(active!.frame) == display {
            scene = await elements.read(pid: app.processIdentifier, app: app.localizedName ?? "", bundle: app.bundleIdentifier ?? "",
                                        screen: display.bounds, window: nil)
        } else if let top = all.first(where: { Display.holding($0.frame) == display && !$0.hidden }) {
            let app = NSRunningApplication(processIdentifier: top.pid)
            scene = await elements.read(pid: top.pid, app: top.app, bundle: app?.bundleIdentifier ?? "", screen: display.bounds, window: top.frame)
        } else {
            scene = .init()
        }
        let s = try await picture
        shot = s
        written = []
        canvas = false
        if active?.hidden != true, let w = active?.frame, Display.holding(w) == display, scene.items.filter({ w.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) && !$0.name.isEmpty }).count < 6 {
            canvas = true
            let k = display.pointsPerPixel, d = display.bounds, seen = w.intersection(d)
            written = await readText(display, CGRect(x: (seen.minX - d.minX) / k, y: (seen.minY - d.minY) / k, width: seen.width / k, height: seen.height / k))
        }
        // 글자와 단추 정보가 없는 창은 그림이 전부다. 그 창이 모니터의 일부만 차지하면 창만 잘라 크게 보낸다.
        zoom = nil
        near = nil
        var image = s.image
        // 같은 앱의 더 큰 창이 뒤에 있으면 앞 창은 그 위에 뜬 작은 창이다. 그것만 잘라 보내면 본래 창을 못 본다.
        let over = active.map { a in all.contains { $0.pid == a.pid && $0.id != a.id && $0.frame.width * $0.frame.height > a.frame.width * a.frame.height } } ?? false
        if canvas, !whole, !over, let w = active?.frame {
            let k = display.pointsPerPixel, d = display.bounds, seen = w.intersection(d)
            let area = CGRect(x: (seen.minX - d.minX) / k, y: (seen.minY - d.minY) / k, width: seen.width / k, height: seen.height / k)
            if seen.width * seen.height < d.width * d.height * 0.5, area.width > 40, area.height > 40,
               let near = try? await eyes.shot(display, region: area), CGFloat(near.image.width) > area.width * 1.2 {
                image = near.image
                self.near = near.image
                zoom = (area.origin, CGFloat(near.image.width) / area.width, CGSize(width: near.image.width, height: near.image.height))
            }
        }
        onView(display)
        return (Eyes.jpeg(image), describe(scene, display, all))
    }

    /// 창 부분을 원본 해상도로 잘라 글자를 읽는다. 이 맥 안에서만 처리한다.
    private func readText(_ display: Display, _ area: CGRect) async -> [(text: String, box: CGRect)] {
        guard let zoom = try? await eyes.shot(display, region: area) else { return [] }
        var request = RecognizeTextRequest()
        request.recognitionLanguages = [.init(identifier: "ko-KR"), .init(identifier: "en-US")]
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        guard let found = try? await request.perform(on: zoom.image) else { return [] }
        return found.prefix(90).compactMap { o in
            guard let t = o.topCandidates(1).first, t.confidence > 0.3 else { return nil }
            let b = o.boundingBox.cgRect
            return (t.string, CGRect(x: area.minX + b.minX * area.width, y: area.minY + (1 - b.maxY) * area.height,
                                     width: b.width * area.width, height: b.height * area.height))
        }
    }

    private func stillWritten(_ name: String, at p: CGPoint, on display: Display) async -> Bool {
        let key = Self.appKey(name)
        guard key.count >= 2 else { return false }
        let area = CGRect(x: max(0, p.x - 110), y: max(0, p.y - 45), width: 220, height: 90)
        return await readText(display, area).contains { let t = Self.appKey($0.text); return t.count >= 2 && (t.contains(key) || key.contains(t)) }
    }

    /// 지금 화면에서 고를 수 있는 것들의 이름. 시각이나 수량처럼 늘 바뀌는 숫자는 뺀다.
    private func choices() -> [String] {
        let pressable: Set = ["버튼", "메뉴 버튼", "선택 상자", "체크", "선택", "링크", "탭", "스위치"]
        let names = scene.items.filter { pressable.contains($0.role) }.map(\.name) + written.map(\.text)
        var seen = Set<String>()
        return names.filter { n in
            let letters = n.filter(\.isLetter).count
            return letters >= 2 && n.count <= 30 && letters > n.filter(\.isNumber).count && seen.insert(n).inserted
        }
    }

    /// 누르려는 자리 둘레에 적힌 글. 가격이나 구매 버튼인지 확인하는 데 쓴다.
    private func writtenNear(_ s: [String: Any]) -> [String] {
        guard canvas, let x = number(s["x"]), let y = number(s["y"]) else { return [] }
        return written.filter { $0.box.insetBy(dx: -26, dy: -18).contains(CGPoint(x: x, y: y)) }.map(\.text)
    }

    func look(_ raw: [String: Any]) async throws -> Report {
        let args = plain(raw) as? [String: Any] ?? raw
        var display = shot?.display ?? frontDisplay()
        if let n = number(args["display"]).map({ Int($0) }) {
            guard let d = Display.all.first(where: { $0.number == n }) else { throw Failure("모니터 \(n) 은(는) 없습니다.") }
            display = d
        }
        if let r = args["region"] as? [String: Any], let x = number(r["x"]), let y = number(r["y"]),
           let w = number(r["width"]), let h = number(r["height"]) {
            let zoom = try await eyes.shot(display, region: CGRect(x: x, y: y, width: w, height: h))
            return Report(text: "모니터 \(display.number) 의 일부를 확대한 그림이다. 누를 때 좌표는 이 그림이 아니라 전체 그림 기준으로 적는다.", image: Eyes.jpeg(zoom.image))
        }
        let o = try await observe(display, whole: args["whole"] as? Bool ?? false)
        return Report(text: o.text, image: o.image)
    }

    /// 조작과 나란히 화면만 본다. 조작이 기대는 상태(요소 번호, 확대, 읽어 둔 글자)를 건드리지 않는다.
    func peek(_ args: [String: Any]) async throws -> Report {
        let display = frontDisplay()
        if let r = args["region"] as? [String: Any], let x = number(r["x"]), let y = number(r["y"]),
           let w = number(r["width"]), let h = number(r["height"]) {
            let near = try await eyes.shot(display, region: CGRect(x: x, y: y, width: w, height: h))
            return Report(text: "모니터 전체 그림의 (\(Int(x)),\(Int(y))) 에서 \(Int(w))x\(Int(h)) 을 확대한 그림이다.", image: Eyes.jpeg(near.image))
        }
        let s = try await eyes.shot(display)
        var text = "모니터 \(display.number) 전체 그림이다."
        if let w = frontWindow() {
            let k = display.pointsPerPixel, d = display.bounds, seen = w.frame.intersection(d)
            text += " 앞쪽 앱: \(w.app) / 창: \(w.title). 이 창은 그림의 (\(Int((seen.minX - d.minX) / k)),\(Int((seen.minY - d.minY) / k))) 에서 \(Int(seen.width / k))x\(Int(seen.height / k)) 이다. 작게 보이면 region 으로 확대한다."
        }
        return Report(text: text, image: Eyes.jpeg(s.image))
    }

    func menus(_ args: [String: Any]) async throws -> Report {
        guard let app = front else { throw Failure("앞쪽 앱이 없습니다.") }
        if frontWindow()?.hidden == true || veiledApps[app.bundleIdentifier ?? ""] != nil { throw Failure("앞 창은 사용자가 보지 말라고 가려 둔 창이다. 메뉴도 읽지 않는다.") }
        onStep("메뉴를 살펴보는 중")
        let words = (args["query"] as? String ?? "").lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        let items = await elements.menus(pid: app.processIdentifier)
        guard !items.isEmpty else { throw Failure("\(app.localizedName ?? "이 앱") 의 메뉴를 읽지 못했습니다.") }
        let found = words.isEmpty ? items : items.filter { i in words.contains { i.path.lowercased().contains($0) } }
        let shown = found.prefix(350).map { $0.path + ($0.shortcut.isEmpty ? "" : " (\($0.shortcut))") + ($0.enabled ? "" : " [지금은 못 씀]") }
        var text = "\(app.localizedName ?? "") 메뉴 \(items.count)개 중 \(found.count)개\n" + shown.joined(separator: "\n")
        if found.isEmpty { text += "맞는 항목이 없다. query 없이 전체를 보거나 다른 낱말로 찾는다." }
        if found.count > shown.count { text += "\n나머지 \(found.count - shown.count)개는 query 로 좁혀서 본다." }
        return Report(text: text)
    }

    /// 지금 돌아가고 있는 빠른 규칙. 비서가 결과를 받고 다음 것을 정하는 사이에도 계속 돈다.
    private var running: Reflex?
    private var reflexWatch: Task<Void, Never>?
    private var reflexFacts: (app: pid_t?, voice: Int, started: Date)?
    /// 사용자가 해 보이는 것을 지켜보는 동안, 누른 때와 그 순간의 화면을 남기는 것.
    private var showFilm: Reflex?
    private var showMonitor: Any?
    private var textFocus = (at: Date.distantPast, on: false)

    /// 글을 쓰는 칸에 초점이 있는지. 그런 때는 무슨 키인지 남기지 않는다. 조금 전에 알아 둔 것을 쓰고, 오래됐으면 다시 알아본다.
    private func typingText() -> Bool {
        if Date().timeIntervalSince(textFocus.at) >= 0.5 {
            textFocus.at = Date()
            Task { textFocus.on = await elements.focusIsText() }
        }
        return IsSecureEventInputEnabled() || textFocus.on
    }

    /// 사용자가 누르는 때와 그 순간의 화면을 남기기 시작한다. 빠르게 흘러가는 일을 해 보일 때, 무엇을 보고 눌렀는지를 알 수 있다.
    private func showStart() async {
        guard running == nil, showFilm == nil else { return }
        let display = frontDisplay()
        let r = Reflex(display: display, view: reflexView(display).integral, idle: 1800)
        r.unit = display.pointsPerPixel
        r.set([], still: nil)
        guard (try? await r.start()) != nil else { return }
        showFilm = r
        textFocus = (Date(), await elements.focusIsText())
        showMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .keyUp, .leftMouseDown, .leftMouseUp]) { [weak self, weak r] e in
            guard e.cgEvent?.getIntegerValueField(.eventSourceUserData) != Hands.mark else { return }
            if (e.type == .keyDown || e.type == .keyUp), e.isARepeat { return }
            let (type, code, chars) = (e.type, e.keyCode, e.charactersIgnoringModifiers?.lowercased())
            MainActor.assumeIsolated {
                guard let self else { return }
                var what = "마우스"
                if type == .keyDown || type == .keyUp {
                    let special: [UInt16: String] = [49: "space", 36: "return", 53: "esc", 48: "tab", 123: "left", 124: "right", 125: "down", 126: "up", 51: "delete"]
                    what = self.typingText() ? "(글자)" : special[code] ?? chars ?? "키"
                }
                r?.user(what, down: type == .keyDown || type == .leftMouseDown)
            }
        }
    }

    /// 남기던 것을 멈추고, 누른 때의 요약과 기록 그림을 준다. 빠르게 누른 것이 없으면 아무것도 주지 않는다.
    private func showStop() async -> (text: String, film: String?)? {
        if let m = showMonitor { NSEvent.removeMonitor(m); showMonitor = nil }
        guard let r = showFilm else { return nil }
        showFilm = nil
        let text = r.summary()
        let film = r.film().flatMap(Eyes.jpeg)
        await r.stop("지켜보기를 마침")
        guard text.contains("사용자가 직접 누른 것") else { return nil }
        return (text.split(separator: "\n").filter { $0.contains("사용자가 직접 누른 것") || $0.contains("누른 때(초)") }.joined(separator: "\n"), film)
    }

    /// 돌려 둔 빠른 규칙을 멈춘다.
    func stopReflex(_ why: String) async {
        reflexWatch?.cancel()
        reflexWatch = nil
        guard let r = running else { return }
        running = nil
        await r.stop(why)
    }

    /// 멈춰야 할 일이 생겼으면 그 까닭.
    private func reflexShouldStop() -> String? {
        guard let f = reflexFacts else { return nil }
        if voiceCount != f.voice { return "사용자가 새로 말함" }
        if hands.lastUserPress > f.started { return "사용자가 직접 마우스나 키보드를 씀" }
        if let app = f.app, let now = front, now.processIdentifier != app { return "앞쪽 앱이 바뀜" }
        return nil
    }

    /// 지금 돌아가는 규칙을, 창 안의 비율로 적은 것. 저장해 두었다가 창의 크기나 자리가 달라져도 다시 쓸 수 있다.
    private var reflexSpec: [[String: Any]] = []
    /// 지금 돌아가는 규칙이 저장돼 있는지.
    private var reflexSaved = false

    /// save 가 있으면 지금 돌아가는 규칙을 그 이름으로 저장한다. 저장했으면 알릴 말을 준다.
    private func saveReflex(_ raw: [String: Any]) throws -> String {
        guard let name = (raw["save"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return "" }
        guard !reflexSpec.isEmpty else { throw Failure("저장할 규칙이 없다. 누르는 규칙을 돌리고 있을 때 저장한다.") }
        let app = front?.localizedName ?? ""
        var all = savedReflexes(app)
        guard all[name] != nil || all.count < 30 else { throw Failure("이 프로그램에 저장된 규칙이 이미 30개다. 있는 이름에 덮어쓴다: " + all.keys.sorted().joined(separator: ", ")) }
        all[name] = ["rules": reflexSpec, "about": String((raw["about"] as? String ?? "").prefix(300)), "saved": ISO8601DateFormatter().string(from: Date())]
        let file = Self.reflexFile(app)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys]) { try data.write(to: file, options: .atomic) }
        reflexSaved = true
        return "\n규칙 \(reflexSpec.count)개를 '\(name)' 으로 저장했다. 다음에는 load 에 이 이름을 주면 지금 창에 맞춰 바로 돌아간다."
    }

    private static func reflexFile(_ app: String) -> URL {
        let key = String(app.precomposedStringWithCanonicalMapping.lowercased().unicodeScalars.filter { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) })
        return URL(filePath: ProcessInfo.processInfo.environment["LIPSYNC_GUIDES"] ?? Brain.guides.path).appending(path: "reflexes").appending(path: (key.isEmpty ? "unknown" : key) + ".json")
    }

    private func savedReflexes(_ app: String) -> [String: [String: Any]] {
        guard let data = try? Data(contentsOf: Self.reflexFile(app)), let all = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else { return [:] }
        return all
    }

    /// 저장한 규칙의 비율이 기대는 범위: 앞 창. 확대해 보고 있어도 창을 쓴다.
    private func windowView(_ display: Display) -> CGRect {
        let bounds = CGRect(origin: .zero, size: display.bounds.size)
        if let w = frontWindow()?.frame, Display.holding(w) == display { return w.offsetBy(dx: -display.bounds.minX, dy: -display.bounds.minY).intersection(bounds) }
        return bounds
    }

    /// 기록에 남길 범위: 앞 창. 모니터 안의 자리(포인트).
    private func reflexView(_ display: Display) -> CGRect {
        let k = display.pointsPerPixel, bounds = CGRect(origin: .zero, size: display.bounds.size)
        if let z = zoom { return CGRect(x: z.origin.x * k, y: z.origin.y * k, width: z.size.width / z.scale * k, height: z.size.height / z.scale * k).intersection(bounds) }
        if let w = frontWindow()?.frame, Display.holding(w) == display { return w.offsetBy(dx: -display.bounds.minX, dy: -display.bounds.minY).intersection(bounds) }
        return bounds
    }

    /// 모델에 보낸 그림에서 그 점의 색(파랑, 초록, 빨강). 둘레 몇 점을 고르게 본다.
    private func colorSeen(_ x: CGFloat, _ y: CGFloat) -> (UInt8, UInt8, UInt8)? {
        guard let image = near ?? shot?.image, image.width > 0, image.height > 0 else { return nil }
        let side = 5
        let cx = min(max(Int(x) - side / 2, 0), image.width - side), cy = min(max(Int(y) - side / 2, 0), image.height - side)
        guard cx >= 0, cy >= 0, let part = image.cropping(to: CGRect(x: cx, y: cy, width: side, height: side)),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.draw(part, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var sum = (0, 0, 0)
        for i in 0..<(side * side) { sum.0 += Int(data[i * 4]); sum.1 += Int(data[i * 4 + 1]); sum.2 += Int(data[i * 4 + 2]) }
        let n = side * side
        return (UInt8(sum.0 / n), UInt8(sum.1 / n), UInt8(sum.2 / n))
    }

    /// 보고 누르기에는 너무 빠른 일: 모델이 정한 곳을 빠르게 지켜보다가 정한 변화가 보이면 바로 누른다.
    func reflex(_ raw: [String: Any]) async throws -> Report {
        // 이 차례에 들은 말까지는 알고 하는 조작이다. 그 뒤에 새로 말하면 멈춘다.
        actVoice = voiceCount
        if raw["stop"] as? Bool == true {
            let was = running
            // 멈추면서 저장하라고 했으면 멈추기 전에 저장한다.
            var saved = try saveReflex(raw)
            if saved.isEmpty, was != nil, !reflexSpec.isEmpty, !reflexSaved {
                saved = "\n방금 멈춘 규칙은 저장되지 않았다. 다음에도 쓸 만큼 통했으면 다시 돌릴 때 save 로 저장한다."
            }
            await stopReflex("비서가 멈춤")
            let o = try await observe(shot?.display ?? frontDisplay())
            return Report(text: (was.map { $0.summary() } ?? "돌아가던 규칙이 없다.") + saved + "\n\n" + o.text, image: o.image, film: was?.film().flatMap(Eyes.jpeg))
        }
        // 색은 모델이 본 그림에서 읽는다. 좌표를 바꾸기 전에 읽어 둔다.
        let rawRules = raw["rules"] as? [[String: Any]] ?? []
        let colors: [(UInt8, UInt8, UInt8)?] = rawRules.map { r in
            // 앞서 읽은 색을 그대로 주면 그것을 쓴다. 화면은 그사이 지나갔으므로 같은 점을 다시 읽으면 다른 색이 나온다.
            if let hex = r["color"] as? String, let v = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "# ")), radix: 16), hex.count >= 6 {
                return (UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF))
            }
            guard let c = r["like"] as? [String: Any], let x = number(c["x"]), let y = number(c["y"]) else { return nil }
            return colorSeen(x, y)
        }
        let args = plain(raw) as? [String: Any] ?? raw
        let display = shot?.display ?? frontDisplay()
        let k = display.pointsPerPixel
        func rect(_ v: Any?) -> CGRect? {
            guard let r = v as? [String: Any], let x = number(r["x"]), let y = number(r["y"]),
                  let w = number(r["width"]), let h = number(r["height"]) else { return nil }
            return CGRect(x: x * k, y: y * k, width: w * k, height: h * k)
        }
        var rules: [Reflex.Rule] = []
        var keyNames: [String] = []
        for (n, raw) in (args["rules"] as? [[String: Any]] ?? []).enumerated() {
            guard let area = rect(raw["region"]) else { throw Failure("규칙마다 region 이 있어야 한다.") }
            var rule = Reflex.Rule(area: area)
            if let d = raw["drift"] as? [String: Any] {
                rule.drift = CGRect(x: (number(d["x"]) ?? 0) * k, y: (number(d["y"]) ?? 0) * k,
                                    width: (number(d["width"]) ?? 0) * k, height: (number(d["height"]) ?? 0) * k)
            }
            switch raw["when"] as? String ?? "object" {
            case "change": rule.mode = .change
            case "color":
                guard let c = colors[safe: n] ?? nil else { throw Failure("when 이 color 인 규칙은 like 에 그 색이 보이는 점을 주거나, 앞서 결과에 적힌 색을 color 에 줘야 한다.") }
                rule.mode = .color
                rule.color = c
            default: rule.mode = .object
            }
            rule.tolerance = Int(min(max(number(raw["tolerance"]) ?? 90, 10), 300))
            rule.percent = min(max(Double(number(raw["percent"]) ?? 4), 0.5), 90)
            rule.delay = Double(number(raw["delay_ms"]) ?? 0) / 1000
            rule.cooldown = max(Double(number(raw["cooldown_ms"]) ?? 250), 30) / 1000
            rule.hold = min(max(Double(number(raw["hold_ms"]) ?? 0), 0), 5000) / 1000
            rule.window = min(max(Double(number(raw["within_ms"]) ?? 0), 0), 5000) / 1000
            if let keys = raw["key"] as? String, !keys.isEmpty {
                (rule.key, rule.flags) = try Hands.keyCode(Hands.parse(keys))
                keyNames.append(keys)
            } else if let c = raw["click"] as? [String: Any], let x = number(c["x"]), let y = number(c["y"]) {
                rule.click = try screenPoint(x, y)
                keyNames.append("")
            } else {
                rule.aim = raw["click_found"] as? Bool == true
                keyNames.append("")
            }
            rules.append(rule)
        }
        // 저장해 둔 규칙을 불러온다. 창 안의 비율로 적혀 있으니 지금 창에 맞춰 편다.
        let loaded = raw["load"] as? String
        if let name = loaded {
            let app = front?.localizedName ?? ""
            let all = savedReflexes(app)
            guard let entry = all[name], let specs = entry["rules"] as? [[String: Any]] else {
                throw Failure("'\(name)' 이라는 저장된 규칙이 없다. 저장된 규칙은 지금 앞에 있는 프로그램(\(app))의 것만 찾는다. 여기에 저장된 것: " + (all.isEmpty ? "없음. 다른 프로그램의 규칙이면 그 프로그램을 앞에 둔 뒤에 부른다" : all.keys.sorted().joined(separator: ", ")))
            }
            try await ready()
            let v = windowView(display), o = display.bounds.origin
            func nums(_ a: Any?) -> [CGFloat] { (a as? [NSNumber] ?? []).map { CGFloat($0.doubleValue) } }
            rules = []
            keyNames = []
            for s in specs {
                let g = nums(s["region"])
                guard g.count == 4 else { continue }
                var rule = Reflex.Rule(area: CGRect(x: v.minX + g[0] * v.width, y: v.minY + g[1] * v.height, width: g[2] * v.width, height: g[3] * v.height))
                let d = nums(s["drift"])
                if d.count == 4 { rule.drift = CGRect(x: d[0] * v.width, y: d[1] * v.height, width: d[2] * v.width, height: d[3] * v.height) }
                switch s["when"] as? String ?? "object" {
                case "change": rule.mode = .change
                case "color":
                    rule.mode = .color
                    if let hex = s["color"] as? String, let c = UInt32(hex.dropFirst(), radix: 16) { rule.color = (UInt8(c & 0xFF), UInt8((c >> 8) & 0xFF), UInt8((c >> 16) & 0xFF)) }
                default: rule.mode = .object
                }
                rule.tolerance = (s["tolerance"] as? NSNumber)?.intValue ?? 90
                rule.percent = (s["percent"] as? NSNumber)?.doubleValue ?? 4
                rule.delay = ((s["delay_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000
                rule.cooldown = ((s["cooldown_ms"] as? NSNumber)?.doubleValue ?? 250) / 1000
                rule.hold = ((s["hold_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000
                rule.window = ((s["within_ms"] as? NSNumber)?.doubleValue ?? 0) / 1000
                let keys = s["key"] as? String ?? ""
                let c = nums(s["click"])
                if !keys.isEmpty { (rule.key, rule.flags) = try Hands.keyCode(Hands.parse(keys)) }
                else if c.count == 2 { rule.click = CGPoint(x: o.x + v.minX + c[0] * v.width, y: o.y + v.minY + c[1] * v.height) }
                else { rule.aim = s["click_found"] as? Bool == true }
                rules.append(rule)
                keyNames.append(keys)
            }
        }
        let seconds = min(max(Double(number(args["seconds"]) ?? 30), 1), 300)
        let keep = raw["keep"] as? Bool ?? false
        var still: (area: CGRect, after: TimeInterval)?
        if let s = args["stop_still"] as? [String: Any], let area = rect(s["region"]) {
            still = (area, max(Double(number(s["ms"]) ?? 1500), 300) / 1000)
        }
        // 돌아가던 것이 그사이 스스로 멈췄으면 그 사실부터 알린다.
        var before = ""
        if let r = running, let why = r.ended {
            before = "앞서 돌려 둔 규칙은 이미 멈춰 있었다. 까닭: \(why)\n"
            await stopReflex(why)
        }
        if rules.isEmpty, let r = running {
            r.again()
        } else {
            // 규칙이 하나도 없으면 누르지 않고 지켜보기만 한다. 흘러가는 것을 기록 그림으로 받는다.
            try await ready()
            let bounds = CGRect(origin: .zero, size: display.bounds.size)
            // 규칙의 자리는 모두 기록 범위 안에 들어야 한다.
            // 기록할 범위를 따로 주면 그곳만 크게 남긴다.
            var view = rect(raw["view"]) ?? reflexView(display)
            for r in rules { view = view.union(r.area) }
            if let s = still { view = view.union(s.area) }
            view = view.intersection(bounds).integral
            if let r = running, r.display == display, r.view == view {
                r.set(rules, still: still)
            } else {
                await stopReflex("새 규칙으로 바꿈")
                let r = Reflex(display: display, view: view, idle: 45)
                r.unit = k
                r.set(rules, still: still)
                try await r.start()
                running = r
            }
            // 다시 쓸 수 있게 창 안의 비율로 적어 둔다.
            let o = display.bounds.origin
            func hex(_ c: (UInt8, UInt8, UInt8)) -> String { String(format: "#%02X%02X%02X", c.2, c.1, c.0) }
            reflexSaved = loaded != nil
            // 비율은 기록 범위가 아니라 창을 기준으로 적는다. 불러올 때도 창에 맞춰 편다.
            let window = windowView(display)
            reflexSpec = rules.enumerated().map { i, r in
                let view = window
                var s: [String: Any] = [
                    "region": [(r.area.minX - view.minX) / view.width, (r.area.minY - view.minY) / view.height, r.area.width / view.width, r.area.height / view.height],
                    "when": r.mode == .color ? "color" : r.mode == .change ? "change" : "object",
                    "tolerance": r.tolerance, "percent": r.percent, "delay_ms": r.delay * 1000, "cooldown_ms": r.cooldown * 1000, "hold_ms": r.hold * 1000, "within_ms": r.window * 1000,
                ]
                if r.drift != .zero { s["drift"] = [r.drift.minX / view.width, r.drift.minY / view.height, r.drift.width / view.width, r.drift.height / view.height] }
                if r.mode == .color { s["color"] = hex(r.color) }
                if let name = keyNames[safe: i], !name.isEmpty { s["key"] = name }
                if r.aim { s["click_found"] = true }
                if let p = r.click { s["click"] = [(p.x - o.x - view.minX) / view.width, (p.y - o.y - view.minY) / view.height] }
                return s
            }
        }
        // 지금 돌아가는 규칙에 이름을 붙여 저장한다.
        var savedNote = try saveReflex(raw)
        // 이 프로그램에 저장해 둔 규칙이 있는데 새로 만들어 돌리고 있으면, 있다는 사실을 알린다.
        if loaded == nil, !rawRules.isEmpty, !reflexSaved, savedNote.isEmpty {
            let all = savedReflexes(front?.localizedName ?? "")
            if !all.isEmpty {
                savedNote = "\n이 프로그램에 저장해 둔 규칙이 있다(load 로 부른다): " + all.sorted { $0.key < $1.key }.map { "'\($0.key)'" + (($0.value["about"] as? String).map { $0.isEmpty ? "" : " — \($0)" } ?? "") }.joined(separator: " / ")
            }
        }
        if let name = loaded { savedNote += "\n저장해 둔 '\(name)' 의 규칙 \(rules.count)개를 불러와 돌리고 있다." }
        guard let reflex = running else { throw Failure("규칙을 돌리지 못했다.") }
        let started = Date()
        reflexFacts = (front?.processIdentifier, voiceCount, started)
        let mine = frontWindow()?.id
        let voice = voiceCount
        if let keys = args["start_key"] as? String, !keys.isEmpty { try await hands.press(Hands.parse(keys)) }
        onStep(rules.isEmpty && loaded == nil ? "지켜보는 중" : "빠르게 지켜보며 누르는 중")
        reflexWatch?.cancel()
        reflexWatch = nil
        while reflex.ended == nil, Date().timeIntervalSince(started) < seconds {
            try? await Task.sleep(for: .milliseconds(80))
            reflex.touch()
            if Task.isCancelled { await stopReflex("사용자가 멈춤") }
            else if let why = reflexShouldStop() { await stopReflex(why) }
        }
        try Task.checkCancellation()
        let text = reflex.summary()
        let film = reflex.film().flatMap(Eyes.jpeg)
        // 점검: 기록 그림을 파일로도 남긴다.
        if let dir = ProcessInfo.processInfo.environment["LIPSYNC_REFLEX_DUMP"], let film, let data = Data(base64Encoded: film) {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? data.write(to: URL(filePath: dir).appending(path: "\(Int(Date().timeIntervalSince1970)).jpg"))
        }
        if reflex.ended == nil, keep {
            // 비서가 결과를 보고 다음 것을 정하는 동안에도 규칙은 돈다. 멈춰야 할 일은 여기서 계속 살핀다.
            reflexWatch = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(80))
                    guard let self, !Task.isCancelled, let r = self.running else { return }
                    if r.ended != nil { return }
                    if let why = self.reflexShouldStop() { await r.stop(why); return }
                }
            }
        } else if reflex.ended == nil {
            await stopReflex("정한 시간이 다 됨")
        }
        // 사용자가 손을 대서 멈춘 것이면 손을 뗄 때까지 기다린다. 바로 돌아가면 다음 조작이 마우스를 도로 가져간다.
        var fact = ""
        if hands.lastUserPress > started {
            onStep(PanelModel.yielding)
            fact = try await standBy(mine: mine, voice: voice).map { "\n" + $0 } ?? ""
        }
        if !keep { await eyes.settle() }
        let o = try await observe(display)
        let ended = reflex.ended.map { "\n끝난 까닭: \($0)" } ?? ""
        let note = film == nil ? "" : "\n둘째 그림은 그동안의 기록이다. 시간 차례로 놓았고, 노란 네모는 그때 움직인 규칙의 자리다. 첫째 그림이 지금 화면이다."
        return Report(text: before + text + (text.contains("끝난 까닭") ? "" : ended) + savedNote + fact + note + "\n\n" + o.text, image: o.image, film: film)
    }

    func act(_ args: [String: Any]) async throws -> Report {
        // 좌표는 모델이 마지막으로 본 그림 기준이다. 조작하는 사이 화면을 다시 보아도 흔들리지 않게 먼저 바꿔 둔다.
        var steps = (plain(args["steps"] ?? []) as? [[String: Any]]) ?? []
        let voice = voiceCount
        actVoice = voice
        askedByUser = args["asked"] as? Bool ?? false
        let before = frontWindow()?.id
        // 조작과 조작 사이에 사용자가 다른 창으로 옮겨 갔으면, 비서의 창은 지난번에 쓰던 창이다.
        var mine = hands.lastUserPress > seenAt ? (myWindow ?? before) : before
        let known = choices()
        let knownApp = scene.pid
        let wasWritten = canvas ? written : []
        var view = shot?.display ?? frontDisplay()
        touched = nil
        cleared = false
        approved = []
        var log: [String] = []
        var failed = false
        // 모델이 되돌릴 수 없다고 적은 묶음은 하나도 실행하기 전에 승인을 받는다.
        if let risk = (args["risky"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) {
            do { try await confirm(risk, said: true); cleared = true } catch let e as Failure {
                log.append("실행하지 않음: \(e.localizedDescription)")
                failed = true
                steps = []
            }
        }
        for (i, s) in steps.enumerated() {
            try Task.checkCancellation()
            if voiceCount != voice {
                log.append("\(i + 1)번부터 실행하지 않음: 사용자가 새로 말했다. 이어서 전달되는 말을 확인한다.")
                break
            }
            do {
                let begin = Date()
                let held = frontWindow()
                let open = Set(windows().map(\.id))
                let done = try await run(s)
                let ran = Date()
                // 새 창이 앞에 나왔으면 그 창의 모니터를, 아니면 방금 손댄 모니터를 본다.
                let now = frontWindow()
                if let now, now.id != before, let d = Display.holding(now.frame) { view = d } else if let touched { view = touched }
                eyes.watch(now.flatMap { Display.holding($0.frame) == view ? $0.frame : nil }, on: view)
                if i < steps.count - 1 { await eyes.settle(quiet: 0.08, first: 0.08, limit: 0.5) }
                trace(String(format: "%@: 실행 %.2f초, 대기 %.2f초", done, ran.timeIntervalSince(begin), Date().timeIntervalSince(ran)))
                log.append("\(i + 1). 완료 \(done)")
                // 기다리기처럼 창을 바꿀 수 없는 단계 뒤에 앞 창이 달라졌으면 비서가 한 일이 아니다. 그대로 두어 다음 입력이 막히게 한다.
                if !["wait", "point", "scroll"].contains(s["action"] as? String ?? "") {
                    seenApp = front?.processIdentifier
                    mine = frontWindow()?.id
                    myWindow = mine
                    actedAt = Date()
                }
                // 닫고 나면 탭과 창의 자리가 밀린다. 안 보고 이어 가면 엉뚱한 것을 닫는다.
                if i < steps.count - 1, closes(s) {
                    log.append("\(i + 2)번부터 실행하지 않음: 닫은 뒤에는 자리가 바뀐다. 새 화면에서 다음 대상을 확인하고 이어 간다.")
                    break
                }
                // 누른 자리가 다른 창이어서 앞 창이 바뀌었으면, 모델이 보지 못한 창에 이어서 입력하게 된다.
                // 누르기가 새로 띄운 창(대화 상자, 팝업)이나, 앞 창이 닫혀서 드러난 창은 모델이 알고 한 것이라 막지 않는다.
                if i < steps.count - 1, s["action"] as? String == "click", let held, let now = frontWindow(), now.id != held.id, open.contains(now.id),
                   windows().contains(where: { $0.id == held.id }) {
                    log.append("\(i + 2)번부터 실행하지 않음: 방금 누르기로 앞 창이 '\(held.title)' 에서 '\(now.title)' (으)로 바뀌었다. 새 화면에서 어느 창인지 확인하고 이어 간다.")
                    break
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch is Moved where i > 0 {
                // 앞 단계가 화면을 바꿔서 누르지 않은 것이다. 잘못된 것은 없으니 실패로 적지 않는다.
                log.append("\(i + 1)번부터 실행하지 않음: 앞 단계로 그 자리의 화면이 바뀌었다. 새 화면을 보고 다음을 정한다.")
                break
            } catch {
                log.append("\(i + 1). 실패: \(error.localizedDescription)")
                failed = true
                break
            }
        }
        if hands.lastUserPress > seenAt {
            onStep(PanelModel.yielding)
            if let fact = try await standBy(mine: mine, voice: voice) { log.append(fact) }
        }
        await eyes.settle()
        try Task.checkCancellation()
        // 창이 늦게 뜨는 앱이 있어 한 번 더 확인한다.
        if let now = frontWindow(), now.id != before, let d = Display.holding(now.frame) { view = d }
        let o = try await observe(view)
        if scene.pid == knownApp, !known.isEmpty {
            let fresh = choices().filter { !known.contains($0) }
            // 화면이 통째로 바뀌었으면 전부 새것이라 짚어 줄 것이 없다.
            if (1...12).contains(fresh.count) {
                log.append("방금 새로 나타난 것: " + fresh.map { "'\($0)'" }.joined(separator: ", ") + ". 시킨 일의 목적에 도움이 되는지 살핀다.")
            }
            // 같은 자리의 글자가 달라졌으면 조작이 무엇을 바꿨는지 알 수 있는 사실이다. 뜻은 모델이 읽는다.
            let turned = written.compactMap { now -> String? in
                guard let old = wasWritten.first(where: { abs($0.box.midX - now.box.midX) < 14 && abs($0.box.midY - now.box.midY) < 8 }),
                      old.text.count <= 24, now.text.count <= 24,
                      // 글자를 잘못 읽어 흔들리는 것은 빼고, 숫자가 달라진 것만 알린다.
                      old.text.filter(\.isNumber) != now.text.filter(\.isNumber) else { return nil }
                return "'\(old.text)' → '\(now.text)'"
            }
            if (1...14).contains(turned.count) {
                log.append("같은 자리에서 달라진 숫자: " + turned.joined(separator: ", ") + ". 조작이 바꾼 것인지, 저절로 움직이는 값인지 가려 본다.")
            }
        }
        log += approved.map { "승인을 받아 실행함: \($0)" }
        return Report(text: log.joined(separator: "\n") + "\n\n[현재 화면]\n" + o.text, image: o.image, failed: failed, place: await place())
    }

    /// 모델을 거치지 않는 즉시 스크롤.
    func quickScroll(down: Bool) async throws {
        let d = frontDisplay()
        try await hands.scroll(at: center(of: d), dx: 0, dy: (down ? -1 : 1) * d.bounds.height * 0.6)
    }

    private func center(of d: Display) -> CGPoint {
        let r = windows().first { Display.holding($0.frame) == d }?.frame.intersection(d.bounds) ?? d.bounds
        return CGPoint(x: r.midX, y: r.midY)
    }

    // MARK: - 지켜보기

    /// 사용자가 직접 해 보이는 것을 지켜본 기록. 무엇을 눌렀고 화면이 어떻게 바뀌었는지만 사실대로 적는다. 뜻은 모델이 읽는다.
    private final class Witness {
        let began = Date()
        var lines: [String] = []
        /// 이름을 알 수 없는 자리를 눌렀을 때, 그 둘레를 찍은 그림.
        var crops: [CGImage] = []
        var monitor: Any?
        /// 단축키가 아닌 글쇠는 내용을 남기지 않고 몇 번 눌렀는지만 센다.
        var typed = 0
        var down: CGPoint?
        var lastScroll = Date.distantPast
        var known: [String] = []
        var window = ""
        var result: Task<Void, Never>?
    }
    private var witness: Witness?
    var watching: Bool { witness != nil }

    func watchStart() async -> Report {
        if witness != nil { return Report(text: "이미 지켜보는 중이다.") }
        let w = Witness()
        witness = w
        _ = try? await observe()
        w.known = choices()
        w.window = "\(scene.app) / \(scene.window)"
        w.lines.append("0초 시작. 앞 창: \(w.window)")
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .keyDown, .scrollWheel]
        w.monitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] e in
            guard e.cgEvent?.getIntegerValueField(.eventSourceUserData) != Hands.mark, let at = e.cgEvent?.location else { return }
            let (type, code, flags) = (e.type, e.type == .keyDown ? e.keyCode : 0, e.modifierFlags)
            MainActor.assumeIsolated { self?.witnessed(type, at: at, code: code, flags: flags) }
        }
        await showStart()
        return Report(text: "지켜보기 시작. 사용자가 다 했다고 할 때까지 조작하지 않는다. 지금은 짧게만 답하고 마친다.")
    }

    /// 지켜보는 중에 들린 말. 그 순간의 동작과 나란히 적어 둔다.
    func watchHeard(_ text: String) {
        guard let w = witness else { return }
        flushTyped(w)
        note(w, "사용자의 말: \(text)")
    }

    func watchStop() async throws -> Report {
        guard let w = witness else { return Report(text: "지켜보고 있지 않았다.", failed: true) }
        if let m = w.monitor { NSEvent.removeMonitor(m) }
        flushTyped(w)
        await w.result?.value
        witness = nil
        let shown = await showStop()
        let o = try await observe()
        var text = "[사용자가 직접 한 것. 앱이 본 사실만 적었다. 좌표는 화면 그림 기준이다]\n" + w.lines.joined(separator: "\n")
        text += "\n\n글로 입력한 내용은 기록하지 않았다. 화면에 남은 결과로 읽는다."
        if !w.crops.isEmpty { text += "\n붙인 그림은 이름을 알 수 없던 자리를 눌렀을 때 그 둘레를 찍은 것이다. 번호는 기록의 '그림 #' 과 같고, 누른 자리는 가운데 동그라미다." }
        text += "\n\n[지금 화면]\n" + o.text
        if let s = shown {
            text += "\n\n[누른 때와 그 순간의 화면] 시각은 지켜보기 시작부터의 초다. 붙인 기록 그림에 사용자가 누른 순간의 화면이 시간 차례로 있다. 무엇이 어디에 보일 때 눌렀는지를 거기서 읽는다.\n" + s.text
        }
        return Report(text: text, image: Self.sheet(w.crops) ?? o.image, film: shown?.film)
    }

    private func note(_ w: Witness, _ s: String) {
        guard w.lines.count < 140 else { return }
        w.lines.append(String(format: "%.0f초 ", Date().timeIntervalSince(w.began)) + s)
    }

    private func flushTyped(_ w: Witness) {
        if w.typed > 0 { note(w, "글쇠로 \(w.typed)번 입력") }
        w.typed = 0
    }

    private func witnessed(_ type: NSEvent.EventType, at p: CGPoint, code: UInt16, flags: NSEvent.ModifierFlags) {
        guard let w = witness, let d = Display.containing(p) else { return }
        let k = d.pointsPerPixel
        let spot = CGPoint(x: (p.x - d.bounds.minX) / k, y: (p.y - d.bounds.minY) / k)
        let here = "(\(Int(spot.x)),\(Int(spot.y)))"
        switch type {
        case .leftMouseDown, .rightMouseDown:
            flushTyped(w)
            w.down = p
            let slot = w.lines.count
            note(w, "\(type == .rightMouseDown ? "오른쪽 누름" : "누름") \(here)")
            guard w.lines.count > slot else { return }
            Task {
                // 누른 직후라 화면은 아직 누르기 전 모습에 가깝다. 바뀌기 전에 그림부터 찍어 둔다.
                let crop = try? await eyes.shot(d, region: CGRect(x: max(0, spot.x - 160), y: max(0, spot.y - 100), width: 320, height: 200))
                if veiled(at: p) {
                    w.lines[slot] += " (가려 둔 창 안)"
                    return
                }
                let under = await elements.hit(p)
                var names = under?.secure == true ? ["(비밀번호 입력란)"] : (under?.names ?? []).filter { !$0.isEmpty }
                if names.isEmpty {
                    let area = CGRect(x: max(0, spot.x - 130), y: max(0, spot.y - 50), width: 260, height: 100)
                    names = await readText(d, area).sorted { hypot($0.box.midX - spot.x, $0.box.midY - spot.y) < hypot($1.box.midX - spot.x, $1.box.midY - spot.y) }.prefix(3).map(\.text)
                    if w.crops.count < 8, let c = crop {
                        w.crops.append(c.image)
                        w.lines[slot] += " 그림 #\(w.crops.count)"
                    }
                    if !names.isEmpty { w.lines[slot] += " 둘레에 적힌 글: " + names.map { "'\($0)'" }.joined(separator: ", ") }
                } else {
                    w.lines[slot] += " " + names.prefix(3).map { "'\($0)'" }.joined(separator: ", ")
                }
            }
            after(w)
        case .leftMouseUp:
            if let from = w.down, hypot(p.x - from.x, p.y - from.y) > 12 {
                let a = CGPoint(x: (from.x - d.bounds.minX) / k, y: (from.y - d.bounds.minY) / k)
                note(w, "끌기 (\(Int(a.x)),\(Int(a.y))) → \(here)")
                after(w)
            }
            w.down = nil
        case .keyDown:
            let held = [(NSEvent.ModifierFlags.command, "cmd"), (.control, "ctrl"), (.option, "alt"), (.shift, "shift")].filter { flags.contains($0.0) }.map(\.1)
            let name = Hands.keyName(code) ?? ""
            let special = ["return", "tab", "esc", "delete", "forwarddelete", "up", "down", "left", "right", "home", "end", "pageup", "pagedown"].contains(name) || name.hasPrefix("f") && name.count > 1
            // 글의 내용은 남기지 않는다. 단축키와 기능 글쇠만 이름으로 적는다.
            // alt 는 특수 문자를 넣을 때도 쓰므로 글 입력으로 본다.
            if !name.isEmpty, special || held.contains("cmd") || held.contains("ctrl") {
                flushTyped(w)
                note(w, "글쇠 " + (held + [name]).joined(separator: "+"))
                after(w)
            } else {
                w.typed += 1
            }
        case .scrollWheel:
            if Date().timeIntervalSince(w.lastScroll) > 1.5 { note(w, "스크롤 \(here)") }
            w.lastScroll = Date()
        default: break
        }
    }

    /// 동작이 잠잠해지면 화면에서 달라진 것을 적는다.
    private func after(_ w: Witness) {
        w.result?.cancel()
        w.result = Task {
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, witness === w, (try? await observe()) != nil else { return }
            let now = choices()
            let fresh = now.filter { !w.known.contains($0) }
            let place = "\(scene.app) / \(scene.window)"
            var s: [String] = []
            if place != w.window { s.append("앞 창이 \(place) (으)로 바뀜") }
            if (1...12).contains(fresh.count) { s.append("새로 나타난 것: " + fresh.map { "'\($0)'" }.joined(separator: ", ")) }
            else if fresh.count > 12 { s.append("화면이 크게 바뀜") }
            if !s.isEmpty { note(w, "  ⇒ " + s.joined(separator: ". ")) }
            w.known = now
            w.window = place
        }
    }

    /// 여러 장의 작은 그림을 번호를 붙여 한 장으로 모은다.
    private static func sheet(_ crops: [CGImage]) -> String? {
        guard !crops.isEmpty else { return nil }
        let (cw, ch, cols) = (320, 200, crops.count > 1 ? 2 : 1)
        let rows = (crops.count + cols - 1) / cols
        let image = NSImage(size: NSSize(width: cw * cols, height: ch * rows))
        image.lockFocus()
        NSColor.black.setFill()
        NSRect(x: 0, y: 0, width: cw * cols, height: ch * rows).fill()
        for (i, c) in crops.enumerated() {
            let r = NSRect(x: (i % cols) * cw, y: (rows - 1 - i / cols) * ch, width: cw, height: ch)
            NSImage(cgImage: c, size: r.size).draw(in: r.insetBy(dx: 1, dy: 1))
            NSColor.systemRed.setStroke()
            let ring = NSBezierPath(ovalIn: NSRect(x: r.midX - 14, y: r.midY - 14, width: 28, height: 28))
            ring.lineWidth = 2
            ring.stroke()
            let label = NSAttributedString(string: " #\(i + 1) ", attributes: [.font: NSFont.boldSystemFont(ofSize: 15), .foregroundColor: NSColor.white, .backgroundColor: NSColor.systemRed])
            label.draw(at: NSPoint(x: r.minX + 4, y: r.maxY - 22))
        }
        image.unlockFocus()
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return Eyes.jpeg(cg)
    }

    /// 누르려던 자리의 모습이 모델이 본 것과 달라졌다.
    private struct Moved: LocalizedError {
        var errorDescription: String? { "그 자리의 화면이 바뀌었습니다. 새 화면을 보고 다시 정한다." }
    }

    // MARK: - 한 단계

    private func run(_ s: [String: Any]) async throws -> String {
        if ["click", "point", "menu", "type", "key", "scroll", "drag"].contains(s["action"] as? String ?? ""), frontWindow()?.hidden == true {
            throw Failure("앞 창은 사용자가 보지 말라고 가려 둔 창이다. 조작하지 않는다. 일할 창을 먼저 앞으로 가져온다.")
        }
        onStep(summary(s))
        let declared = (s["risky"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        func bundle(of pid: pid_t?) -> String? { pid.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier } }
        /// 승인으로도 풀리지 않는 일이면 여기서 끝낸다.
        func refuse(_ why: String?) throws {
            if let why { throw Failure("차단됨: \(why)." + Guard.refusal) }
        }
        switch s["action"] as? String {
        case "click":
            let right = s["button"] as? String == "right"
            var (p, label) = try await locate(s)
            let under = await elements.hit(p)
            let names = (under?.names ?? []) + writtenNear(s) + [label, s["name"] as? String ?? ""].filter { !$0.isEmpty }
            try refuse(Guard.forbidden(click: names, bundle: bundle(of: under?.pid) ?? front?.bundleIdentifier ?? ""))
            if let risk = declared ?? (right ? nil : Guard.click(names: names, bundle: front?.bundleIdentifier ?? "")) {
                try await confirm(risk, said: declared != nil)
                // 승인을 기다리는 사이 화면이 바뀌었을 수 있다.
                p = try await locate(s).point
            }
            if under?.pid == getpid() { throw Failure("비서의 상태 바에 가려진 자리입니다.") }
            touched = Display.containing(p)
            clearWay(p)
            onPoint(p)
            if !dryRun { try await ready(); try await hands.click(p, right: right, count: Int(number(s["count"]) ?? 1)) }
            return "click '\(label.isEmpty ? names.first ?? "이름 없음" : label)'"
        case "point":
            let (p, label) = try await locate(s, strict: false)
            touched = Display.containing(p)
            onNote(p, s["text"] as? String ?? label)
            return "point"
        case "menu":
            guard let app = front else { throw Failure("앞쪽 앱이 없습니다.") }
            let path = s["path"] as? String ?? ""
            let item = try await elements.menuItem(pid: app.processIdentifier, path: path)
            guard item.enabled else { throw Failure("'\(item.path)' 메뉴는 지금 쓸 수 없습니다.") }
            try refuse(Guard.forbidden(click: [item.path.components(separatedBy: " > ").last ?? ""], bundle: app.bundleIdentifier ?? ""))
            if let risk = declared ?? Guard.click(names: [item.path.components(separatedBy: " > ").last ?? ""], bundle: app.bundleIdentifier ?? "") {
                try await confirm(risk, said: declared != nil)
            }
            if !dryRun { try await ready(); try await elements.press(item) }
            return "menu \(item.path)"
        case "type":
            let text = s["text"] as? String ?? ""
            let bundle = front?.bundleIdentifier ?? ""
            if await elements.focusIsSecure() { throw Failure("비밀번호 입력란입니다. 사용자가 직접 입력해야 합니다.") }
            try refuse(Guard.forbidden(text: text, bundle: bundle))
            if let risk = declared ?? Guard.text(text, bundle: bundle) { try await confirm(risk, said: declared != nil) }
            if !dryRun {
                try await ready()
                try await hands.type(text, softBreaks: Guard.isMessenger(bundle), check: guardInput)
            }
            return "type \(text.count)자"
        case "key":
            let combo = Hands.parse(s["keys"] as? String ?? "")
            try refuse(Guard.forbidden(key: Set(combo), bundle: front?.bundleIdentifier ?? ""))
            if let risk = declared ?? Guard.key(Set(combo), bundle: front?.bundleIdentifier ?? "") { try await confirm(risk, said: declared != nil) }
            if !dryRun { try await ready(); try await hands.press(combo) }
            return "key \(combo.joined(separator: "+"))"
        case "scroll":
            let view = shot?.display ?? frontDisplay()
            let p = s["target"] == nil && s["x"] == nil ? center(of: view) : try await locate(s, strict: false).point
            touched = Display.containing(p)
            let size = (number(s["amount"]) ?? 0.7) * view.bounds.height
            let d = s["direction"] as? String ?? "down"
            let (dx, dy): (CGFloat, CGFloat) = switch d {
            case "up": (0, size)
            case "left": (size, 0)
            case "right": (-size, 0)
            default: (0, -size)
            }
            if !dryRun { try await ready(); try await hands.scroll(at: p, dx: dx, dy: dy) }
            return "scroll \(d)"
        case "drag":
            if let declared { try await confirm(declared, said: true) }
            let a = try await locate(s, strict: false).point
            guard let x = number(s["to_x"]), let y = number(s["to_y"]) else { throw Failure("drag 에 to_x, to_y 가 없습니다.") }
            let b = try screenPoint(x, y)
            touched = Display.containing(b)
            clearWay(a)
            clearWay(b)
            if !dryRun { try await ready(); try await hands.drag(from: a, to: b) }
            return "drag"
        case "open_app":
            return try await openApp(s["name"] as? String ?? "")
        case "open_url":
            let raw = s["url"] as? String ?? ""
            guard let url = URL(string: raw.contains("://") ? raw : "https://" + raw), ["http", "https"].contains(url.scheme) else {
                throw Failure("웹 주소만 열 수 있습니다.")
            }
            if !dryRun {
                let old = frontWindow().map { "\($0.id)\($0.title)" }
                NSWorkspace.shared.open(url)
                try await waitForPage(after: old)
            }
            return "open_url \(url.host() ?? "")"
        case "open_file":
            let url = try openFile(s["path"] as? String ?? "")
            if !dryRun {
                let old = frontWindow().map { "\($0.id)\($0.title)" }
                guard NSWorkspace.shared.open(url) else { throw Failure("파일을 열지 못했습니다: \(url.lastPathComponent)") }
                try await waitForPage(after: old)
            }
            return "open_file \(url.lastPathComponent)"
        case "wait":
            try await Task.sleep(for: .milliseconds(Int(number(s["ms"]) ?? 500)))
            return "wait"
        default:
            throw Failure("모르는 동작입니다.")
        }
    }

    private func place() async -> [String: String]? {
        guard !dryRun, let app = front, frontWindow()?.hidden != true, veiledApps[app.bundleIdentifier ?? ""] == nil else { return nil }
        let d = await elements.document(pid: app.processIdentifier)
        return ["app": app.localizedName ?? "", "window": d.window, "document": d.document]
    }

    /// 문서와 폴더만 연다. 실행되는 파일은 열지 않는다.
    private func openFile(_ raw: String) throws -> URL {
        let url = URL(filePath: (raw as NSString).expandingTildeInPath).resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw Failure("그 자리에 파일이 없습니다. 옮겼거나 이름이 바뀌었을 수 있습니다: \(url.lastPathComponent)")
        }
        let type = try url.resourceValues(forKeys: [.contentTypeKey]).contentType
        let runs: [UTType] = [.executable, .script, .application, .diskImage]
        let blocked: Set = ["command", "tool", "terminal", "workflow", "pkg", "mpkg", "mobileconfig", "shortcut", "jar", "webloc", "inetloc", "fileloc", "scpt", "action", "prefpane"]
        if blocked.contains(url.pathExtension.lowercased()) || runs.contains(where: { type?.conforms(to: $0) == true }) {
            throw Failure("실행되는 파일은 열지 않습니다: \(url.lastPathComponent)")
        }
        return url
    }

    private func closes(_ s: [String: Any]) -> Bool {
        guard s["action"] as? String == "key" else { return false }
        let combo = Set(Hands.parse(s["keys"] as? String ?? ""))
        return combo.contains("cmd") && combo.contains("w")
    }

    /// said: 비서가 스스로 되돌릴 수 없다고 적은 일이다. 앱의 규칙이 잡아낸 것은 사용자가 시킨 일로 치지 않는다.
    private func confirm(_ what: String, said: Bool) async throws {
        if cleared { return }
        // 고르기와 확인 단추, 여러 번에 나눠 하는 한 묶음처럼 조작 여러 번에 걸쳐 끝나는 일은, 비서가 승인받은 글을 그대로 다시 적으면 한 번만 묻는다.
        // 마지막으로 그 글을 쓴 때부터 잰다. 오래 끊겼다가 다시 하는 일은 다시 묻는다.
        if said, let last = lastApproval, last.what == what, Date().timeIntervalSince(last.at) < 180 {
            lastApproval = (what, Date())
            return
        }
        guard await approve(what, said && askedByUser && !Guard.pays(what)) else { throw Failure("사용자가 승인하지 않았습니다: \(what). 다시 시도하지 않는다.") }
        approved.append(what)
        if said { lastApproval = (what, Date()) }
        try Task.checkCancellation()
    }

    private func locate(_ s: [String: Any], strict: Bool = true) async throws -> (point: CGPoint, label: String) {
        if let n = number(s["target"]).map({ Int($0) }) {
            guard scene.items.indices.contains(n - 1) else { throw Failure("[\(n)] 요소가 없습니다.") }
            let item = scene.items[n - 1]
            guard let now = await elements.currentFrame(item) else { throw Failure("[\(n)] 요소가 사라졌거나 바뀌었습니다.") }
            let seen = now.intersection(shot?.display.bounds ?? Display.main.bounds)
            guard seen.width > 2, seen.height > 2 else { throw Failure("[\(n)] 요소가 화면 밖에 있습니다.") }
            // 일부가 가려진 요소는 처음에 보이던 부분을 누른다.
            let moved = CGPoint(x: now.midX, y: now.midY)
            let visible = item.frame.intersection(now)
            let p = visible.width > 4 && visible.height > 4 ? CGPoint(x: visible.midX, y: visible.midY) : moved
            if veiled(at: p) { throw Failure("[\(n)] 요소를 사용자가 가려 둔 창이 덮고 있다. 누르지 않는다.") }
            if strict, let under = await elements.hit(p), under.pid != item.pid, under.pid != getpid() {
                throw Failure("[\(n)] 요소를 다른 창이 가리고 있습니다.")
            }
            return (p, item.name)
        }
        guard let x = number(s["x"]), let y = number(s["y"]) else { throw Failure("target 이나 x, y 가 필요합니다.") }
        var p = try screenPoint(x, y)
        // 움직이는 것은 모델이 본 자리에 이미 없다. 본 모습을 지금 화면에서 다시 찾아 그 자리를 누른다.
        let moving = s["moving"] as? Bool == true
        if moving, let shot {
            let lost = Failure("움직이던 것을 지금 화면에서 찾지 못했다. 사라졌거나 모습이 달라졌을 수 있다. 새 화면을 보고 다시 정한다.")
            if let z = zoom, let seen = near {
                // 앞 창만 크게 본 그림이 있으면 그것으로 견준다. 작은 것도 무늬가 살아 있어 잘 찾는다.
                let area = CGRect(origin: z.origin, size: CGSize(width: z.size.width / z.scale, height: z.size.height / z.scale))
                let now = try await eyes.shot(shot.display, region: area)
                let from = CGPoint(x: (x - z.origin.x) * z.scale, y: (y - z.origin.y) * z.scale)
                let found = now.image.width == seen.width
                    ? Lens.follow(seen, now.image, from: from, within: CGRect(x: 0, y: 0, width: seen.width, height: seen.height), half: 24) : nil
                // 점검할 때는 견준 두 그림과 결과를 남겨, 기준을 그림으로 다시 따져 볼 수 있게 한다.
                if let dir = ProcessInfo.processInfo.environment["LIPSYNC_FOLLOW_DUMP"] {
                    let stamp = Int(Date().timeIntervalSince1970 * 10) % 1_000_000
                    for (name, image) in [("seen", seen), ("now", now.image)] {
                        if let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                            try? data.write(to: URL(filePath: dir).appending(path: "\(stamp)-\(name).png"))
                        }
                    }
                    NSLog("움직이는 것 찾기 %d: 본 자리 (%.0f, %.0f) → %@", stamp, from.x, from.y,
                          found.map { String(format: "(%.0f, %.0f) 다름 %.1f 다른 곳 %.1f 무늬 %.1f %@", $0.point.x, $0.point.y, $0.off, $0.rest, $0.detail, Lens.trusts($0) ? "누름" : "누르지 않음") } ?? "견주지 못함")
                }
                guard let hit = found, Lens.trusts(hit) else { throw lost }
                p = try screenPoint(z.origin.x + hit.point.x / z.scale, z.origin.y + hit.point.y / z.scale)
            } else {
                let d = shot.display.bounds, k = shot.display.pointsPerPixel
                let frame = (frontWindow()?.frame ?? d).intersection(d)
                let within = CGRect(x: (frame.minX - d.minX) / k, y: (frame.minY - d.minY) / k, width: frame.width / k, height: frame.height / k)
                let now = try await eyes.shot(shot.display)
                guard let hit = Lens.follow(shot.image, now.image, from: CGPoint(x: x, y: y), within: within), Lens.trusts(hit) else { throw lost }
                p = try screenPoint(hit.point.x, hit.point.y)
            }
        }
        if veiled(at: p) { throw Failure("그 자리는 사용자가 보지 말라고 가려 둔 창이다. 누르지 않는다.") }
        if strict, !moving, let shot {
            let now = try await eyes.shot(shot.display)
            let spot = CGPoint(x: x, y: y)
            let still: Bool
            if Lens.difference(shot.image, now.image, around: spot) <= 24 {
                still = true
            } else if canvas, frontWindow()?.title == scene.window || scene.window.isEmpty {
                // 게임처럼 쉬지 않고 움직이는 자리는 늘 다르게 보인다. 지금도 움직이는 중이면 바뀐 것으로 치지 않는다.
                try await Task.sleep(for: .milliseconds(120))
                let later = try await eyes.shot(shot.display)
                if Lens.difference(now.image, later.image, around: spot) > 3 {
                    still = true
                } else {
                    // 화면은 달라졌어도 누르려던 글자가 그 자리에 있으면 누른다.
                    still = await stillWritten(s["name"] as? String ?? "", at: spot, on: shot.display)
                }
            } else {
                still = false
            }
            if !still {
                throw Moved()
            }
        }
        if strict, scene.pid != 0, let under = await elements.hit(p), under.pid != scene.pid, under.pid != getpid() {
            let owner = NSRunningApplication(processIdentifier: under.pid)?.localizedName ?? "다른 앱"
            // 메뉴 막대와 알림처럼 시스템이 띄운 것은 눌러도 된다.
            let system = ["Dock", "제어 센터", "Control Center", "SystemUIServer", "알림 센터", "Notification Center", "WindowServer"].contains(owner)
            if !system, s["app"] as? String != owner {
                throw Failure("그 자리는 \(scene.app) 이 아니라 '\(owner)' 창이다. 정말 그 창을 누르려면 app 에 '\(owner)' 를 적는다.")
            }
        }
        return (p, s["name"] as? String ?? "")
    }

    private func screenPoint(_ x: CGFloat, _ y: CGFloat) throws -> CGPoint {
        let display = shot?.display ?? .main
        let d = display.bounds, k = display.pointsPerPixel
        let p = CGPoint(x: d.minX + x * k, y: d.minY + y * k)
        guard d.contains(p) else { throw Failure("좌표가 모니터 \(display.number) 밖입니다.") }
        return p
    }

    /// 새 페이지의 제목이 나타나고 잠시 그대로일 때까지 기다린다.
    private func waitForPage(after old: String?) async throws {
        let deadline = Date().addingTimeInterval(5)
        var last = old, since = Date()
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(80))
            let now = frontWindow().map { "\($0.id)\($0.title)" }
            if now != last { last = now; since = Date() }
            if now != old, Date().timeIntervalSince(since) > 0.9 { return }
        }
    }

    /// 띄어쓰기와 문장 부호를 빼고 견준다. "쿠키런 크럼블"과 "쿠키런: 크럼블"은 같은 앱이다.
    static func appKey(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    static func installedApps() -> [URL] {
        let folders = ["/Applications", "/System/Applications", "/Applications/Utilities", "/System/Applications/Utilities",
                       NSHomeDirectory() + "/Applications", "/System/Library/CoreServices"]
        return folders.flatMap { f in
            ((try? FileManager.default.contentsOfDirectory(atPath: f)) ?? []).filter { $0.hasSuffix(".app") }.map { URL(filePath: f).appending(path: $0) }
        }
    }

    static func appNames(_ u: URL) -> [String] {
        [u.deletingPathExtension().lastPathComponent, FileManager.default.displayName(atPath: u.path).replacingOccurrences(of: ".app", with: "")]
            .map(appKey).filter { !$0.isEmpty }
    }

    private func findApp(_ name: String) -> URL? {
        let key = Self.appKey(name)
        guard !key.isEmpty else { return nil }
        let open = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        return open.first { Self.appKey($0.localizedName ?? "") == key || $0.bundleURL.map { Self.appNames($0).contains(key) } == true }?.bundleURL
            ?? Self.installedApps().first { Self.appNames($0).contains(key) }
    }

    private func openApp(_ name: String) async throws -> String {
        guard let url = findApp(name) else { throw Failure("'\(name)' 앱을 찾지 못했습니다.") }
        if dryRun { return "open_app \(url.lastPathComponent)" }
        // 사용자가 방금 직접 쓴 창에서 앞자리를 뺏지 않는다. 손을 뗄 때까지 기다린 뒤 화면을 다시 보게 한다.
        if hands.lastUserPress > seenAt {
            onStep(PanelModel.yielding)
            let fact = try await standBy(mine: frontWindow()?.id, voice: voiceCount)
            throw Failure(fact ?? "사용자가 새로 말했다. 이어서 전달되는 말을 확인한다.")
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        for _ in 0..<60 where NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
            try await Task.sleep(for: .milliseconds(50))
        }
        return "open_app \(app.localizedName ?? name)"
    }

    /// 상태 바에 보여 줄 진행 상황.
    private func summary(_ s: [String: Any]) -> String {
        let item = number(s["target"]).map { Int($0) - 1 }.flatMap { scene.items.indices.contains($0) ? scene.items[$0].name : nil }
        let what = [item, s["name"] as? String].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        return switch s["action"] as? String {
        case "click": "누르는 중 \(what)"
        case "point": "알려 주는 중 \(what)"
        case "type": "입력하는 중 \((s["text"] as? String ?? "").prefix(30))"
        case "menu": "메뉴 실행 중 \(s["path"] as? String ?? "")"
        case "key": "단축키 \(s["keys"] as? String ?? "")"
        case "scroll": "스크롤하는 중"
        case "drag": "끌어 옮기는 중"
        case "open_app": "여는 중 \(what)"
        case "open_url": "여는 중 \(s["url"] as? String ?? "")"
        case "open_file": "여는 중 \(((s["path"] as? String ?? "") as NSString).lastPathComponent)"
        default: "기다리는 중"
        }
    }

    private func describe(_ scene: Elements.Scene, _ display: Display, _ all: [Window]) -> String {
        let d = display.bounds, scale = display.pointsPerPixel
        let displays = Display.all
        var lines: [String] = []
        if displays.count > 1 {
            lines.append("모니터 \(displays.count)대. 지금 그림과 좌표는 모니터 \(display.number) 기준이다.")
            for o in displays where o != display {
                let top = all.first { Display.holding($0.frame) == o }
                lines.append("모니터 \(o.number): " + (top.map { $0.app + ($0.title.isEmpty ? "" : " / \($0.title.prefix(60))") } ?? "창 없음"))
            }
        }
        lines.append("이 모니터의 앞쪽 앱: \(scene.app.isEmpty ? "없음" : scene.app)" + (scene.window.isEmpty ? "" : " / 창: \(scene.window)"))
        for (i, e) in scene.items.enumerated() {
            let (x, y) = shown((e.frame.midX - d.minX) / scale, (e.frame.midY - d.minY) / scale)
            var line = "[\(i + 1)] \(e.role)"
            if !e.name.isEmpty { line += " \"\(e.name)\"" }
            if !e.value.isEmpty, e.value != e.name { line += " 값=\"\(e.value)\"" }
            // 창만 크게 본 그림에서는 메뉴 막대처럼 그림 밖에 있는 것도 있다. 번호로는 그대로 누를 수 있다.
            let outside = zoom.map { x < 0 || y < 0 || CGFloat(x) > $0.size.width || CGFloat(y) > $0.size.height } ?? false
            lines.append(line + (outside ? " (그림 밖)" : " (\(x),\(y))") + (e.focused ? " 입력 중" : ""))
        }
        for w in all where w.hidden && Display.holding(w.frame) == display {
            let (x, y) = shown((w.frame.minX - d.minX) / scale, (w.frame.minY - d.minY) / scale)
            let (x2, y2) = shown((w.frame.maxX - d.minX) / scale, (w.frame.maxY - d.minY) / scale)
            lines.append("사용자가 보지 말라고 가려 둔 \(w.app) 창이 그림의 (\(x),\(y))~(\(x2),\(y2)) 자리에 있다. 그림에는 나오지 않고 그 뒤의 것이 보인다. 그 자리는 누를 수 없고, 이 창이 앞에 있는 동안에는 글쇠도 보낼 수 없다.")
        }
        if scene.items.isEmpty { lines.append("요소 목록 없음. 이미지 좌표를 쓴다.") }
        if canvas {
            lines.append("버튼 정보가 없는 창이라 그림에서 읽은 글자다. 번호가 없으니 x, y 좌표로 누르고, 글자가 있는 버튼이면 name 에 그 글자를 적는다. 화면이 움직여도 앱이 그 글자를 확인하고 누른다. 잘못 읽었을 수 있다.")
            lines.append("글자 없는 그림 단추와 표시(점, 숫자 딱지, 빛나는 테두리)는 이 목록에 없다. 그림에서 직접 찾는다.")
            if zoom != nil { lines.append("그림은 모니터 전체가 아니라 앞 창만 크게 본 것이고, 좌표도 이 그림 기준이다. 창 밖이나 다른 창을 보려면 look 의 whole 을 켠다.") }
            lines += written.map { let (x, y) = shown($0.box.midX, $0.box.midY); return "\"\($0.text)\" (\(x),\(y))" }
        }
        return lines.joined(separator: "\n")
    }

    private func number(_ v: Any?) -> CGFloat? { (v as? NSNumber).map { CGFloat($0.doubleValue) } }
}
