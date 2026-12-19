import AppKit
import SwiftUI

@MainActor
final class PanelModel: ObservableObject {
    enum Mode { case off, listening, working, speaking }
    @Published var mode = Mode.off
    @Published var heard = ""
    @Published var reply = ""
    /// 지금 하고 있는 단계.
    @Published var step = ""
    @Published var speaks = false
    /// 여러 일이 겹쳤거나 지켜보는 일이 있을 때의 목록.
    @Published var todos: [(what: String, state: String, note: String)] = []
    /// 마이크가 켜져 있다. 작업 중에도 계속 듣는다.
    @Published var hearing = false
    @Published var question: String?
    @Published var draft = ""
    @Published var typing = false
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

struct PanelView: View {
    @ObservedObject var model: PanelModel
    let wave: Wave
    @FocusState private var focus: Bool

    private var tint: Color {
        switch model.mode {
        case .off: .secondary
        case .listening: .green
        case .working: .orange
        case .speaking: .blue
        }
    }
    private var status: String {
        switch model.mode {
        case .off: "듣기 꺼짐"
        case .listening: "듣는 중"
        case .working: "작업 중"
        case .speaking: "말하는 중"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let q = model.question {
                Text("실행할까요? \(q)").font(.headline).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("승인") { model.onAnswer(true) }.buttonStyle(.borderedProminent)
                    Button("취소") { model.onAnswer(false) }
                    Text("\"승인\" 또는 \"취소\"라고 정확히 말해도 됩니다").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 10) {
                Button(action: model.onToggle) {
                    HStack(spacing: 8) {
                        LipsView(wave: wave, mode: model.mode)
                        Text(status).foregroundStyle(tint)
                    }
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).help("듣기 켜기/끄기 (\(Prefs.hotKeyLabel))")
                if model.hearing { WaveView(wave: wave) }
                if model.typing {
                    TextField("시킬 일을 입력하세요", text: $model.draft)
                        .textFieldStyle(.roundedBorder).focused($focus)
                        .onSubmit {
                            let t = model.draft
                            model.draft = ""
                            model.onTyping(false)
                            if !t.isEmpty { model.onSubmit(t) }
                        }
                        .onAppear { focus = true }
                } else {
                    Text(model.heard.isEmpty ? " " : model.heard).lineLimit(1).truncationMode(.head)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button { model.onTyping(!model.typing) } label: { Image(systemName: "keyboard") }
                    .buttonStyle(.plain).accessibilityLabel("글로 입력")
                Button(action: model.onSpeaks) {
                    Image(systemName: model.speaks ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .foregroundStyle(model.speaks ? .primary : .secondary)
                }
                .buttonStyle(.plain).help(model.speaks ? "답을 소리로도 읽음" : "답을 글로만 표시")
                .accessibilityLabel(model.speaks ? "음성 답변 끄기" : "음성 답변 켜기")
                if model.mode == .working || model.mode == .speaking || model.todos.contains(where: { $0.state == "keep" }) {
                    Button("정지", action: model.onStop).help("Esc 두 번 또는 \"정지\"")
                } else if model.todos.contains(where: { $0.state == "paused" }) {
                    // 멈춰 둔 일이 있다. 말하지 않고도 이어 가게 한다.
                    Button("이어 하기", action: model.onResume).help("멈춰 둔 일을 이어서 합니다. \"계속해\"라고 말해도 됩니다.")
                }
            }
            if model.mode == .working, !model.step.isEmpty {
                Text(model.step).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            ForEach(model.todos.suffix(6).indices, id: \.self) { i in
                let t = model.todos[i]
                let (icon, label) = switch t.state {
                case "now": ("play.fill", "하는 중")
                case "watch": ("hourglass", "끝나면 알림")
                case "keep": ("repeat", "멈출 때까지")
                default: ("circle", "다음 차례")
                }
                Label("\(label): \(t.what)" + (t.note.isEmpty ? "" : " – \(t.note)"), systemImage: icon).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if !model.reply.isEmpty {
                Text(model.reply).font(.body).lineLimit(16).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(14)
        .frame(width: 520, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.12)))
    }
}

/// 다른 앱의 포커스를 뺏지 않는 떠 있는 상태 바.
final class StatusPanel: NSPanel {
    var wantsKey = false
    private var atTop = true
    /// 상태 바가 있을 모니터.
    var display = Display.main { didSet { if display != oldValue { place() } } }
    private var homeScreen: NSScreen? {
        NSScreen.screens.first { $0.deviceDescription[.init("NSScreenNumber")] as? CGDirectDisplayID == display.id } ?? NSScreen.screens.first
    }

    init(model: PanelModel, wave: Wave) {
        super.init(contentRect: .init(x: 0, y: 0, width: 520, height: 60), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let host = NSHostingController(rootView: PanelView(model: model, wave: wave))
        host.sizingOptions = [.preferredContentSize]
        contentViewController = host
    }

    override var canBecomeKey: Bool { wantsKey }

    func place() {
        guard let s = homeScreen?.visibleFrame else { return }
        setFrameOrigin(.init(x: s.midX - frame.width / 2, y: atTop ? s.maxY - frame.height - 12 : s.minY + 16))
    }

    /// 기본 위치인 화면 상단으로 돌아간다.
    func home() {
        guard !atTop else { return }
        atTop = true
        place()
    }

    /// 화면 좌표(왼쪽 위 원점)의 점을 가리고 있으면 반대편으로 옮긴다.
    func avoid(_ p: CGPoint) {
        guard let h = NSScreen.screens.first?.frame.height else { return }
        let flipped = CGPoint(x: p.x, y: h - p.y)
        guard frame.insetBy(dx: -8, dy: -8).contains(flipped) else { return }
        atTop = p.y > display.bounds.midY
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
