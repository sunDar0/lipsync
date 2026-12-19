import AppKit
import AVFoundation
import SwiftUI

/// 처음 설정의 상태. 첫 명령이 성공할 때까지 꼭 필요한 것만 다룬다.
@MainActor
final class OnboardingModel: ObservableObject {
    enum Step: Int, CaseIterable { case welcome, connect, permissions, tryIt, tips }
    enum Link { case waiting, running, connected, failed(String) }
    enum Permission: String, CaseIterable, Identifiable {
        case touch = "손쉬운 사용", screen = "화면 및 시스템 오디오 녹음", mic = "마이크"
        var id: String { rawValue }
        var why: String {
            switch self {
            case .touch: "마우스와 키보드를 대신 움직이고, 화면의 단추와 글자를 읽는 데 씁니다."
            case .screen: "지금 화면이 어떤 모습인지 보는 데 씁니다. 켠 뒤에는 앱을 한 번 다시 시작해야 합니다."
            case .mic: "말로 시키는 일을 알아듣는 데 씁니다. 소리는 이 맥 안에서 글로 바뀝니다."
            }
        }
        var pane: String {
            switch self {
            case .touch: "Privacy_Accessibility"
            case .screen: "Privacy_ScreenCapture"
            case .mic: "Privacy_Microphone"
            }
        }
        /// 시스템 설정에서 이 권한을 켜는 화면을 연다.
        func openSettings() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
        }
        var granted: Bool {
            switch self {
            case .touch: AXIsProcessTrusted()
            case .screen: CGPreflightScreenCaptureAccess()
            case .mic: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            }
        }
    }

    @Published var step = Step.welcome
    @Published var link = Link.waiting
    @Published var granted: [Permission: Bool] = [:]
    /// 화면 기록은 켜도 다시 시작하기 전에는 켜진 것으로 보이지 않는다.
    @Published var askedScreen = false
    @Published var tried = false
    @Published var heard = ""

    /// 로그인에 쓸 명령.
    var command: (path: String, args: [String]) = ("", [])
    var autostart = false
    var onToken: (String) -> Bool = { _ in false }
    var onPaste: () -> Void = {}
    var onListen: () -> Void = {}
    var onRestart: () -> Void = {}
    var onFinish: () -> Void = {}
    private var poll: Timer?

    var allGranted: Bool { Permission.allCases.allSatisfy { granted[$0] == true } }

    func watchPermissions() {
        refresh()
        poll?.invalidate()
        poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
    }
    func stopWatching() { poll?.invalidate() }
    private func refresh() { for p in Permission.allCases where granted[p] != p.granted { granted[p] = p.granted } }

    func ask(_ p: Permission) {
        switch p {
        case .touch:
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        case .screen:
            askedScreen = true
            if !CGRequestScreenCaptureAccess() { open(p) }
        case .mic:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
            } else {
                open(p)
            }
        }
    }
    func open(_ p: Permission) {
        p.openSettings()
    }

    func outcome(_ o: LoginTerminal.Outcome) {
        switch o {
        case .started: link = .running
        case .token(let t): link = onToken(t) ? .connected : .failed("키체인에 저장하지 못했습니다.")
        case .failed(let why): link = .failed(why)
        }
    }

    func next() {
        guard let n = Step(rawValue: step.rawValue + 1) else { return onFinish() }
        step = n
        if n == .permissions { watchPermissions() }
        if n == .tryIt { onListen() }
    }
    func back() { if let b = Step(rawValue: step.rawValue - 1) { step = b } }
}

struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    private let accent = Color(red: 0.93, green: 0.25, blue: 0.62)

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(OnboardingModel.Step.allCases, id: \.self) { s in
                    Capsule().fill(s.rawValue <= model.step.rawValue ? accent : Color.secondary.opacity(0.25)).frame(height: 4)
                }
            }
            .padding(.horizontal, 28).padding(.top, 20)
            Group {
                switch model.step {
                case .welcome: welcome
                case .connect: connect
                case .permissions: permissions
                case .tryIt: tryIt
                case .tips: tips
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 28).padding(.top, 22)
            Divider()
            HStack {
                if model.step != .welcome { Button("이전") { model.back() } }
                Spacer()
                if let skip { Button(skip) { model.next() }.buttonStyle(.link) }
                Button(model.step == .tips ? "시작하기" : "다음") { model.next() }
                    .buttonStyle(.borderedProminent).tint(accent).disabled(!ready).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 28).padding(.vertical, 14)
        }
        .frame(width: 720, height: 540)
    }

    /// 다음으로 넘어가도 되는지.
    private var ready: Bool {
        switch model.step {
        case .connect: if case .connected = model.link { true } else { false }
        case .permissions: model.allGranted
        case .tryIt: model.tried
        default: true
        }
    }
    /// 막힌 단계에서 건너뛰는 길.
    private var skip: String? {
        switch model.step {
        case .permissions where !model.allGranted: "나중에 켜기"
        case .tryIt where !model.tried: "건너뛰기"
        default: nil
        }
    }

    private func title(_ t: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(t).font(.system(size: 24, weight: .bold))
            Text(sub).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 16)
    }

    private func row(_ icon: String, _ head: String, _ body: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.system(size: 18)).foregroundStyle(accent).frame(width: 26)
            VStack(alignment: .leading, spacing: 3) {
                Text(head).font(.system(size: 14, weight: .semibold))
                Text(body).font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 6)
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 84, height: 84)
                VStack(alignment: .leading, spacing: 4) {
                    Text("립싱크").font(.system(size: 30, weight: .bold))
                    Text("말하면 화면이 따라 움직입니다").font(.system(size: 14)).foregroundStyle(.secondary)
                }
            }
            .padding(.bottom, 20)
            row("mouth", "말로 시킵니다", "한국어로 말하면 화면을 보고 마우스와 키보드를 대신 움직입니다. 처음 보는 프로그램은 사용법을 찾아 익힙니다.")
            row("eye", "화면을 봅니다", "일하는 동안의 화면 그림과 글자가 Claude 로 전송됩니다. 보이고 싶지 않은 창은 \"이 창은 보지 마\"라고 하면 가립니다.")
            row("hand.raised", "위험한 일은 먼저 묻습니다", "보내기, 지우기, 결제처럼 되돌릴 수 없는 일은 승인을 받은 뒤에만 합니다.")
            row("lock", "기록은 이 맥에만 둡니다", "익힌 사용법, 작업 기록, 목소리의 특징은 이 맥 밖으로 나가지 않습니다.")
        }
    }

    private var connect: some View {
        VStack(alignment: .leading, spacing: 0) {
            title("Claude 연결", "Claude 구독 계정으로 로그인합니다. 아래 창을 누르고 엔터를 치면 브라우저가 열립니다.")
            LoginTerminal(command: model.command, autostart: model.autostart) { model.outcome($0) }
                .frame(height: 290)
                .padding(10)
                .background(Color(red: 0.07, green: 0.06, blue: 0.10))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.3)))
            HStack(spacing: 8) {
                switch model.link {
                case .waiting:
                    Image(systemName: "return").foregroundStyle(.secondary)
                    Text("엔터를 눌러 시작하세요.").foregroundStyle(.secondary)
                case .running:
                    ProgressView().controlSize(.small)
                    Text("브라우저에서 로그인을 마치면 자동으로 이어집니다.").foregroundStyle(.secondary)
                case .connected:
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("토큰을 키체인에 저장했습니다.")
                case .failed(let why):
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(why)
                }
                Spacer()
                Button("직접 붙여 넣기…") { model.onPaste() }.buttonStyle(.link).font(.system(size: 12))
            }
            .font(.system(size: 12.5)).padding(.top, 12)
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 0) {
            title("권한 켜기", "맥이 세 가지를 허락해야 일할 수 있습니다. 켜지면 초록색으로 바뀝니다.")
            ForEach(OnboardingModel.Permission.allCases) { p in
                let on = model.granted[p] == true
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.system(size: 20))
                        .foregroundStyle(on ? Color.green : Color.secondary.opacity(0.5)).frame(width: 26)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(p.rawValue).font(.system(size: 14, weight: .semibold))
                        Text(p.why).font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if !on {
                        if p == .screen, model.askedScreen {
                            Button("다시 시작") { model.onRestart() }
                        }
                        Button(p == .screen && model.askedScreen ? "설정 열기" : "켜기") {
                            if p == .screen, model.askedScreen { model.open(p) } else { model.ask(p) }
                        }
                    }
                }
                .padding(.vertical, 10)
                Divider()
            }
        }
    }

    private var tryIt: some View {
        VStack(alignment: .leading, spacing: 0) {
            title("한번 말해 보세요", "지금 듣고 있습니다. 아래처럼 말하면 됩니다. 부르는 말은 필요 없습니다.")
            VStack(alignment: .leading, spacing: 10) {
                ForEach(["계산기 열어 줘", "12 곱하기 7 계산해 줘", "지금 화면에 뭐가 보여?"], id: \.self) { s in
                    HStack(spacing: 10) {
                        Image(systemName: "quote.opening").foregroundStyle(accent)
                        Text(s).font(.system(size: 16, weight: .medium))
                    }
                }
            }
            .padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.1)))
            HStack(spacing: 8) {
                if model.tried {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("잘 됩니다. 다음으로 넘어가세요.")
                } else {
                    Image(systemName: "waveform").foregroundStyle(accent)
                    Text(model.heard.isEmpty ? "듣는 중…" : "들은 말: \(model.heard)").foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .font(.system(size: 13)).padding(.top, 16)
            Text("화면 위 가운데에 입술 캐릭터가 떠 있습니다. 들은 말과 지금 하는 일이 그 아래에 보입니다.")
                .font(.system(size: 12)).foregroundStyle(.secondary).padding(.top, 10)
        }
    }

    private var tips: some View {
        VStack(alignment: .leading, spacing: 0) {
            title("알아 두면 좋은 것", "나머지는 쓰면서 말로 물어보면 됩니다.")
            row("stop.circle", "멈추기", "\"멈춰\", \"잠깐만\"이라고 말하거나 Esc 를 두 번 누릅니다. \"계속해\"라고 하면 멈춘 자리에서 이어 갑니다.")
            row("person.wave.2", "내 목소리를 익힙니다", "일을 스무 번쯤 시키면 그 목소리를 주인으로 정하고, 그 뒤로는 다른 사람의 말에 반응하지 않습니다. 정해질 때 알려 드립니다.")
            row("cursorarrow.rays", "자리를 뺏지 않습니다", "직접 마우스나 키보드를 쓰면 비서는 기다립니다.")
            row("clock", "때를 정해 시킬 수 있습니다", "\"10분 뒤에\", \"매일 오전 10시에\"처럼 말하면 그때 합니다.")
            row("keyboard", "듣기 켜고 끄기", "\(Prefs.hotKeyLabel) 를 누르거나 메뉴 막대의 아이콘에서 바꿉니다.")
        }
    }
}

@MainActor
final class OnboardingWindow: NSWindow {
    let model: OnboardingModel
    init(model: OnboardingModel) {
        self.model = model
        super.init(contentRect: .init(x: 0, y: 0, width: 720, height: 540), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        title = "립싱크 처음 설정"
        titlebarAppearsTransparent = true
        isReleasedWhenClosed = false
        contentView = NSHostingView(rootView: OnboardingView(model: model))
        center()
    }

    /// 창을 닫는 것도 처음 설정을 마친 것으로 본다. 다음에 다시 뜨지 않는다.
    private var closed = false
    override func close() {
        super.close()
        guard !closed else { return }
        closed = true
        model.stopWatching()
        model.onFinish()
    }

    /// 화면을 그림으로 남긴다(점검용).
    func snapshot(to url: URL) {
        let p = Process()
        p.executableURL = URL(filePath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l", String(windowNumber), url.path]
        try? p.run()
        p.waitUntilExit()
    }
}
