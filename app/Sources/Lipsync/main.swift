import AVFoundation
import AppKit
import SwiftUI

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = Array(CommandLine.arguments.dropFirst())
func value(_ flag: String) -> String? {
    arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

if let path = value("--transcribe") {
    // 소리 파일을 마이크처럼 흘려 넣어 문장 나누기까지 확인한다.
    Task { @MainActor in
        let ears = Ears()
        let model = PanelModel()
        model.mode = .listening
        model.hearing = true
        let panel = StatusPanel(model: model, wave: ears.wave)
        panel.orderFrontRegardless()
        panel.place()
        let begin = Date()
        func at() -> String { String(format: "[%5.2f]", Date().timeIntervalSince(begin)) }
        ears.onPartial = { model.heard = $0; print(at(), "듣는 중:", $0) }
        ears.onUtterance = { text, rest in print(at(), "한 마디:", text, rest.map { String(format: "(앞 마디 뒤 %.1f초)", $0) } ?? "") }
        do { try await ears.play(file: URL(filePath: path)); exit(0) } catch { print(error.localizedDescription); exit(1) }
    }
    app.run()
} else if arguments.first == "--voice-check", arguments.count >= 5 {
    // 점검: 앞의 소리 파일 세 개로 목소리를 등록하고, 나머지 파일이 주인 목소리로 들리는지와 가리는 데 걸린 시간을 적는다.
    Task { @MainActor in
        func samples(_ path: String) throws -> [Float] {
            let f = try AVAudioFile(forReading: URL(filePath: path))
            let to = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
            guard let src = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
                  let dst = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: AVAudioFrameCount(Double(f.length) * 16000 / f.processingFormat.sampleRate) + 1024),
                  let conv = AVAudioConverter(from: f.processingFormat, to: to) else { return [] }
            try f.read(into: src)
            var fed = false
            conv.convert(to: dst, error: nil) { _, status in
                if fed { status.pointee = .endOfStream; return nil }
                fed = true; status.pointee = .haveData; return src
            }
            return Array(UnsafeBufferPointer(start: dst.floatChannelData![0], count: Int(dst.frameLength)))
        }
        let voice = Voice()
        voice.onLog = { print("  \($0)") }
        voice.start()
        for _ in 0..<600 where !voice.summary.ready { try? await Task.sleep(for: .milliseconds(100)) }
        guard voice.summary.ready else { print("목소리 구분 모델 준비 안 됨"); exit(1) }
        let files = Array(arguments.dropFirst())
        voice.enroll(true)
        do {
            for f in files.prefix(3) {
                let done = voice.enroll(try samples(f))
                print("등록 \(URL(filePath: f).lastPathComponent): 끝남 \(done), 받은 문장 \(voice.summary.enrolled.map(String.init) ?? "-"), 안내 '\(voice.summary.enrollNote)', 상태 \(voice.summary.mode)")
            }
            for f in files.dropFirst(3) {
                let all = try samples(f)
                // 말이 시작되고 1.5초까지만 들은 것으로 미리 가린다.
                let head = Array(all.prefix(24000))
                let t = Date()
                let who = voice.glance(head)
                let took = Date().timeIntervalSince(t) * 1000
                try? await Task.sleep(for: .milliseconds(450))
                print("\(URL(filePath: f).lastPathComponent): 미리 가림 \(who) (\(String(format: "%.0f", took))ms), 다 듣고 받아들임 \(voice.accepts(all, text: "시험"))")
            }
            // 같은 파일을 마이크처럼 실제 속도로 흘려 넣어, 말이 시작되고 얼마 만에 누구 목소리인지 가리는지 본다.
            let ears = Ears()
            for f in files.dropFirst(3) {
                var began: Date?, first: (Double, Voice.Who)?, verdicts: [String] = []
                let started = Date()
                ears.onPartial = { _ in
                    let b = began ?? Date()
                    began = b
                    let who = voice.glance(ears.recent(min(3, Date().timeIntervalSince(b) + 0.5)))
                    verdicts.append("\(who)")
                    if first == nil, who == .owner || who == .other { first = (Date().timeIntervalSince(started), who) }
                }
                ears.onUtterance = { _, _ in began = nil }
                try await ears.play(file: URL(filePath: f))
                let hold = verdicts.filter { $0 == "owner" || $0 == "undecided" }.count
                print("흘려 넣기 \(URL(filePath: f).lastPathComponent): 처음 가린 때 \(first.map { String(format: "%.1f초에 \($0.1)", $0.0) } ?? "가리지 못함"), 손을 멈추게 한 횟수 \(hold) / 들린 조각 \(verdicts.count) [\(verdicts.joined(separator: " "))]")
            }
        } catch { print("실패: \(error.localizedDescription)"); exit(1) }
        exit(0)
    }
    RunLoop.main.run()
} else if let path = value("--mic-test") {
    // 소리 파일을 스피커로 틀고, 마이크에 얼마나 남는지 소리 제거 전후로 비교한다. 녹음은 남기지 않는다.
    Task { @MainActor in
        do {
            for on in [false, true] {
                let ears = Ears()
                ears.wantsEchoCancelling = on
                var heard: [String] = []
                ears.onUtterance = { text, _ in heard.append(text) }
                try await ears.start()
                try await Task.sleep(for: .seconds(2))
                let quiet = await ears.measure(seconds: 1.5)
                let player = try Process.run(URL(filePath: "/usr/bin/afplay"), arguments: [path])
                try await Task.sleep(for: .seconds(1))
                let loud = await ears.measure(seconds: 6)
                while player.isRunning { try await Task.sleep(for: .milliseconds(100)) }
                try await Task.sleep(for: .seconds(2))
                await ears.stop()
                print(String(format: "소리 제거 %@(적용 %@): 조용할 때 %.1f dB, 재생 중 %.1f dB", on ? "켬" : "끔", ears.cancelsEcho ? "됨" : "안 됨", quiet, loud))
                print("  알아들은 말:", heard.isEmpty ? "없음" : heard.joined(separator: " | "))
            }
            exit(0)
        } catch { print(error.localizedDescription); exit(1) }
    }
    app.run()
} else if let dir = value("--onboarding-shots") {
    // 처음 설정의 화면을 단계마다 그림으로 남긴다. 로그인은 LIPSYNC_LOGIN_TEST 의 명령으로 대신하고, 아무것도 저장하지 않는다.
    Task { @MainActor in
        let m = OnboardingModel()
        m.command = (ProcessInfo.processInfo.environment["LIPSYNC_LOGIN_TEST"] ?? "", [])
        m.autostart = true
        m.onToken = { token in print("토큰을 읽음: 길이 \(token.count), 앞머리 \(token.prefix(13))"); return true }
        let w = OnboardingWindow(model: m)
        // 가려진 창은 터미널이 그리기를 쉰다. 찍는 동안에는 맨 앞에 둔다.
        w.level = .floating
        w.orderFrontRegardless()
        for step in OnboardingModel.Step.allCases {
            m.step = step
            if step == .permissions { m.watchPermissions() }
            if step == .tryIt { m.heard = "계산기 열어 줘" }
            try? await Task.sleep(for: .seconds(step == .connect ? 5 : 0.8))
            if case .failed(let why) = m.link, step == .connect { print("로그인 실패:", why) }
            w.snapshot(to: URL(filePath: dir).appending(path: "\(step.rawValue + 1)-\(step).png"))
        }
        exit(0)
    }
    app.run()
} else if let dir = value("--settings-shots") {
    // 설정 창의 탭마다 그림으로 남긴다. 자료는 LIPSYNC_GUIDES · LIPSYNC_HISTORY 의 것을 읽고, 아무것도 바꾸지 않는다.
    Task { @MainActor in
        let m = SettingsModel()
        m.readsToken = false
        let all = ["low", "medium", "high", "xhigh", "max"]
        let w = SettingsWindow(model: m)
        m.onReload = {
            m.choices = [.init(value: "claude-opus-5-5", name: "Default (recommended)", about: "Opus 5.5 · For complex work and everyday tasks", efforts: all),
                         .init(value: "claude-opus-5-5", name: "Opus 5.5", about: "For complex work and everyday tasks", efforts: all),
                         .init(value: "claude-fable-5-2", name: "Fable 5.2", about: "For your toughest challenges", efforts: all),
                         .init(value: "claude-sonnet-5-5", name: "Sonnet 5.5", about: "Most efficient for simpler tasks", efforts: all)]
            m.voice = .init(mode: "learning", asked: 12, need: 20, ready: true)
            m.skipped = [.init(id: 0, text: "그 보고서 파일 좀 지워 줘")]
            m.veils = [.init(key: "com.kakao.KakaoTalkMac", name: "카카오톡", whole: true)]
        }
        w.level = .floating
        w.orderFrontRegardless()
        m.reload()
        m.connected = true
        m.diagnose()
        try? await Task.sleep(for: .seconds(1.5))
        for (i, name) in ["general", "claude", "listening", "safety", "memory", "doctor"].enumerated() {
            m.tab = i
            try? await Task.sleep(for: .seconds(0.8))
            w.snapshot(to: URL(filePath: dir).appending(path: "\(i + 1)-\(name).png"))
        }
        exit(0)
    }
    app.run()
} else if arguments.first == "--follow-check", arguments.count >= 7 {
    // 움직이는 것 찾기 점검. 그림 a 의 (sx, sy) 둘레를 그림 b 의 (tx, ty) 에 옮겨 붙인 뒤, a 에서 본 것을 b 에서 찾는다.
    // tx 가 음수면 붙이지 않는다(사라진 경우).
    func load(_ path: String) -> CGImage? { NSImage(contentsOfFile: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil) }
    let n = arguments[3...6].compactMap { Double($0) }.map { CGFloat($0) }
    guard let a = load(arguments[1]), let b = load(arguments[2]), n.count == 4 else { print("그림을 읽지 못함"); exit(1) }
    var target = b
    if n[2] >= 0, let sprite = a.cropping(to: CGRect(x: n[0] - 22, y: n[1] - 22, width: 44, height: 44)),
       let c = CGContext(data: nil, width: b.width, height: b.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
        c.draw(b, in: CGRect(x: 0, y: 0, width: b.width, height: b.height))
        c.draw(sprite, in: CGRect(x: n[2] - 22, y: CGFloat(b.height) - n[3] - 22, width: 44, height: 44))
        target = c.makeImage() ?? b
    }
    let began = Date()
    let hit = Lens.follow(a, target, from: CGPoint(x: n[0], y: n[1]), within: CGRect(x: 0, y: 0, width: b.width, height: b.height))
    let took = Date().timeIntervalSince(began) * 1000
    if let hit {
        let ok = Lens.trusts(hit)
        print(String(format: "찾은 자리 (%.0f, %.0f) 다름 %.1f 다른 곳 평균 %.1f 무늬 %.1f %@ %.0fms", hit.point.x, hit.point.y, hit.off, hit.rest, hit.detail, ok ? "누름" : "누르지 않음", took))
    } else { print("찾지 못함") }
    exit(0)
} else if arguments.first == "--takeover" {
    // 비서가 일하는 중에 사용자가 마우스를 가져가면 얼마나 기다리는지 잰다. 계산기 창의 숫자 표시 자리를 되풀이해 누른다.
    // 뒤에 move(옮기기만) · click(누르기) · reflex(빠른 반복 중에 옮기기) 를 준다. 기다릴 시간은 LIPSYNC_AWAY_SEC.
    let kind = arguments.count > 1 ? arguments[1] : "move"
    Task { @MainActor in
        let op = Operator()
        op.hands.watchUser()
        var steps: [String] = []
        op.onStep = { steps.append($0) }
        let calc = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.calculator")!
        _ = try? await NSWorkspace.shared.openApplication(at: calc, configuration: .init())
        try? await Task.sleep(for: .seconds(1.5))
        guard let win = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? [])
            .first(where: { $0[kCGWindowOwnerName as String] as? String == "계산기" || $0[kCGWindowOwnerName as String] as? String == "Calculator" }),
              let b = win[kCGWindowBounds as String] as? [String: CGFloat] else { print("계산기 창을 찾지 못함"); exit(1) }
        // 숫자 표시 자리. 눌러도 아무 일도 일어나지 않는다.
        let target = CGPoint(x: b["X"]! + b["Width"]! / 2, y: b["Y"]! + 60)
        let k = Display.main.pointsPerPixel
        let was = CGEvent(source: nil)?.location ?? .zero
        let start = Date()
        func t() -> String { String(format: "%5.2f초", Date().timeIntervalSince(start)) }
        // 사용자 흉내: 표식 없는 입력을 보낸다. 마우스를 250pt 끌고 가서 멈춘다.
        var userDone = Date.distantFuture
        Task {
            try? await Task.sleep(for: .seconds(2.2))
            let src = CGEventSource(stateID: .hidSystemState)
            for i in 1...25 {
                let p = CGPoint(x: target.x + CGFloat(i) * 10, y: target.y + CGFloat(i) * 6)
                CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
                try? await Task.sleep(for: .milliseconds(16))
            }
            if kind == "click" {
                // 계산기 숫자 표시 자리의 다른 곳을 직접 누른다.
                let p = CGPoint(x: target.x + 70, y: target.y)
                for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                    CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
                    try? await Task.sleep(for: .milliseconds(40))
                }
            }
            userDone = Date()
            print(t(), "사용자가 손을 멈춤")
        }
        // 마우스가 누를 자리로 되돌아간 때를 잰다.
        var back: Date?
        Task {
            while true {
                try? await Task.sleep(for: .milliseconds(15))
                guard userDone < Date(), back == nil, let at = CGEvent(source: nil)?.location else { continue }
                if hypot(at.x - target.x, at.y - target.y) < 12 { back = Date(); print(t(), "비서가 마우스를 도로 가져감") }
            }
        }
        for round in 1...40 where back == nil && Date().timeIntervalSince(start) < 40 {
            _ = try? await op.observe()
            do {
                let click: [String: Any] = ["action": "click", "x": target.x / k, "y": target.y / k]
                let r: Operator.Report
                if kind == "reflex" {
                    // 일어나지 않을 변화를 기다리게 해서 누르지는 않고 지켜보기만 하게 한다.
                    r = try await op.reflex(["seconds": 12, "rules": [["region": ["x": target.x / k - 20, "y": target.y / k - 10, "width": 40, "height": 20],
                                                                        "when": "change", "percent": 90, "click": ["x": target.x / k, "y": target.y / k]]]])
                } else {
                    r = try await op.act(["steps": [click, ["action": "wait", "ms": 500], click, ["action": "wait", "ms": 500]]])
                }
                print(t(), "묶음 \(round):", r.text.split(separator: "\n").prefix(4).joined(separator: " | ").prefix(260))
            } catch { print(t(), "묶음 \(round) 오류:", error.localizedDescription) }
        }
        let gap = back.map { $0.timeIntervalSince(userDone) }
        print(String(format: "결과: 손을 멈춘 뒤 %@ · 기다릴 시간 %.0f초", gap.map { String(format: "%.1f초 만에 도로 가져감", $0) } ?? "끝까지 가져가지 않음", Operator.awayLimit))
        print("알약 문구:", Set(steps).sorted().joined(separator: " / "))
        CGWarpMouseCursorPosition(was)
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.calculator").forEach { $0.terminate() }
        exit(0)
    }
    NSApplication.shared.setActivationPolicy(.accessory)
    NSApplication.shared.run()
} else if arguments.first == "--node" {
    // 어느 Node.js 를 고르는지 본다. 뒤에 폴더를 주면 그 폴더를 홈으로 여기고 찾는다.
    print(Brain.node(home: arguments.count > 1 ? URL(filePath: arguments[1]) : URL(filePath: NSHomeDirectory())) ?? "없음")
} else if arguments.first == "--guard" {
    // 막는 규칙만 확인한다: --guard click|text|key <글> <묶음 ID>
    let (kind, text, bundle) = (arguments[safe: 1] ?? "", arguments[safe: 2] ?? "", arguments[safe: 3] ?? "")
    let why = switch kind {
    case "click": Guard.forbidden(click: [text], bundle: bundle)
    case "key": Guard.forbidden(key: Set(text.split(separator: "+").map(String.init)), bundle: bundle)
    default: Guard.forbidden(text: text, bundle: bundle)
    }
    print(why.map { "차단: \($0)" } ?? "통과")
    exit(0)
} else if let path = value("--lips-shot") {
    // 입술이 벌어지는 단계와 꺼진 모습을 한 장에 그린다.
    MainActor.assumeIsolated {
        let row = HStack(spacing: 28) {
            ForEach([0, 0.5, 1] as [CGFloat], id: \.self) { LineLips(open: $0).frame(width: 150, height: 106) }
            LineLips(open: 0, orbit: 0.9).frame(width: 150, height: 106)
            LineLips(open: 0, off: true).frame(width: 150, height: 106)
            LineLips(open: 0).frame(width: 23, height: 16)
            LineLips(open: 0.7).frame(width: 23, height: 16)
            LineLips(open: 0, off: true).frame(width: 23, height: 16)
            ForEach([(0.0, true), (0.0, false), (0.55, false), (0.9, false)], id: \.0) { o, off in
                Image(nsImage: LipsOutline.menuImage(open: o, off: off)).renderingMode(.template).foregroundStyle(.white)
            }
        }
        .padding(40).background(Color(red: 0.10, green: 0.09, blue: 0.14))
        let r = ImageRenderer(content: row)
        r.scale = 2
        if let tiff = r.nsImage?.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(filePath: path))
        }
    }
    exit(0)
} else if let path = value("--panel-shot") {
    // 캐릭터와 알약의 여러 상태, 그리고 답 말풍선을 한 장에 그린다.
    MainActor.assumeIsolated {
        @MainActor func panel(_ set: (PanelModel) -> Void) -> some View {
            let m = PanelModel()
            set(m)
            return PanelView(model: m, wave: Wave()).frame(width: 400, height: 250, alignment: .top)
        }
        let grid = VStack(spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                panel { _ in }
                panel { $0.mode = .listening; $0.hearing = true }
                panel { $0.mode = .listening; $0.hearing = true; $0.heard = "크롬에서 오늘 날씨 찾아서 메모에 적어 줘" }
            }
            HStack(alignment: .top, spacing: 10) {
                panel { $0.mode = .working; $0.hearing = true; $0.task = "크롬에서 오늘 날씨 찾아서 메모에 적어 줘"; $0.step = "크롬 주소창에 검색어 입력" }
                panel {
                    $0.mode = .working; $0.hearing = true; $0.task = "이 메일 보내 줘"
                    $0.question = "Mail 에서 \"보내기\" 를 누릅니다. 받는 사람에게 바로 전송됩니다."
                }
                panel {
                    $0.mode = .working; $0.hearing = true; $0.step = "쿠키런 보상 받기 누름"
                    $0.todos = [("쿠키런 보상 받기", "now", ""), ("다운로드 끝나면 알려 주기", "watch", ""), ("메모 정리", "next", "")]
                }
            }
            HStack(alignment: .top, spacing: 10) {
                panel { $0.mode = .speaking; $0.hearing = true; $0.heard = "지금 몇 시야" }
                panel { $0.todos = [("표 정리", "paused", "")] }
                VStack(spacing: 4) {
                    AnswerView(text: "네, 불릿 정리까지 마쳤어요", typed: false) {}
                    AnswerView(text: "오늘 서울은 맑고 낮 최고 3도, 밤에는 영하 4도까지 내려갑니다. 메모 앱의 \"오늘 할 일\" 맨 아래에 적어 두었습니다.", typed: false) {}
                }
                .frame(width: 400, height: 250, alignment: .top)
            }
        }
        .padding(20)
        .background(LinearGradient(colors: [Color(red: 0.16, green: 0.45, blue: 0.62), Color(red: 0.86, green: 0.84, blue: 0.80)], startPoint: .top, endPoint: .bottom))
        let r = ImageRenderer(content: grid)
        r.scale = 2
        if let tiff = r.nsImage?.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(filePath: path))
        }
    }
    exit(0)
} else if let dir = value("--panel-live") {
    // 떠 있는 창을 실제로 띄워 상태를 바꿔 가며 찍는다. 입술이 제자리에 있는지, 잘리지 않는지, 빈 곳이 눌리는지 본다.
    Task { @MainActor in
        let m = PanelModel(), wave = Wave()
        // 단추는 그려질 때의 동작을 붙잡으므로 창을 만들기 전에 정해 둔다.
        var pressed = 0
        m.onToggle = { pressed += 1 }
        let panel = StatusPanel(model: m, wave: wave)
        panel.place()
        // --white: 밝은 바탕에서 어떻게 보이는지 보려고 뒤에 흰 창을 깐다.
        var backdrop: NSWindow?
        if CommandLine.arguments.contains("--white") {
            let b = NSWindow(contentRect: panel.frame, styleMask: .borderless, backing: .buffered, defer: false)
            b.backgroundColor = .white
            b.level = .floating
            b.ignoresMouseEvents = true
            b.orderFrontRegardless()
            backdrop = b
        }
        _ = backdrop
        panel.orderFrontRegardless()
        let h = NSScreen.screens.first?.frame.height ?? 0
        let f = panel.frame
        @MainActor func shot(_ name: String) async {
            try? await Task.sleep(for: .seconds(0.5))
            let t = Process()
            t.executableURL = URL(filePath: "/usr/sbin/screencapture")
            t.arguments = ["-x", "-R", "\(Int(f.minX)),\(Int(h - f.maxY)),\(Int(f.width)),\(Int(140))", "\(dir)/\(name).png"]
            try? t.run()
            t.waitUntilExit()
        }
        /// 그 점에서 손쉬운 사용이 찾는 것이 우리 창인지.
        func ours(_ p: CGPoint) -> Bool {
            var e: AXUIElement?, pid: pid_t = 0
            AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &e)
            if let e { AXUIElementGetPid(e, &pid) }
            return pid == getpid()
        }
        @MainActor func talk(_ on: Bool) async {
            for _ in 0..<12 {
                wave.push(on ? 0.5 : 0, voiced: on)
                try? await Task.sleep(for: .seconds(0.03))
            }
        }
        // --avoid: 가리고 있는 점을 주면 옆으로 비키는지, 끝나면 가운데로 돌아오는지 본다.
        if CommandLine.arguments.contains("--avoid") {
            m.task = "크롬에서 주소 표시줄을 눌러 사이트를 여는 중"
            try? await Task.sleep(for: .seconds(1))
            let screenH = NSScreen.screens.first?.frame.height ?? 0
            func say(_ name: String) { let s = panel.solid; print("\(name): 내용 x \(Int(s.minX))~\(Int(s.maxX)), 위 끝 \(Int(screenH - s.maxY))") }
            say("처음")
            let s0 = panel.solid
            for (name, x) in [("왼쪽 끝 근처를 누름", s0.minX + 10), ("가운데 조금 오른쪽을 누름", s0.midX + 5), ("오른쪽 끝 근처를 누름", s0.maxX - 10)] {
                panel.home()
                let p = CGPoint(x: x, y: screenH - s0.midY)
                panel.avoid(p)
                let s = panel.solid
                say("\(name)(x \(Int(x)))")
                print("  가리나: \(s.insetBy(dx: -8, dy: -8).contains(CGPoint(x: p.x, y: screenH - p.y)) ? "가림" : "안 가림")")
            }
            if let out = CommandLine.arguments.last, out.hasSuffix(".jpg") {
                try? await Task.sleep(for: .seconds(0.5))
                let t = Process(); t.executableURL = URL(filePath: "/usr/sbin/screencapture"); t.arguments = ["-x", "-t", "jpg", out]; try? t.run(); t.waitUntilExit()
            }
            panel.avoid(CGPoint(x: 5, y: 500)); say("가리지 않는 곳을 누름")
            panel.home(); say("일이 끝남")
            exit(0)
        }
        // 윗입술, 아랫입술, 입술 바로 아래 빈 곳을 실제로 눌러 듣기 단추가 눌리는지 본다.
        if CommandLine.arguments.contains("--press") {
            let was = CGEvent(source: nil)?.location ?? .zero
            for (name, dy) in [("윗입술", 22.0), ("아랫입술", 44.0), ("입술 아래 빈 곳", 70.0)] {
                let p = CGPoint(x: f.midX, y: h - f.maxY + dy)
                CGWarpMouseCursorPosition(p)
                try? await Task.sleep(for: .seconds(0.4))
                let before = pressed
                let src = CGEventSource(stateID: .hidSystemState)
                for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                    let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
                    if type != .mouseMoved { e?.setIntegerValueField(.mouseEventClickState, value: 1) }
                    e?.post(tap: .cghidEventTap)
                    try? await Task.sleep(for: .seconds(0.15))
                }
                try? await Task.sleep(for: .seconds(0.3))
                print("\(name): \(pressed > before ? "눌림" : "안 눌림") (마우스 무시 \(panel.ignoresMouseEvents), 내용 \(Int(panel.solid.width))x\(Int(panel.solid.height)), 마우스 \(NSEvent.mouseLocation), 창 \(panel.frame))")
            }
            CGWarpMouseCursorPosition(was)
            exit(0)
        }
        // --press-shot: 입술을 한 번 누른 뒤의 모습을 찍는다. 누른 뒤에 남는 표시가 있는지 본다.
        if CommandLine.arguments.contains("--press-shot") {
            let was = CGEvent(source: nil)?.location ?? .zero
            let p = CGPoint(x: f.midX, y: h - f.maxY + 36)
            CGWarpMouseCursorPosition(p)
            try? await Task.sleep(for: .seconds(0.4))
            let src = CGEventSource(stateID: .hidSystemState)
            for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
                if type != .mouseMoved { e?.setIntegerValueField(.mouseEventClickState, value: 1) }
                e?.post(tap: .cghidEventTap)
                try? await Task.sleep(for: .seconds(0.15))
            }
            CGWarpMouseCursorPosition(was)
            print("눌린 횟수 \(pressed)")
            await shot("pressed-off")
            m.mode = .listening; m.hearing = true
            await shot("pressed-listening")
            exit(0)
        }
        // --answer <위에서부터의 거리>: 승인 카드를 띄워 그림으로 남기고, 취소와 승인 단추를 실제로 눌러 어느 쪽이 눌렸는지 본다.
        if let i = CommandLine.arguments.firstIndex(of: "--answer") {
            let down = CommandLine.arguments.indices.contains(i + 1) ? Double(CommandLine.arguments[i + 1]) ?? 0 : 0
            m.mode = .working; m.hearing = true; m.task = "메일 보내 줘"
            var got: [String] = []
            m.onAnswer = { got.append($0 ? "승인" : "취소") }
            m.favorsApprove = CommandLine.arguments.contains("--asked")
            m.question = "Mail 에서 \"보내기\" 를 누릅니다."
            try? await Task.sleep(for: .seconds(1))
            let t = Process()
            t.executableURL = URL(filePath: "/usr/sbin/screencapture")
            t.arguments = ["-x", "-R", "\(Int(f.minX)),\(Int(h - f.maxY)),\(Int(f.width)),200", "\(dir)/answer-\(m.favorsApprove ? "asked" : "unasked").png"]
            try? t.run(); t.waitUntilExit()
            let s = panel.solid
            print("내용 \(s), 창 위 끝 \(h - f.maxY)")
            guard down > 0 else { exit(0) }
            let was = CGEvent(source: nil)?.location ?? .zero
            let src = CGEventSource(stateID: .hidSystemState)
            for (name, x) in [("취소 자리", s.midX - 130), ("가운데 글", s.midX), ("승인 자리", s.midX + 130)] {
                let p = CGPoint(x: x, y: h - f.maxY + down)
                CGWarpMouseCursorPosition(p)
                try? await Task.sleep(for: .seconds(0.4))
                let before = got.count
                for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                    let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
                    if type != .mouseMoved { e?.setIntegerValueField(.mouseEventClickState, value: 1) }
                    e?.post(tap: .cghidEventTap)
                    try? await Task.sleep(for: .seconds(0.15))
                }
                try? await Task.sleep(for: .seconds(0.3))
                print("\(name): \(got.count > before ? got.last! : "아무 일 없음")")
            }
            CGWarpMouseCursorPosition(was)
            exit(0)
        }
        // --typing: 글로 시키는 칸을 열고 닫는 길을 하나씩 해 본다. Esc, 취소 단추, 말로 시킴(앱이 부르는 것과 같은 호출).
        if CommandLine.arguments.contains("--typing") {
            m.mode = .listening; m.hearing = true
            m.onTyping = { panel.typing($0) }
            let src = CGEventSource(stateID: .hidSystemState)
            func grab(_ name: String) {
                let t = Process()
                t.executableURL = URL(filePath: "/usr/sbin/screencapture")
                t.arguments = ["-x", "-R", "\(Int(f.minX)),\(Int(h - f.maxY)),\(Int(f.width)),140", "\(dir)/typing-\(name).png"]
                try? t.run(); t.waitUntilExit()
            }
            @MainActor func open() async { m.onTyping(true); try? await Task.sleep(for: .seconds(0.8)) }
            await open()
            print("열림: \(m.typing), 글쇠 받음: \(panel.isKeyWindow)")
            for ch in [CGKeyCode(0), 1] { for down in [true, false] { CGEvent(keyboardEventSource: src, virtualKey: ch, keyDown: down)?.post(tap: .cghidEventTap); try? await Task.sleep(for: .milliseconds(40)) } }
            try? await Task.sleep(for: .seconds(0.4))
            print("친 글: '\(m.draft)'")
            grab("open")
            for down in [true, false] { CGEvent(keyboardEventSource: src, virtualKey: 53, keyDown: down)?.post(tap: .cghidEventTap) }
            try? await Task.sleep(for: .seconds(0.6))
            print("Esc 뒤: 열림 \(m.typing), 남은 글 '\(m.draft)'")
            await open()
            // 취소 단추: 알약 오른쪽 끝.
            let s = panel.solid
            let x = CGPoint(x: s.maxX - 28, y: h - s.maxY + 62)
            let was = CGEvent(source: nil)?.location ?? .zero
            CGWarpMouseCursorPosition(x)
            CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: x, mouseButton: .left)?.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .seconds(0.3))
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: x, mouseButton: .left)
                e?.setIntegerValueField(.mouseEventClickState, value: 1)
                e?.post(tap: .cghidEventTap)
                try? await Task.sleep(for: .seconds(0.15))
            }
            try? await Task.sleep(for: .seconds(0.6))
            print("취소 단추 뒤: 열림 \(m.typing) (누른 자리 \(Int(x.x)),\(Int(x.y)), 내용 \(panel.solid), 마우스 무시 \(panel.ignoresMouseEvents))")
            CGWarpMouseCursorPosition(was)
            await open()
            panel.typing(false)
            try? await Task.sleep(for: .seconds(0.4))
            print("말로 시킨 뒤: 열림 \(m.typing), 글쇠 받음: \(panel.isKeyWindow)")
            grab("closed")
            exit(0)
        }
        // --hover-stop: 정지 단추 위에 마우스를 실제처럼 끌어다 올려 두고, 도움말 풍선 같은 창이 따로 뜨는지 본다.
        if CommandLine.arguments.contains("--hover-stop") {
            m.mode = .working; m.hearing = true; m.task = "크롬에서 오늘 날씨 찾아 줘"
            try? await Task.sleep(for: .seconds(0.6))
            let s = panel.solid
            let target = CGPoint(x: s.maxX - 28, y: h - f.maxY + 52)
            let was = CGEvent(source: nil)?.location ?? .zero
            let src = CGEventSource(stateID: .hidSystemState)
            for i in 0...40 {
                let p = CGPoint(x: target.x - 80 + Double(i) * 2, y: target.y + 40 - Double(i))
                let e = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)
                e?.setIntegerValueField(.mouseEventDeltaX, value: 2); e?.setIntegerValueField(.mouseEventDeltaY, value: -1)
                e?.post(tap: .cghidEventTap)
                try? await Task.sleep(for: .seconds(0.012))
            }
            for wait in [0.3, 1.5, 2.0] {
                try? await Task.sleep(for: .seconds(wait))
                let mine = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? [])
                    .filter { ($0[kCGWindowOwnerPID as String] as? Int32) == getpid() }
                print("창 \(mine.count)개:", mine.map { w -> String in
                    let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
                    return "층 \(w[kCGWindowLayer as String] ?? "") \(b["Width"] ?? "")x\(b["Height"] ?? "")"
                }.joined(separator: " / "), "마우스 무시 \(panel.ignoresMouseEvents)")
            }
            let t = Process()
            t.executableURL = URL(filePath: "/usr/sbin/screencapture")
            t.arguments = ["-x", "-R", "\(Int(f.minX)),\(Int(h - f.maxY)),\(Int(f.width)),140", "\(dir)/hover-stop.png"]
            try? t.run(); t.waitUntilExit()
            CGWarpMouseCursorPosition(was)
            exit(0)
        }
        // --soak: 실제 앱처럼 화면 보기(우리 창을 뺀 캡처)를 켜고, 상태마다 시간을 두고 여러 장 찍는다.
        if CommandLine.arguments.contains("--soak") {
            @MainActor func burst(_ name: String, _ n: Int, noise: Bool = false) async {
                for i in 0..<n {
                    if noise { for _ in 0..<6 { wave.push(Float.random(in: 0.001...0.02), voiced: false); try? await Task.sleep(for: .seconds(0.04)) } }
                    else { try? await Task.sleep(for: .seconds(0.25)) }
                    let t = Process()
                    t.executableURL = URL(filePath: "/usr/sbin/screencapture")
                    t.arguments = ["-x", "-R", "\(Int(f.minX)),\(Int(h - f.maxY)),\(Int(f.width)),\(Int(140))", "\(dir)/\(name)-\(i).png"]
                    try? t.run()
                    t.waitUntilExit()
                }
            }
            await burst("a-off-nocapture", 3)
            let op = Operator()
            _ = try? await op.eyes.shot(.main)
            await burst("b-off-capture", 8)
            m.mode = .listening; m.hearing = true
            await burst("c-listening-silent", 8)
            await burst("d-listening-noise", 8, noise: true)
            m.mode = .working; m.task = "크롬에서 오늘 날씨 찾아 줘"
            await burst("e-working", 4)
            m.mode = .off; m.hearing = false; m.task = ""
            await burst("f-off-again", 6)
            exit(0)
        }
        await shot("1-off")
        m.mode = .listening; m.hearing = true
        await shot("2-listening")
        await talk(true)
        await shot("3-talking-no-pill")
        m.heard = "크롬에서 오늘 날씨 찾아 줘"
        await talk(true)
        await shot("4-talking-pill")
        await talk(false)
        try? await Task.sleep(for: .seconds(2.2))
        m.mode = .working; m.task = "크롬에서 오늘 날씨 찾아 줘"; m.step = "크롬 주소창에 검색어 입력"
        await shot("5-working-step")
        try? await Task.sleep(for: .seconds(2.6))
        await shot("6-working-task")
        m.heard = "아니 서울 말고 부산 날씨"
        await talk(true)
        await shot("6b-working-heard")
        await talk(false)
        m.step = PanelModel.yielding
        try? await Task.sleep(for: .seconds(3.2))
        await shot("6c-working-waiting")
        m.step = "검색 결과 읽는 중"
        try? await Task.sleep(for: .seconds(3))
        m.mode = .listening; m.task = ""; m.step = ""; m.todos = [("크롬에서 오늘 날씨 찾아 줘", "paused", "")]
        await shot("6d-paused")
        m.todos = [("쿠키런 크럼블 계속 하기", "keep", "")]
        await shot("6e-keep-rest")
        m.todos = []; m.mode = .working; m.task = "크롬에서 오늘 날씨 찾아 줘"
        m.question = "Mail 에서 \"보내기\" 를 누릅니다."
        await shot("7-question")
        let s = panel.solid
        print("내용 네모 \(Int(s.width))x\(Int(s.height)), 창 \(Int(f.width))x\(Int(f.height))")
        // 창 안의 빈 곳(왼쪽 아래 구석)과 입술 자리.
        let empty = CGPoint(x: f.minX + 12, y: h - f.minY - 12), lips = CGPoint(x: f.midX, y: h - f.maxY + 24)
        print("빈 곳이 우리 창으로 잡힘: \(ours(empty)), 입술이 우리 창으로 잡힘: \(ours(lips)), 마우스 무시: \(panel.ignoresMouseEvents)")
        // 마우스를 입술 위에 올리면 눌리는 상태로 바뀌는지 본다. 끝나면 제자리에 돌려놓는다.
        let was = CGEvent(source: nil)?.location ?? .zero
        CGWarpMouseCursorPosition(lips)
        try? await Task.sleep(for: .seconds(0.4))
        print("입술 위에 올렸을 때 마우스 무시: \(panel.ignoresMouseEvents), 우리 창으로 잡힘: \(ours(lips))")
        CGWarpMouseCursorPosition(empty)
        try? await Task.sleep(for: .seconds(0.4))
        print("빈 곳에 올렸을 때 마우스 무시: \(panel.ignoresMouseEvents)")
        CGWarpMouseCursorPosition(was)
        if let w = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]])?
            .first(where: { ($0[kCGWindowLayer as String] as? Int) == 0 }) { print("맨 앞 보통 창: \(w[kCGWindowOwnerName as String] ?? "")") }
        exit(0)
    }
    NSApplication.shared.setActivationPolicy(.accessory)
    NSApplication.shared.run()
} else if let out = value("--fix-bubble") {
    // 권한 알림 말풍선을 띄워 찍고, 단추와 글을 눌러 본다. 시스템 설정은 열지 않고 어느 화면을 열려 했는지만 적는다.
    Task { @MainActor in
        let bubble = Answer()
        var opened = "", dismissed = 0
        bubble.onDismiss = { dismissed += 1 }
        let p = OnboardingModel.Permission.mic
        // --plain "글": 단추 없이 그 글만 띄운다.
        let plain = value("--plain")
        let size = bubble.measure(plain ?? "마이크 권한이 꺼져 있습니다. 시스템 설정의 마이크 목록에서 Lipsync 를 켜 주세요.",
                                  action: plain == nil ? .init(label: "\(p.rawValue) 설정 열기") { opened = p.pane } : nil)
        let at = CGPoint(x: 700, y: 300)
        // 밝은 바탕에서 가장자리가 어떻게 보이는지 보려고 뒤에 넉넉한 흰 창을 깐다.
        let sh = NSScreen.screens.first?.frame.height ?? 0
        let b = NSWindow(contentRect: NSRect(x: at.x - 60, y: sh - at.y - size.height - 60, width: size.width + 120, height: size.height + 120),
                         styleMask: .borderless, backing: .buffered, defer: false)
        b.backgroundColor = .white
        b.level = .floating
        b.ignoresMouseEvents = true
        b.orderFrontRegardless()
        bubble.show(at: at, size: size)
        try? await Task.sleep(for: .seconds(3.5))
        let t = Process()
        t.executableURL = URL(filePath: "/usr/sbin/screencapture")
        t.arguments = ["-x", "-R", "\(Int(at.x) - 60),\(Int(at.y) - 60),\(Int(size.width) + 120),\(Int(size.height) + 120)", out]
        try? t.run()
        t.waitUntilExit()
        func press(_ x: CGFloat, _ y: CGFloat) async {
            let was = CGEvent(source: nil)?.location ?? .zero
            for kind in [CGEventType.leftMouseDown, .leftMouseUp] {
                CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: .left)?.post(tap: .cghidEventTap)
                try? await Task.sleep(for: .seconds(0.08))
            }
            CGWarpMouseCursorPosition(was)
            try? await Task.sleep(for: .seconds(0.5))
        }
        print("크기 \(Int(size.width))x\(Int(size.height))")
        // 글 자리: 닫히기만 한다.
        await press(at.x + size.width / 2, at.y + AnswerView.margin + 20)
        // 그림자만 있는 둘레: 아무 일도 없어야 한다.
        let before = dismissed
        await press(at.x + 8, at.y + 8)
        print("둘레를 누름: 닫힘 \(dismissed - before)번 늘어남")
        print("글을 누름: 연 화면 '\(opened)', 닫힘 \(dismissed)")
        // 단추 자리: 왼쪽 아래.
        await press(at.x + AnswerView.margin + 60, at.y + size.height - AnswerView.margin - 24)
        print("단추를 누름: 연 화면 '\(opened)', 닫힘 \(dismissed)")
        exit(0)
    }
    NSApplication.shared.setActivationPolicy(.accessory)
    NSApplication.shared.run()
} else if let at = value("--quiet-spot") {
    // 답 말풍선을 둘 자리를 고르는 계산만 돌려 본다. 인자는 일한 자리 "x,y" 또는 "none".
    Task { @MainActor in
        let op = Operator()
        let n = at.split(separator: ",").compactMap { Double($0) }
        let near = n.count == 2 ? CGPoint(x: n[0], y: n[1]) : nil
        let size = CGSize(width: 380, height: 60)
        if CommandLine.arguments.contains("--front") { op.claimFront() }
        // --change-after 초: 지금 화면을 기억하고 그만큼 기다린다. 그 사이 화면을 바꾸면 바뀐 곳이 결과물로 잡힌다.
        if let wait = value("--change-after").flatMap(Double.init) {
            await op.remember()
            try? await Task.sleep(for: .seconds(wait))
        }
        let begin = Date()
        let spot = await op.quietSpot(for: size, near: near, avoiding: [])
        print(String(format: "자리 %.0f,%.0f (%.2f초)", spot.x, spot.y, Date().timeIntervalSince(begin)))
        if let out = value("--out") {
            let bubble = Answer()
            _ = bubble.measure("여기에 답이 뜹니다. 일한 자리 근처의 빈 곳입니다.")
            bubble.show(at: spot, size: size)
            try? await Task.sleep(for: .seconds(0.6))
            let t = Process()
            t.executableURL = URL(filePath: "/usr/sbin/screencapture")
            t.arguments = ["-x", out]
            try? t.run()
            t.waitUntilExit()
        }
        exit(0)
    }
    NSApplication.shared.setActivationPolicy(.accessory)
    NSApplication.shared.run()
} else if let path = value("--look") {
    Task { @MainActor in
        do {
            let begin = Date()
            let op = Operator()
            let display = Display.all.first { $0.number == value("--display").flatMap(Int.init) } ?? .main
            _ = try await op.eyes.shot(display)
            let ready = Date()
            let o = try await op.observe(display)
            print(String(format: "첫 화면 %.2f초, 관찰 %.3f초", ready.timeIntervalSince(begin), Date().timeIntervalSince(ready)))
            print(o.text)
            try Data(base64Encoded: o.image ?? "")?.write(to: URL(filePath: path))
            exit(0)
        } catch { print(error.localizedDescription); exit(1) }
    }
    app.run()
} else {
    let controller = MainActor.assumeIsolated {
        let probe = (value("--do") ?? value("--do-audio").map { _ in "" }).map { Probe(text: $0, dryRun: arguments.contains("--dry-run"), approve: arguments.contains("--approve"),
                                              stopAfter: value("--stop-after").flatMap(Double.init),
                                              audio: value("--do-audio").map { URL(filePath: $0) }) }
        return Controller(probe: probe)
    }
    app.delegate = controller
    // delegate 는 약한 참조라 실행 내내 붙잡아 둔다.
    withExtendedLifetime(controller) { app.run() }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
