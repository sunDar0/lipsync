import AppKit
import SwiftUI

@MainActor
final class PanelModel: ObservableObject {
    enum Mode { case off, listening, working, speaking }
    @Published var mode = Mode.off
    @Published var heard = ""
    /// 비서가 받아들여 하고 있는 일. 들은 말 가운데 실제로 손을 댄 것만 들어온다.
    @Published var task = ""
    @Published var reply = ""
    /// 지금 하고 있는 단계.
    @Published var step = "" { didSet { waiting = step == Self.yielding } }
    /// 사용자가 직접 마우스나 키보드를 쓰고 있어 비서가 손을 떼고 기다리는 중이다.
    @Published private(set) var waiting = false
    nonisolated static let yielding = "직접 쓰시는 동안 기다리는 중"
    @Published var speaks = false
    /// 여러 일이 겹쳤거나 지켜보는 일이 있을 때의 목록.
    @Published var todos: [(what: String, state: String, note: String)] = []
    /// 마이크가 켜져 있다. 작업 중에도 계속 듣는다.
    @Published var hearing = false
    @Published var question: String?
    /// 승인 창에서 승인을 앞세울지. 사용자가 바로 그 일을 시켰을 때만 그렇고, 아니면 안전한 쪽인 취소를 앞세운다.
    @Published var favorsApprove = false
    @Published var draft = ""
    @Published var typing = false
    /// 지금 그려진 내용의 크기. 창은 이보다 크고, 나머지는 비어 있어 눌리지 않는다.
    var solid = CGSize.zero
    var onStop: () -> Void = {}
    var onResume: () -> Void = {}
    var onAnswer: (Bool) -> Void = { _ in }
    var onToggle: () -> Void = {}
    var onSpeaks: () -> Void = {}
    var onSubmit: (String) -> Void = { _ in }
    var onTyping: (Bool) -> Void = { _ in }
}

/// 최근 소리 크기들. 자주 바뀌므로 상태 바의 나머지와 따로 그린다.
@MainActor
final class Wave: ObservableObject {
    struct Bar { var height: CGFloat = 0; var voiced = false }
    static let count = 26
    @Published private(set) var bars = [Bar](repeating: Bar(), count: count)

    func push(_ level: Float, voiced: Bool) {
        // 작은 목소리도 보이도록 데시벨로 바꿔 -55 ~ -8 dB 를 0 ~ 1 로 펴고, 높낮이가 뚜렷하도록 살짝 휜다.
        let db = 20 * log10(max(level, 0.00001))
        let height = CGFloat(pow(min(max((db + 55) / 47, 0), 1), 1.6))
        // 마이크 버퍼가 한 박자 늦으면 0 이 섞여 깜박이므로 직전 값에서 서서히 내린다.
        let last = bars.last?.height ?? 0
        bars.removeFirst()
        bars.append(Bar(height: level == 0 ? last * 0.6 : height, voiced: voiced || (level == 0 && bars.last?.voiced == true && last > 0.2)))
    }

    func clear() { bars = [Bar](repeating: Bar(), count: Self.count) }
}

struct WaveView: View {
    @ObservedObject var wave: Wave
    var body: some View {
        HStack(spacing: 2) {
            ForEach(wave.bars.indices, id: \.self) { i in
                Capsule()
                    .fill(wave.bars[i].voiced ? Color.green : Color.secondary.opacity(0.5))
                    .frame(width: 2.5, height: 3 + 21 * wave.bars[i].height)
            }
        }
        .frame(height: 24)
        .animation(.linear(duration: 0.045), value: wave.bars.map(\.height))
        .accessibilityElement().accessibilityLabel("마이크 소리 크기")
    }
}

/// 화면 위 가운데에 떠 있는 캐릭터와 그 아래의 알약. 캐릭터의 모양으로 상태를, 알약으로 지금 하는 일을 알린다.
struct PanelView: View {
    @ObservedObject var model: PanelModel
    let wave: Wave
    @FocusState private var focus: Bool
    /// 방금 바뀐 단계. 알약에 잠깐 보였다가 시킨 일로 돌아간다.
    @State private var passing: String?
    /// 지금 들리고 있는 말. 말이 그치면 곧 사라진다.
    @State private var live: String?

    private var status: String {
        switch model.mode {
        case .off: "듣기 꺼짐"
        case .listening: "듣는 중"
        case .working: "작업 중"
        case .speaking: "말하는 중"
        }
    }
    private var keeping: Bool { model.todos.contains { $0.state == "keep" } }
    private var paused: Bool { model.todos.contains { $0.state == "paused" } }
    /// 알약에 적을 한 줄. 꺼져 있으면 알약을 감춘다.
    private var line: String? {
        switch model.mode {
        case .off: paused ? "멈춰 둔 일이 있어요" : nil
        // 듣기만 하고 있을 때는 알약을 감춘다. 입술의 색으로 켜져 있음을 안다.
        case .listening: live ?? (model.waiting ? model.step : nil) ?? model.todos.first { $0.state == "keep" }?.what ?? (paused ? "멈춰 둔 일이 있어요" : nil)
        case .speaking: status
        // 기다리는 중이라는 것은 잠깐 보였다 사라지지 않고 기다리는 내내 보인다.
        case .working: live ?? (model.waiting ? model.step : nil) ?? passing ?? model.todos.first { $0.state == "now" }?.what ?? (model.task.isEmpty ? status : model.task)
        }
    }
    /// 알약의 색조. 글을 읽지 않고도 누구의 말인지, 비서가 멈춰 있는지 알 수 있게 한다.
    private var tone: PillTone {
        if live != nil, model.mode == .listening || model.mode == .working { return .heard }
        if model.waiting || (model.mode != .working && paused && !keeping) { return .held }
        // 손을 움직이고 있지 않을 때는 물러나 보이게 한다: 계속하는 일의 쉬는 틈, 그리고 일하는 중에 새 단계 없이 시킨 일만 떠 있을 때.
        if model.mode == .listening && keeping { return .idle }
        if model.mode == .working && passing == nil { return .idle }
        return .plain
    }

    var body: some View {
        VStack(spacing: 6) {
            // 단추나 도움말 풍선을 쓰지 않는다. 시스템이 단추 둘레에 덧그리는 것이 없도록 그림에 누르는 동작만 붙인다.
            Avatar(wave: wave, mode: model.mode)
                .onTapGesture { model.onToggle() }
                .accessibilityElement()
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(status)
                .accessibilityAction { model.onToggle() }
                // 겹치는 곳에서는 입술이 알약 위에 온다.
                .zIndex(1)
            if model.typing {
                HStack(spacing: 8) {
                    TextField("시킬 일을 입력하세요", text: $model.draft)
                        .textFieldStyle(.plain).focused($focus).foregroundStyle(.white).frame(width: 280)
                        .onSubmit {
                            let t = model.draft
                            model.draft = ""
                            model.onTyping(false)
                            if !t.isEmpty { model.onSubmit(t) }
                        }
                        .onAppear { focus = true }
                    // Esc 로도, 다른 곳을 눌러도 닫히지만 눈에 보이는 길도 둔다.
                    Button { model.draft = ""; model.onTyping(false) } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white.opacity(0.85))
                            .frame(width: 20, height: 20).background(.white.opacity(0.16), in: Circle())
                    }
                    .buttonStyle(.plain).accessibilityLabel("입력 취소")
                }
                .pill(button: true).padding(.top, -12)
            } else if let line {
                HStack(spacing: 8) {
                    Text(line).lineLimit(1).truncationMode(.head).frame(maxWidth: 320).fixedSize()
                        .opacity(tone == .idle ? 0.82 : 1)
                        .id(line).transition(.opacity)
                    if model.mode == .working || model.mode == .speaking || keeping {
                        Button(action: model.onStop) {
                            Image(systemName: "stop.fill").font(.system(size: 8, weight: .bold)).foregroundStyle(.black)
                                .frame(width: 20, height: 20).background(.white, in: Circle())
                        }
                        .buttonStyle(.plain).accessibilityLabel("정지")
                    } else if paused {
                        // 멈춰 둔 일이 있다. 말하지 않고도 이어 가게 한다.
                        Button(action: model.onResume) {
                            Image(systemName: "play.fill").font(.system(size: 8, weight: .bold)).foregroundStyle(.black)
                                .frame(width: 20, height: 20).background(.white, in: Circle())
                        }
                        .buttonStyle(.plain).accessibilityLabel("이어 하기")
                    }
                }
                .pill(button: model.mode == .working || model.mode == .speaking || keeping || paused, tone: tone).padding(.top, -12)
                .animation(.easeInOut(duration: 0.2), value: tone)
            }
            if model.question != nil || model.todos.count > 1 {
                VStack(alignment: .leading, spacing: 6) {
                    if let q = model.question {
                        Text("실행할까요? \(q)").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white).fixedSize(horizontal: false, vertical: true)
                        // 두 단추가 같은 모양으로 붙어 있으면 잘못 누르기 쉽다. 양 끝으로 떼어 놓고, 눌러도 되는 쪽 하나만 채워서 앞세운다.
                        // 자리는 바꾸지 않는다: 취소는 늘 왼쪽, 승인은 늘 오른쪽. 시스템 단추는 글쇠를 받지 않는 이 창에서 둘 다 회색으로 보여 직접 그린다.
                        HStack(spacing: 8) {
                            Button { model.onAnswer(false) } label: { AnswerLabel(text: "취소", icon: "xmark", lead: !model.favorsApprove, colors: [.white, .white]) }
                                .buttonStyle(.plain)
                            Text("말로 해도 됩니다").font(.caption).foregroundStyle(.white.opacity(0.55)).frame(maxWidth: .infinity)
                            Button { model.onAnswer(true) } label: {
                                AnswerLabel(text: "승인", icon: "checkmark", lead: model.favorsApprove, colors: [PhotoLips.pink, Color(red: 0.55, green: 0.30, blue: 1.0)])
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.top, 2)
                    }
                    if model.todos.count > 1 {
                        ForEach(model.todos.suffix(5).indices, id: \.self) { i in
                            let t = model.todos[i]
                            let (icon, label) = switch t.state {
                            case "now": ("play.fill", "하는 중")
                            case "watch": ("hourglass", "끝나면 알림")
                            case "keep": ("repeat", "멈출 때까지")
                            case "paused": ("pause.fill", "멈춤")
                            default: ("circle", "다음 차례")
                            }
                            Label("\(label): \(t.what)", systemImage: icon).font(.system(size: 11)).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
                        }
                    }
                }
                .padding(12).frame(width: 340, alignment: .leading)
                // 읽고 정해야 하는 글이라 알약보다 조금 진하게 둔다.
                .background(.black.opacity(PillLook.alpha + 0.08), in: RoundedRectangle(cornerRadius: 14))
                .background { if PillLook.blur { BehindBlur().clipShape(RoundedRectangle(cornerRadius: 14)) } }
                .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: line)
        .task(id: model.heard) {
            guard !model.heard.isEmpty else { return live = nil }
            live = model.heard
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { live = nil }
        }
        .task(id: model.step) {
            guard !model.step.isEmpty else { return passing = nil }
            passing = model.step
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled { passing = nil }
        }
        .padding(.horizontal, 12).padding(.top, 4).padding(.bottom, 10)
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { $0.size } action: { model.solid = $0 }
        // 창의 크기는 바뀌지 않는다. 알약이 나타나고 사라져도 입술은 제자리에 있다.
        .frame(width: StatusPanel.size.width, height: StatusPanel.size.height, alignment: .top)
        .environment(\.colorScheme, .dark)
    }
}

private extension View {
    /// 캐릭터 아래의 알약 모양 칸.
    /// 검은 바탕은 그대로 두고 옅은 색조와 테두리만 바꾼다. 어떤 화면 위에서도 흰 글자가 읽혀야 한다.
    func pill(button: Bool = false, tone: PillTone = .plain) -> some View {
        font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.white)
            .padding(.leading, 14).padding(.trailing, button ? 6 : 14).padding(.vertical, 5)
            .frame(minHeight: 30)
            .background(tone.wash, in: Capsule())
            .background(.black.opacity(PillLook.alpha), in: Capsule())
            .background { if PillLook.blur { BehindBlur().clipShape(Capsule()) } }
            .overlay(Capsule().strokeBorder(tone.edge))
            .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
    }
}

/// 알약 바탕의 진하기. 점검할 때는 LIPSYNC_PILL_ALPHA, LIPSYNC_PILL_BLUR 로 바꿔 본다.
enum PillLook {
    /// 뒤 화면을 흐리게 비추므로 조금 옅어도 뒤의 글자와 섞이지 않는다. 더 옅게 하면 밝은 화면 위에서 검정과 회색 상태가 잘 갈리지 않는다.
    static let alpha = ProcessInfo.processInfo.environment["LIPSYNC_PILL_ALPHA"].flatMap(Double.init) ?? 0.62
    static let blur = ProcessInfo.processInfo.environment["LIPSYNC_PILL_BLUR"] != "0"
}

/// 창 뒤의 화면을 흐리게 비춘다. 바탕을 옅게 해도 뒤의 글자와 섞이지 않는다.
struct BehindBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// 승인 창의 단추 하나. 앞세우는 쪽은 채우고, 다른 쪽은 테두리만 둔다.
struct AnswerLabel: View {
    let text: String, icon: String
    let lead: Bool
    let colors: [Color]

    var body: some View {
        // 흰 바탕으로 채운 취소에는 검은 글자를 쓴다.
        let ink: Color = !lead ? .white.opacity(0.85) : colors.first == .white ? .black : .white
        Label(text, systemImage: icon).font(.system(size: 12, weight: lead ? .bold : .medium)).foregroundStyle(ink)
            .padding(.horizontal, 12).frame(height: 26)
            .background(LinearGradient(colors: lead ? colors : [.white.opacity(0.08), .white.opacity(0.08)], startPoint: .leading, endPoint: .trailing), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(lead ? 0 : 0.3)))
            .contentShape(Capsule())
    }
}

/// 알약의 색조.
enum PillTone {
    /// 지금 하고 있는 단계. 가장 또렷한 검정.
    case plain
    /// 손을 움직이고 있지 않다. 회색으로 물러난다.
    case idle
    /// 지금 들리는 말. 입술과 같은 빛깔.
    case heard
    /// 비서가 손을 떼고 기다리거나 멈춰 있다.
    case held

    private static let pink = Color(red: 1.0, green: 0.30, blue: 0.70), violet = Color(red: 0.55, green: 0.30, blue: 1.0)
    private static let amber = Color(red: 1.0, green: 0.62, blue: 0.10)

    var wash: LinearGradient {
        let colors: [Color] = switch self {
        case .plain: [.clear, .clear]
        case .idle: [.white.opacity(0.30), .white.opacity(0.30)]
        case .heard: [Self.pink.opacity(0.26), Self.violet.opacity(0.26)]
        case .held: [Self.amber.opacity(0.24), Self.amber.opacity(0.24)]
        }
        return LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
    }
    var edge: LinearGradient {
        let colors: [Color] = switch self {
        case .plain: [.white.opacity(0.12), .white.opacity(0.12)]
        case .idle: [.white.opacity(0.22), .white.opacity(0.22)]
        case .heard: [Self.pink.opacity(0.75), Self.violet.opacity(0.75)]
        case .held: [Self.amber.opacity(0.8), Self.amber.opacity(0.8)]
        }
        return LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
    }
}

/// 떠 있는 캐릭터. 앱 아이콘과 같은 입술만 둔다. 꺼지면 색이 빠지고, 일하는 중에는 빛이 숨 쉬듯 바뀐다.
struct Avatar: View {
    @ObservedObject var wave: Wave
    let mode: PanelModel.Mode
    var width: CGFloat = 66

    var body: some View {
        PhotoLipsView(wave: wave, mode: mode, width: width)
            // 아래 알약이 입술에 바짝 붙도록, 벌어질 자리로 남긴 빈 곳만큼 당긴다.
            // 입술 영역은 줄이지 않는다. 줄이면 아랫입술이 눌리지 않는다. 알약 쪽이 올라와 붙는다.
            .padding(.horizontal, 8).padding(.top, 4)
            .contentShape(Rectangle())
    }
}

/// 다른 앱의 포커스를 뺏지 않는 떠 있는 상태 바.
final class StatusPanel: NSPanel {
    /// 창의 크기. 내용이 가장 클 때(승인 요청과 할 일 목록)도 들어가도록 넉넉히 잡는다.
    static let size = CGSize(width: 420, height: 340)
    /// 창의 위 끝은 메뉴 막대 바로 밑에 둔다. 더 올리면 입술의 빛이 메뉴 막대에 반듯하게 잘려 네모처럼 보인다.
    static let lift: CGFloat = 3
    var wantsKey = false
    /// 가운데에서 옆으로 비켜 있는 거리. 0 이면 기본 자리.
    private var shift: CGFloat = 0
    private let model: PanelModel
    private var through: Timer?
    /// 상태 바가 있을 모니터.
    var display = Display.main { didSet { if display != oldValue { place() } } }
    private var homeScreen: NSScreen? {
        NSScreen.screens.first { $0.deviceDescription[.init("NSScreenNumber")] as? CGDirectDisplayID == display.id } ?? NSScreen.screens.first
    }
    /// 실제로 무언가 그려진 네모(AppKit 좌표). 창의 위 가운데에 있다.
    var solid: CGRect {
        let c = model.solid
        return CGRect(x: frame.midX - c.width / 2, y: frame.maxY - c.height, width: c.width, height: c.height)
    }

    init(model: PanelModel, wave: Wave) {
        self.model = model
        super.init(contentRect: .init(origin: .zero, size: Self.size), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        // 그림자는 캐릭터와 알약이 저마다 가진다. 창 전체에 두르면 빈 곳에 네모가 비친다.
        hasShadow = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = NSHostingView(rootView: PanelView(model: model, wave: wave))
        setContentSize(Self.size)
        // 빈 곳에서는 마우스를 받지 않아 아래 창이 그대로 눌린다. 내용 위에 올라왔을 때만 받는다.
        ignoresMouseEvents = true
        let t = Timer(timeInterval: 0.06, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isVisible else { return }
                let over = self.solid.contains(NSEvent.mouseLocation)
                if self.ignoresMouseEvents == over { self.ignoresMouseEvents = !over }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        through = t
    }

    override var canBecomeKey: Bool { wantsKey }

    /// 글로 시키는 칸을 열고 닫는다. 열려 있는 동안만 글쇠를 받는다.
    func typing(_ on: Bool) {
        guard model.typing != on else { return }
        model.typing = on
        wantsKey = on
        if on { makeKey() } else { model.draft = ""; resignKey(); orderFrontRegardless() }
    }

    /// 글 칸이 열려 있을 때 Esc 는 칸을 닫는다. 글 칸이 먼저 삼키지 않게 여기서 받는다.
    override func sendEvent(_ e: NSEvent) {
        if e.type == .keyDown, e.keyCode == 53, model.typing { return typing(false) }
        super.sendEvent(e)
    }

    /// 다른 창을 눌러 글쇠를 잃으면 칸을 닫는다. 열어 둔 채 남지 않게 한다.
    override func resignKey() {
        super.resignKey()
        if model.typing { typing(false) }
    }

    func place() {
        guard let s = homeScreen?.visibleFrame else { return }
        setFrameOrigin(.init(x: s.midX - frame.width / 2 + shift, y: s.maxY - frame.height + Self.lift))
    }

    /// 기본 위치인 화면 상단 가운데로 돌아간다.
    func home() {
        guard shift != 0 else { return }
        shift = 0
        place()
    }

    /// 화면 좌표(왼쪽 위 원점)의 점을 가리고 있으면 상단에 붙은 채 옆으로 비킨다.
    /// 아래로 내려가면 입력 칸과 Dock 을 가리고 눈이 멀리 따라가야 해서, 가린 만큼만 옆으로 민다.
    func avoid(_ p: CGPoint) {
        guard let h = NSScreen.screens.first?.frame.height, let s = homeScreen?.visibleFrame else { return }
        let mine = solid
        guard mine.insetBy(dx: -8, dy: -8).contains(CGPoint(x: p.x, y: h - p.y)) else { return }
        let gap: CGFloat = 24
        // 왼쪽으로 비키면 내용의 오른쪽 끝이, 오른쪽으로 비키면 왼쪽 끝이 그 점에서 gap 만큼 떨어진다.
        let left = shift - (mine.maxX - (p.x - gap)), right = shift + ((p.x + gap) - mine.minX)
        let room = (s.width - mine.width) / 2 - 8
        let fits = [left, right].filter { abs($0) <= room }
        // 가운데에서 덜 벗어나는 쪽으로 간다. 화면이 좁아 둘 다 안 되면 더 멀리 갈 수 있는 쪽 끝에 붙는다.
        shift = fits.min { abs($0) < abs($1) } ?? (p.x > s.midX ? -room : room)
        place()
    }
}

/// 비서가 누르는 자리를 잠깐 표시하는 고리.
@MainActor
final class PointerRing {
    private let window: NSWindow
    private var hide: Task<Void, Never>?

    init() {
        window = NSWindow(contentRect: .init(x: 0, y: 0, width: 44, height: 44), styleMask: .borderless, backing: .buffered, defer: false)
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.contentView = NSHostingView(rootView: Circle().strokeBorder(.orange, lineWidth: 4).padding(4))
    }

    func show(at p: CGPoint, seconds: Double = 0.7) {
        guard let h = NSScreen.screens.first?.frame.height else { return }
        window.setFrameOrigin(.init(x: p.x - 22, y: h - p.y - 22))
        window.orderFrontRegardless()
        hide?.cancel()
        hide = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { window.orderOut(nil) }
        }
    }
}

/// 사용자가 봐야 할 자리 옆에 띄우는 말풍선.
@MainActor
final class Note {
    private let window: NSWindow
    private var hide: Task<Void, Never>?

    init() {
        window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    func show(_ text: String, at p: CGPoint) {
        guard let h = NSScreen.screens.first?.frame.height else { return }
        let host = NSHostingView(rootView: NoteView(text: text))
        let size = host.fittingSize
        window.contentView = host
        window.setContentSize(size)
        let d = (Display.containing(p) ?? .main).bounds
        // 오른쪽에 자리가 없으면 왼쪽에 둔다.
        let x = p.x + 30 + size.width < d.maxX ? p.x + 30 : p.x - 30 - size.width
        let top = min(max(p.y - size.height / 2, d.minY + 30), d.maxY - size.height - 8)
        window.setFrameOrigin(.init(x: max(x, d.minX + 8), y: h - top - size.height))
        window.orderFrontRegardless()
        hide?.cancel()
        hide = Task {
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { window.orderOut(nil) }
        }
    }

    func close() {
        hide?.cancel()
        window.orderOut(nil)
    }
}

private struct NoteView: View {
    let text: String
    var body: some View {
        Text(text).font(.title3.weight(.medium)).foregroundStyle(.black)
            .frame(maxWidth: 320, alignment: .leading).fixedSize()
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(.orange, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// 답을 적어 일한 자리 근처에 띄우는 검은 말풍선. 누르면 사라진다.
@MainActor
final class Answer {
    private let window: NSPanel
    var onDismiss: () -> Void = {}

    init() {
        window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.level = .statusBar
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    }

    private var text = ""
    private var action: AnswerView.Action?

    /// 말풍선의 크기. 어디에 둘지 정하기 전에, 글이 다 나왔을 때의 크기로 잰다.
    /// action 을 주면 글 아래에 단추를 하나 단다(예: 권한 설정 열기).
    func measure(_ text: String, action: AnswerView.Action? = nil) -> CGSize {
        self.text = text
        self.action = action
        return NSHostingView(rootView: AnswerView(text: text, typed: false, action: action) {}).fittingSize
    }

    /// 왼쪽 위가 origin(화면 좌표, 위가 0)인 자리에 띄운다. 글은 한 글자씩 나온다.
    func show(at origin: CGPoint, size: CGSize) {
        guard let h = NSScreen.screens.first?.frame.height else { return }
        window.contentView = NSHostingView(rootView: AnswerView(text: text, action: action) { [weak self] in self?.onDismiss() }
            .frame(width: size.width, height: size.height, alignment: .topLeading))
        window.setContentSize(size)
        window.setFrameOrigin(.init(x: origin.x, y: h - origin.y - size.height))
        window.orderFrontRegardless()
    }

    func close() { window.orderOut(nil) }
}

struct AnswerView: View {
    let text: String
    /// 타자 치듯 한 글자씩 보여 준다. 크기를 잴 때는 끈다.
    var typed = true
    /// 말풍선 둘레에 비워 두는 폭. 그림자가 이 안에서 다 사라진다.
    static let margin: CGFloat = 24
    /// 글 아래에 다는 단추. 누르면 일을 하고 말풍선을 닫는다.
    struct Action { let label: String; let run: () -> Void }
    var action: Action?
    let dismiss: () -> Void
    @State private var shown = 0

    /// 글이 차지할 폭. 다 나왔을 때의 글로 재서, 한 글자씩 나오는 동안에도 변하지 않는다.
    private var width: CGFloat {
        let natural = (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13.5, weight: .medium)]).width
        return min(360, ceil(natural) + 2)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(typed ? String(text.prefix(shown)) : text).font(.system(size: 13.5, weight: .medium)).foregroundStyle(.white).lineLimit(14)
                // 폭을 정해 준다. 최대 폭만 주면 크기를 잴 때 한 줄로 계산되어, 줄이 넘어가는 글에서 아래가 모자란다.
                .frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            if let action {
                // 글쇠를 받지 않는 창에서는 시스템 단추가 회색으로 보인다. 직접 그린다.
                Label(action.label, systemImage: "arrow.up.forward.app").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.black)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.white, in: Capsule())
                    .contentShape(Capsule())
                    .onTapGesture { action.run(); dismiss() }
            }
        }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(minWidth: 30, minHeight: 36)
            // 긴 글을 읽는 곳이라 가장 진하게 둔다.
            .background(.black.opacity(PillLook.alpha + 0.12), in: RoundedRectangle(cornerRadius: 16))
            .background { if PillLook.blur { BehindBlur().clipShape(RoundedRectangle(cornerRadius: 16)) } }
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.14)))
            .contentShape(RoundedRectangle(cornerRadius: 16))
            .onTapGesture(perform: dismiss)
            .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
            // 그림자가 창 가장자리에서 잘리면 밝은 화면 위에서 네모난 테두리로 보인다. 그림자가 다 사라질 만큼 둘레를 비운다.
            .padding(Self.margin)
            .fixedSize()
            .task(id: text) {
                guard typed else { return }
                // 짧은 답은 또박또박, 긴 답은 3초 안에 다 나오도록 빨리 친다.
                let n = text.count
                let gap = min(0.035, 3.0 / Double(max(n, 1)))
                shown = 0
                while shown < n, !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(gap))
                    shown += max(1, Int(0.016 / gap))
                }
                shown = n
            }
    }
}
