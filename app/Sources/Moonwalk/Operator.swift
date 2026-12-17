import AppKit
import UniformTypeIdentifiers
import Vision

/// 모델이 보낸 단계를 실제 조작으로 바꾼다. 누르기 직전에 대상이 그대로인지 다시 확인한다.
@MainActor
final class Operator {
    let eyes = Eyes()
    let hands = Hands()
    let elements = Elements()
    /// 승인 창을 띄우고 답을 기다린다.
    var approve: (String) async -> Bool = { _ in false }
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
    var voiceCount = 0
    /// 점검용: 실제 입력은 하지 않고 검사까지만 한다.
    var dryRun = false

    private var scene = Elements.Scene()
    private var shot: Eyes.Shot?
    private var lastApp: NSRunningApplication?
    private var touched: Display?

    struct Report {
        var text: String
        var image: String?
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
    }

    /// 화면에 보이는 보통 창들. 앞에 있는 것부터.
    private func windows() -> [Window] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { w in
            guard w[kCGWindowLayer as String] as? Int == 0, let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let f = CGRect(dictionaryRepresentation: b),
                  f.width > 40, f.height > 40 else { return nil }
            return Window(id: w[kCGWindowNumber as String] as? Int ?? 0, pid: pid, app: w[kCGWindowOwnerName as String] as? String ?? "",
                          title: w[kCGWindowName as String] as? String ?? "", frame: f)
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
            throw Failure("사용자가 직접 마우스나 키보드를 눌러서 멈췄다. 새 화면에서 달라진 것을 확인하고 이어 간다.")
        }
        if let seenApp, let now = front, now.processIdentifier != seenApp {
            throw Failure("앞쪽 앱이 '\(now.localizedName ?? "다른 앱")' 로 바뀌어서 멈췄다. 새 화면을 확인하고 원래 앱으로 돌아가 이어 간다.")
        }
    }

    /// 사용자가 말하는 동안 손을 멈춘다. 말이 이어지면 늘어나고, 배경 소리에 묶이지 않게 8초를 넘기지 않는다.
    func hold() {
        if heldUntil < Date() { heldFrom = Date() }
        guard Date().timeIntervalSince(heldFrom) < 8 else { return }
        heldUntil = Date().addingTimeInterval(2)
    }

    func release() { heldUntil = .distantPast }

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

    func observe(_ display: Display) async throws -> (image: String?, text: String) {
        seenAt = Date()
        seenApp = front?.processIdentifier
        let all = windows()
        let active = frontWindow()
        async let picture = eyes.shot(display)
        if let app = front, active == nil || Display.holding(active!.frame) == display {
            scene = await elements.read(pid: app.processIdentifier, app: app.localizedName ?? "", bundle: app.bundleIdentifier ?? "",
                                        screen: display.bounds, window: nil)
        } else if let top = all.first(where: { Display.holding($0.frame) == display }) {
            let app = NSRunningApplication(processIdentifier: top.pid)
            scene = await elements.read(pid: top.pid, app: top.app, bundle: app?.bundleIdentifier ?? "", screen: display.bounds, window: top.frame)
        } else {
            scene = .init()
        }
        let s = try await picture
        shot = s
        written = []
        canvas = false
        if let w = active?.frame, Display.holding(w) == display, scene.items.filter({ w.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) && !$0.name.isEmpty }).count < 6 {
            canvas = true
            let k = display.pointsPerPixel, d = display.bounds, seen = w.intersection(d)
            written = await readText(display, CGRect(x: (seen.minX - d.minX) / k, y: (seen.minY - d.minY) / k, width: seen.width / k, height: seen.height / k))
        }
        onView(display)
        return (Eyes.jpeg(s.image), describe(scene, display, all))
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

    func look(_ args: [String: Any]) async throws -> Report {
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
        let o = try await observe(display)
        return Report(text: o.text, image: o.image)
    }

    func menus(_ args: [String: Any]) async throws -> Report {
        guard let app = front else { throw Failure("앞쪽 앱이 없습니다.") }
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

    func act(_ args: [String: Any]) async throws -> Report {
        let steps = args["steps"] as? [[String: Any]] ?? []
        let voice = voiceCount
        actVoice = voice
        let before = frontWindow()?.id
        let known = choices()
        let knownApp = scene.pid
        var view = shot?.display ?? frontDisplay()
        touched = nil
        var log: [String] = []
        var failed = false
        for (i, s) in steps.enumerated() {
            try Task.checkCancellation()
            if voiceCount != voice {
                log.append("\(i + 1)번부터 실행하지 않음: 사용자가 새로 말했다. 이어서 전달되는 말을 확인한다.")
                break
            }
            do {
                let begin = Date()
                let done = try await run(s)
                let ran = Date()
                // 새 창이 앞에 나왔으면 그 창의 모니터를, 아니면 방금 손댄 모니터를 본다.
                let now = frontWindow()
                if let now, now.id != before, let d = Display.holding(now.frame) { view = d } else if let touched { view = touched }
                eyes.watch(now.flatMap { Display.holding($0.frame) == view ? $0.frame : nil }, on: view)
                if i < steps.count - 1 { await eyes.settle(quiet: 0.08, first: 0.08, limit: 0.5) }
                trace(String(format: "%@: 실행 %.2f초, 대기 %.2f초", done, ran.timeIntervalSince(begin), Date().timeIntervalSince(ran)))
                log.append("\(i + 1). 완료 \(done)")
                seenApp = front?.processIdentifier
                // 닫고 나면 탭과 창의 자리가 밀린다. 안 보고 이어 가면 엉뚱한 것을 닫는다.
                if i < steps.count - 1, closes(s) {
                    log.append("\(i + 2)번부터 실행하지 않음: 닫은 뒤에는 자리가 바뀐다. 새 화면에서 다음 대상을 확인하고 이어 간다.")
                    break
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                log.append("\(i + 1). 실패: \(error.localizedDescription)")
                failed = true
                break
            }
        }
        if hands.lastUserPress > seenAt {
            onStep("직접 쓰시는 동안 기다리는 중")
            do { try await hands.yieldToUser(limit: 30) } catch let e as Failure { log.append(e.localizedDescription) }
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
        }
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

    // MARK: - 한 단계

    private func run(_ s: [String: Any]) async throws -> String {
        onStep(summary(s))
        let declared = (s["risky"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        switch s["action"] as? String {
        case "click":
            let right = s["button"] as? String == "right"
            var (p, label) = try await locate(s)
            let under = await elements.hit(p)
            let names = (under?.names ?? []) + writtenNear(s) + [label, s["name"] as? String ?? ""].filter { !$0.isEmpty }
            if let risk = declared ?? (right ? nil : Guard.click(names: names, bundle: front?.bundleIdentifier ?? "")) {
                try await confirm(risk)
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
            if let risk = declared ?? Guard.click(names: [item.path.components(separatedBy: " > ").last ?? ""], bundle: app.bundleIdentifier ?? "") {
                try await confirm(risk)
            }
            if !dryRun { try await ready(); try await elements.press(item) }
            return "menu \(item.path)"
        case "type":
            let text = s["text"] as? String ?? ""
            let bundle = front?.bundleIdentifier ?? ""
            if await elements.focusIsSecure() { throw Failure("비밀번호 입력란입니다. 사용자가 직접 입력해야 합니다.") }
            if let risk = declared ?? Guard.text(text, bundle: bundle) { try await confirm(risk) }
            if !dryRun {
                try await ready()
                try await hands.type(text, softBreaks: Guard.isMessenger(bundle), check: guardInput)
            }
            return "type \(text.count)자"
        case "key":
            let combo = Hands.parse(s["keys"] as? String ?? "")
            if let risk = declared ?? Guard.key(Set(combo), bundle: front?.bundleIdentifier ?? "") { try await confirm(risk) }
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
            if let declared { try await confirm(declared) }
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
        guard !dryRun, let app = front else { return nil }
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

    private func confirm(_ what: String) async throws {
        guard await approve(what) else { throw Failure("사용자가 승인하지 않았습니다: \(what). 다시 시도하지 않는다.") }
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
            if strict, let under = await elements.hit(p), under.pid != item.pid, under.pid != getpid() {
                throw Failure("[\(n)] 요소를 다른 창이 가리고 있습니다.")
            }
            return (p, item.name)
        }
        guard let x = number(s["x"]), let y = number(s["y"]) else { throw Failure("target 이나 x, y 가 필요합니다.") }
        let p = try screenPoint(x, y)
        if strict, let shot {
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
                throw Failure("그 자리의 화면이 바뀌었습니다. 새 화면을 보고 다시 정한다.")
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
            let x = Int((e.frame.midX - d.minX) / scale), y = Int((e.frame.midY - d.minY) / scale)
            var line = "[\(i + 1)] \(e.role)"
            if !e.name.isEmpty { line += " \"\(e.name)\"" }
            if !e.value.isEmpty, e.value != e.name { line += " 값=\"\(e.value)\"" }
            lines.append(line + " (\(x),\(y))" + (e.focused ? " 입력 중" : ""))
        }
        if scene.items.isEmpty { lines.append("요소 목록 없음. 이미지 좌표를 쓴다.") }
        if canvas {
            lines.append("버튼 정보가 없는 창이라 그림에서 읽은 글자다. 번호가 없으니 x, y 좌표로 누르고, 글자가 있는 버튼이면 name 에 그 글자를 적는다. 화면이 움직여도 앱이 그 글자를 확인하고 누른다. 잘못 읽었을 수 있다.")
            lines += written.map { "\"\($0.text)\" (\(Int($0.box.midX)),\(Int($0.box.midY)))" }
        }
        return lines.joined(separator: "\n")
    }

    private func number(_ v: Any?) -> CGFloat? { (v as? NSNumber).map { CGFloat($0.doubleValue) } }
}
