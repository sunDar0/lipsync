import AppKit
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI

/// 사용자가 설정 창에서 고른 값. 고르지 않은 것은 추천값을 쓴다.
@MainActor
enum Prefs {
    static let recommendedModel = "claude-opus-5-5"
    static let recommendedEffort = "low"
    private static let d = UserDefaults.standard

    /// nil 이면 추천 모델.
    static var model: String? {
        get { d.string(forKey: "model") }
        set { d.set(newValue, forKey: "model") }
    }
    /// nil 이면 추천 깊이.
    static var effort: String? {
        get { d.string(forKey: "effort") }
        set { d.set(newValue, forKey: "effort") }
    }
    /// 사용자가 직접 쓰다가 손을 뗀 뒤 비서가 기다리는 시간.
    static var awaySec: Double {
        get { d.object(forKey: "awaySec") as? Double ?? 30 }
        set { d.set(newValue, forKey: "awaySec") }
    }
    /// 듣기를 켜고 끄는 단축키. 조합 글쇠는 Carbon 값이다.
    static var hotKey: (code: Int, mods: Int) {
        get { (d.object(forKey: "hotKeyCode") as? Int ?? kVK_Space, d.object(forKey: "hotKeyMods") as? Int ?? (controlKey | optionKey)) }
        set { d.set(newValue.code, forKey: "hotKeyCode"); d.set(newValue.mods, forKey: "hotKeyMods") }
    }
    static var hotKeyLabel: String {
        let k = hotKey
        let mods = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")].filter { k.mods & $0.0 != 0 }.map(\.1).joined()
        let name = Hands.keyName(CGKeyCode(k.code)) ?? "글쇠 \(k.code)"
        return mods + (name.count == 1 ? name.uppercased() : name.prefix(1).uppercased() + name.dropFirst())
    }

    static func effortName(_ e: String) -> String {
        ["low": "낮음", "medium": "보통", "high": "높음", "xhigh": "매우 높음", "max": "최대"][e] ?? e
    }
    /// 점검 실행은 자료 폴더를 환경 변수로 바꿔 쓴다.
    static var guides: URL { ProcessInfo.processInfo.environment["LIPSYNC_GUIDES"].map { URL(filePath: $0) } ?? Brain.guides }
    static var history: URL { ProcessInfo.processInfo.environment["LIPSYNC_HISTORY"].map { URL(filePath: $0) } ?? Brain.history }
}

@MainActor
final class SettingsModel: ObservableObject {
    struct Choice: Identifiable, Equatable { let value: String, name: String, about: String, efforts: [String]; var id: String { value } }
    struct Plan: Identifiable { let id: Int, what: String, when: String }
    struct Veil: Identifiable { let key: String, name: String, whole: Bool; var id: String { key + (whole ? "a" : "w") } }
    struct Sent: Identifiable { let id: Int, when: String, kind: String, to: String, task: String }
    struct Skipped: Identifiable { let id: Int, text: String }
    /// 점검 한 줄. ok 가 nil 이면 아직 알아보는 중이다.
    struct Check: Identifiable {
        enum Fix { case url(String), pane(String), tab(Int) }
        let id: String, name: String, ok: Bool?, detail: String
        var fix: (label: String, go: Fix)? = nil
    }

    @Published var tab = 0
    /// 길어진 목록을 따로 펼쳐 보는 창. 탭 안에는 스크롤이 생기지 않게 몇 줄만 둔다.
    @Published var listing: String?
    // Claude
    @Published var connected = false
    @Published var trouble = ""
    @Published var choices: [Choice] = []
    @Published var model: String? = Prefs.model
    @Published var effort: String? = Prefs.effort
    @Published var loggingIn = false
    // 일반
    @Published var atLogin = false
    @Published var panelShown = true
    @Published var hotKey = Prefs.hotKeyLabel
    @Published var recording = false
    @Published var awaySec = Prefs.awaySec
    // 듣기와 말하기
    @Published var speaks = false
    @Published var filtersSpeakers = true
    @Published var voice = Voice.Summary(mode: "learning", asked: 0, need: 20, ready: false)
    @Published var skipped: [Skipped] = []
    // 안전과 사생활
    @Published var veils: [Veil] = []
    @Published var trusted: [String] = []
    @Published var sent: [Sent] = []
    @Published var granted: [OnboardingModel.Permission: Bool] = [:]
    // 점검
    @Published var checks: [Check] = []
    @Published var brainUp = false
    /// 점검이 겹쳐 돌 때 마지막 것만 남긴다.
    private var checking = 0
    // 일과 기억
    @Published var plans: [Plan] = []
    @Published var notes: [URL] = []

    var command: (path: String, args: [String]) = ("", [])
    var onBrainPrefs: () -> Void = {}
    var onToken: (String) -> Bool = { _ in false }
    var onDeleteToken: () -> Void = {}
    var onPanel: (Bool) -> Void = { _ in }
    var onHotKey: () -> Bool = { true }
    var onSpeaks: (Bool) -> Void = { _ in }
    var onFilter: (Bool) -> Void = { _ in }
    var onVoice: (String) -> Void = { _ in }
    var onAdopt: (Int) -> Void = { _ in }
    var onUnveil: (Veil) -> Void = { _ in }
    var onUntrust: (String) -> Void = { _ in }
    var onUnschedule: (Int) -> Void = { _ in }
    var onClearHistory: () -> Void = {}
    var onOnboarding: () -> Void = {}
    /// 앱이 쥐고 있는 상태를 다시 읽어 온다.
    var onReload: () -> Void = {}
    private var monitor: Any?
    /// 화면만 찍는 점검에서는 키체인을 건드리지 않는다.
    var readsToken = true

    /// 묶음 앱으로 돌 때만 로그인 항목으로 등록할 수 있다.
    var canLogin: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    /// 추천을 맨 앞에 두고, 같은 모델이 두 번 나오지 않게 한 목록.
    var others: [Choice] {
        var seen: Set<String> = [Prefs.recommendedModel]
        var out = choices.filter { seen.insert($0.value).inserted }
        if let m = model, m != Prefs.recommendedModel, !out.contains(where: { $0.value == m }) { out.append(Choice(value: m, name: m, about: "", efforts: [])) }
        return out
    }
    var recommendedName: String { choices.first { $0.value == Prefs.recommendedModel && !$0.name.hasPrefix("Default") }?.name ?? "Opus 5.5" }
    var about: String { choices.last { $0.value == (model ?? Prefs.recommendedModel) && !$0.about.isEmpty }?.about ?? "" }
    /// 고른 모델이 받는 깊이 단계.
    var efforts: [String] {
        let all = choices.first { $0.value == (model ?? Prefs.recommendedModel) }?.efforts ?? ["low", "medium", "high"]
        return all.filter { $0 != Prefs.recommendedEffort }
    }

    func setModel(_ m: String?) {
        model = m
        Prefs.model = m
        // 고른 모델이 받지 않는 깊이면 추천으로 되돌린다.
        if let e = effort, !efforts.contains(e) { effort = nil; Prefs.effort = nil }
        onBrainPrefs()
    }
    func setEffort(_ e: String?) {
        effort = e
        Prefs.effort = e
        onBrainPrefs()
    }

    func reload() {
        onReload()
        if readsToken { connected = TokenStore.load() != nil }
        atLogin = canLogin && SMAppService.mainApp.status == .enabled
        for p in OnboardingModel.Permission.allCases { granted[p] = p.granted }
        let fm = FileManager.default
        let decoder = JSONDecoder()

        struct Entry: Decodable { let id: Int, what: String, at: Double, `repeat`: String, level: String }
        let format = DateFormatter()
        format.locale = Locale(identifier: "ko_KR")
        format.dateFormat = "M월 d일 (E) HH:mm"
        let repeats = ["none": "", "daily": "매일 · ", "weekdays": "평일마다 · ", "weekly": "매주 · "]
        let levels = ["exact": "정각에", "urgent": "급함", "normal": "보통", "idle": "한가할 때"]
        let entries = (try? decoder.decode([Entry].self, from: Data(contentsOf: Prefs.guides.appending(path: "schedule.json")))) ?? []
        plans = entries.sorted { $0.at < $1.at }.map {
            Plan(id: $0.id, what: $0.what, when: (repeats[$0.repeat] ?? "") + format.string(from: Date(timeIntervalSince1970: $0.at / 1000)) + " · " + (levels[$0.level] ?? $0.level))
        }

        notes = ((try? fm.contentsOfDirectory(at: Prefs.guides.appending(path: "programs"), includingPropertiesForKeys: nil)) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix(".") }.sorted { $0.lastPathComponent < $1.lastPathComponent }

        let out = Prefs.history.appending(path: "outgoing")
        trusted = ((try? decoder.decode([String].self, from: Data(contentsOf: out.appending(path: "trusted.json")))) ?? []).sorted()
        struct Line: Decodable { let at: String, kind: String, to: String, task: String? }
        let days = ((try? fm.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "jsonl" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }.prefix(7)
        var rows: [Sent] = []
        for day in days {
            let lines = ((try? String(contentsOf: day, encoding: .utf8)) ?? "").split(separator: "\n").reversed()
            for l in lines where rows.count < 50 {
                guard let e = try? decoder.decode(Line.self, from: Data(l.utf8)) else { continue }
                rows.append(Sent(id: rows.count, when: day.deletingPathExtension().lastPathComponent.suffix(5) + " " + e.at.prefix(5), kind: e.kind, to: e.to, task: e.task ?? ""))
            }
        }
        sent = rows
        diagnose()
    }

    /// 이 맥이 립싱크를 돌릴 준비가 됐는지 하나씩 알아본다. 아무것도 바꾸지 않고 읽기만 한다.
    func diagnose() {
        checking += 1
        let turn = checking
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let parts = Brain.script.map { FileManager.default.fileExists(atPath: $0.path) } == true
            && Brain.claude.map { FileManager.default.isExecutableFile(atPath: $0.path) } == true
        var rows: [Check] = [
            Check(id: "os", name: "macOS", ok: true, detail: "\(v.majorVersion).\(v.minorVersion)"),
            Check(id: "parts", name: "앱 구성 요소", ok: parts, detail: parts ? "모두 있습니다" : "앱이 온전하지 않습니다. 다시 설치해 주세요."),
            Check(id: "node", name: "Node.js", ok: nil, detail: "찾는 중…"),
            Check(id: "login", name: "Claude 로그인", ok: connected, detail: connected ? "연결됨" : "로그인이 필요합니다", fix: connected ? nil : ("로그인하기", .tab(1))),
            Check(id: "brain", name: "두뇌", ok: brainUp, detail: brainUp ? "돌고 있습니다" : (trouble.isEmpty ? "돌고 있지 않습니다" : trouble))
        ]
        for p in OnboardingModel.Permission.allCases {
            let on = granted[p] == true
            rows.append(Check(id: "p" + p.pane, name: p.rawValue, ok: on, detail: on ? "켜짐" : "꺼져 있습니다", fix: on ? nil : ("설정 열기", .pane(p.pane))))
        }
        rows.append(Check(id: "speech", name: "한국어 받아쓰기", ok: nil, detail: "확인하는 중…"))
        rows.append(Check(id: "voice", name: "목소리 구분 모델", ok: voice.ready, detail: voice.ready ? "준비됨" : "아직 준비되지 않았습니다. 처음에는 인터넷에서 내려받습니다."))
        checks = rows
        func set(_ c: Check) {
            guard turn == checking, let i = checks.firstIndex(where: { $0.id == c.id }) else { return }
            checks[i] = c
        }
        Task {
            // 설치된 Node.js 마다 판을 물어보느라 잠깐 걸린다. 화면을 멈추지 않게 따로 돌린다.
            let node = await Task.detached { Brain.node() }.value
            let need = Brain.needs.map(String.init).joined(separator: ".")
            set(Check(id: "node", name: "Node.js", ok: node != nil, detail: node ?? "\(need) 이상이 없습니다. 설치한 뒤 앱을 다시 시작해 주세요.",
                      fix: node == nil ? ("내려받기", .url("https://nodejs.org/ko/download")) : nil))
            let speech = await Ears.speechReady()
            set(Check(id: "speech", name: "한국어 받아쓰기", ok: speech.ok, detail: speech.detail))
        }
    }

    func setAtLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch { NSLog("로그인 항목: %@", error.localizedDescription) }
        atLogin = SMAppService.mainApp.status == .enabled
    }

    /// 다음에 누르는 글쇠 조합을 단축키로 삼는다. Esc 는 그만둔다.
    func recordHotKey() {
        guard monitor == nil else { return }
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            MainActor.assumeIsolated {
                guard let self else { return }
                let f = e.modifierFlags
                let mods = (f.contains(.control) ? controlKey : 0) | (f.contains(.option) ? optionKey : 0) | (f.contains(.shift) ? shiftKey : 0) | (f.contains(.command) ? cmdKey : 0)
                // 글자만으로는 단축키가 되지 않는다. 조합 글쇠가 하나는 있어야 한다.
                if e.keyCode != UInt16(kVK_Escape), mods & (controlKey | optionKey | cmdKey) != 0 {
                    let before = Prefs.hotKey
                    Prefs.hotKey = (Int(e.keyCode), mods)
                    if !self.onHotKey() {
                        Prefs.hotKey = before
                        _ = self.onHotKey()
                        self.trouble = "그 단축키는 다른 앱이 쓰고 있습니다."
                    }
                    self.hotKey = Prefs.hotKeyLabel
                } else if e.keyCode != UInt16(kVK_Escape) { return }
                self.recording = false
                if let m = self.monitor { NSEvent.removeMonitor(m) }
                self.monitor = nil
            }
            return nil
        }
    }

    func trash(_ note: URL) {
        try? FileManager.default.trashItem(at: note, resultingItemURL: nil)
        reload()
    }
    /// 두뇌가 파일을 고쳐 쓴 뒤에 다시 읽는다.
    func reloadSoon() {
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            reload()
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    private let accent = Color(red: 0.93, green: 0.25, blue: 0.62)

    var body: some View {
        // TabView 를 쓰지 않는다. macOS 26.1 에서 한 번 본 탭으로 돌아가면 접근성 갱신이 순환에 빠져
        // "AttributeGraph: cycle detected" 를 끝없이 찍으며 앱이 멈춘다.
        // 고른 탭 하나만 그리면 생기지 않는다.
        VStack(spacing: 0) {
            Picker("설정 항목", selection: $model.tab) {
                Text("일반").tag(0)
                Text("Claude").tag(1)
                Text("듣기와 말하기").tag(2)
                Text("안전과 사생활").tag(3)
                Text("일과 기억").tag(4)
                Text("점검").tag(5)
            }
            .pickerStyle(.segmented).labelsHidden().padding(10)
            switch model.tab {
            case 0: general
            case 1: claude
            case 2: listening
            case 3: safety
            case 4: memory
            default: doctor
            }
        }
        .frame(width: 720, height: 700)
        .scrollDisabled(true)
        .tint(accent)
        .sheet(isPresented: $model.loggingIn) { login }
        .sheet(isPresented: Binding(get: { model.listing != nil }, set: { if !$0 { model.listing = nil } })) { listing }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    private func empty(_ text: String) -> some View { Text(text).foregroundStyle(.secondary) }
    /// 탭 안에는 두 줄까지만 보이고, 더 있으면 따로 펼쳐 본다.
    private static let shown = 2
    @ViewBuilder private func more(_ kind: String, _ count: Int) -> some View {
        if count > Self.shown { Button("모두 보기 (\(count)개)…") { model.listing = kind } }
    }

    private func veilRow(_ v: SettingsModel.Veil) -> some View {
        HStack {
            Text(v.name + (v.whole ? " 전체" : " 의 창 하나"))
            Spacer()
            Button("다시 보이기") { model.onUnveil(v) }
        }
    }
    private func trustRow(_ host: String) -> some View {
        HStack {
            Text(host)
            Spacer()
            Button("허락 거두기") { model.onUntrust(host); model.reloadSoon() }
        }
    }
    private func sentRow(_ s: SettingsModel.Sent) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(s.when)  \(s.kind): \(s.to)").font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
            if !s.task.isEmpty { Text("시킨 말: \(s.task)").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1) }
        }
    }
    private func planRow(_ p: SettingsModel.Plan) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(p.what).lineLimit(1)
                Text(p.when).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            Button("취소") { model.onUnschedule(p.id); model.reloadSoon() }
        }
    }
    private func noteRow(_ n: URL) -> some View {
        HStack {
            Text(n.deletingPathExtension().lastPathComponent)
            Spacer()
            Button("열기") { NSWorkspace.shared.open(n) }
            Button("지우기") { model.trash(n) }
        }
    }
    private func skippedRow(_ s: SettingsModel.Skipped) -> some View {
        HStack {
            Text(s.text).lineLimit(1)
            Spacer()
            Button("내 목소리예요") { model.onAdopt(s.id); model.reload() }
        }
    }

    private var listing: some View {
        let title = ["veils": "보지 않게 가려 둔 것", "trusted": "묻지 않고 열도록 허락한 사이트", "sent": "밖으로 나간 것", "plans": "잡아 둔 일정",
                     "notes": "익힌 사용법", "skipped": "다른 목소리라 넘긴 말"][model.listing ?? ""] ?? ""
        return VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            List {
                switch model.listing {
                case "veils": ForEach(model.veils) { veilRow($0) }
                case "trusted": ForEach(model.trusted, id: \.self) { trustRow($0) }
                case "sent": ForEach(model.sent) { sentRow($0) }
                case "plans": ForEach(model.plans) { planRow($0) }
                case "notes": ForEach(model.notes, id: \.self) { noteRow($0) }
                default: ForEach(model.skipped) { skippedRow($0) }
                }
            }
            .frame(width: 560, height: 360)
            HStack {
                if model.listing == "sent" { hint("보낸 글의 내용은 남기지 않고, 어디로 얼마나 갔는지만 30일 동안 둡니다. 최근 50개입니다.") }
                Spacer()
                Button("닫기") { model.listing = nil }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
    }

    private var general: some View {
        Form {
            Section {
                Toggle("맥을 켤 때 자동으로 시작", isOn: Binding(get: { model.atLogin }, set: { model.setAtLogin($0) })).disabled(!model.canLogin)
                if !model.canLogin { hint("설치한 앱으로 열었을 때만 켤 수 있습니다.") }
                Toggle("캐릭터 보이기", isOn: Binding(get: { model.panelShown }, set: { model.panelShown = $0; model.onPanel($0) }))
            }
            Section {
                LabeledContent("듣기 켜고 끄기") {
                    Button(model.recording ? "누를 조합을 입력하세요 (Esc 취소)" : model.hotKey) { model.recordHotKey() }
                }
                LabeledContent("내가 쓰다가 손을 떼면") {
                    Stepper("\(Int(model.awaySec))초 뒤에 이어서 일하기", value: Binding(get: { model.awaySec }, set: { model.awaySec = $0; Prefs.awaySec = $0 }), in: 10...300, step: 10)
                }
                hint("비서가 일하는 중에 직접 마우스나 키보드를 쓰면 비서는 기다립니다. 이 시간 동안 입력이 없으면 다시 이어 갑니다.")
            }
            Section {
                Button("처음 설정 다시 보기…") { model.onOnboarding() }
            }
            Section {
                LabeledContent("버전", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "개발용 실행")
                // 라이선스 모음은 설치한 앱에만 들어 있다.
                if let licenses = Bundle.main.resourceURL?.appending(path: "licenses"), FileManager.default.fileExists(atPath: licenses.path) {
                    LabeledContent("이 앱과 함께 쓰는 오픈 소스") { Button("라이선스 보기…") { NSWorkspace.shared.open(licenses) } }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var claude: some View {
        Form {
            Section("연결") {
                LabeledContent("상태") {
                    HStack(spacing: 6) {
                        Image(systemName: model.connected ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(model.connected ? .green : .orange)
                        Text(model.connected ? "토큰이 키체인에 있습니다" : "연결되지 않았습니다")
                    }
                }
                if !model.trouble.isEmpty { hint(model.trouble) }
                HStack {
                    Button(model.connected ? "다시 로그인…" : "로그인…") { model.loggingIn = true }
                    Button("토큰 지우기", role: .destructive) { model.onDeleteToken(); model.reload() }.disabled(!model.connected)
                }
            }
            Section("모델") {
                Picker("모델", selection: Binding(get: { model.model ?? "" }, set: { model.setModel($0.isEmpty ? nil : $0) })) {
                    Text("\(model.recommendedName) (추천)").tag("")
                    ForEach(model.others) { Text($0.name).tag($0.value) }
                }
                if !model.about.isEmpty { hint(model.about) }
                Picker("생각 깊이", selection: Binding(get: { model.effort ?? "" }, set: { model.setEffort($0.isEmpty ? nil : $0) })) {
                    Text("\(Prefs.effortName(Prefs.recommendedEffort)) (추천)").tag("")
                    ForEach(model.efforts, id: \.self) { Text(Prefs.effortName($0)).tag($0) }
                }
                hint("추천값은 화면 조작을 빠르게 하고, 막혔을 때만 한 단계 깊게 생각합니다. 깊게 할수록 한 걸음마다 오래 걸리고 사용량이 늡니다. 결과를 살피는 감독은 언제나 보통 이상으로 생각합니다.")
                hint("바꾸면 하던 일이 끝난 뒤 새로 연결합니다. 이때 방금까지의 대화 기억은 새로 시작하고, 익힌 사용법과 작업 기록은 그대로입니다.")
                if model.choices.isEmpty { hint("연결되면 이 계정으로 쓸 수 있는 모델이 여기에 나옵니다.") }
            }
        }
        .formStyle(.grouped)
    }

    private var login: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Claude 로그인").font(.headline)
            LoginTerminal(command: model.command) { o in
                switch o {
                case .started: model.trouble = ""
                case .token(let t):
                    model.trouble = model.onToken(t) ? "" : "키체인에 저장하지 못했습니다."
                    model.reload()
                    model.loggingIn = false
                case .failed(let why): model.trouble = why
                }
            }
            .frame(width: 640, height: 300).padding(10)
            .background(Color(red: 0.07, green: 0.06, blue: 0.10)).clipShape(RoundedRectangle(cornerRadius: 10))
            HStack {
                hint("아래 창을 누르고 엔터를 치면 브라우저가 열립니다. 토큰은 화면에 보이지 않고 키체인에 저장됩니다.")
                Spacer()
                Button("닫기") { model.loggingIn = false }
            }
        }
        .padding(18)
    }

    private var listening: some View {
        Form {
            Section {
                Toggle("답을 소리로 읽기", isOn: Binding(get: { model.speaks }, set: { model.speaks = $0; model.onSpeaks($0) }))
                Toggle("스피커 소리 걸러내기", isOn: Binding(get: { model.filtersSpeakers }, set: { model.filtersSpeakers = $0; model.onFilter($0) }))
                hint("맥에서 나는 소리가 마이크로 다시 들어와 명령으로 들리는 것을 줄입니다.")
            }
            Section("내 목소리") {
                LabeledContent("상태") {
                    switch model.voice.mode {
                    case "locked": Text("정해짐 · 이 목소리의 말만 듣습니다")
                    case "off": Text("꺼짐 · 누구의 말이든 듣습니다")
                    default: Text(model.voice.ready ? "익히는 중 · \(model.voice.asked) / \(model.voice.need)번" : "준비 중")
                    }
                }
                if model.voice.mode == "learning" {
                    ProgressView(value: Double(min(model.voice.asked, model.voice.need)), total: Double(max(model.voice.need, 1)))
                    hint("일을 시킨 횟수가 차면 가장 많이 시킨 목소리를 주인으로 정합니다. 그 전에는 누구의 말이든 듣습니다.")
                }
                if let n = model.voice.enrolled {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("아래 문장을 평소 말하듯 소리 내어 읽어 주세요. (\(n + 1) / \(Voice.sentences.count))").font(.callout)
                        Text(Voice.sentences[min(n, Voice.sentences.count - 1)]).font(.title3).bold()
                        if !model.voice.enrollNote.isEmpty { Text(model.voice.enrollNote).font(.callout).foregroundStyle(.orange) }
                    }
                    Button("등록 그만두기") { model.onVoice("enroll-cancel"); model.reload() }
                } else {
                    Button("내 목소리 지금 등록하기") { model.onVoice("enroll"); model.reloadSoon() }
                    hint(model.voice.enrollNote.isEmpty ? "문장 세 개를 읽으면 바로 주인 목소리로 정합니다. 여러 사람이 말하는 곳에서 쓸 때 좋습니다. 등록하지 않아도 쓰는 동안 저절로 익힙니다." : model.voice.enrollNote)
                }
                HStack {
                    Button("처음부터 다시 익히기") { model.onVoice("relearn"); model.reload() }
                    if model.voice.mode == "off" {
                        Button("목소리 가리기 켜기") { model.onVoice("on"); model.reload() }
                    } else {
                        Button("아무 목소리나 듣기") { model.onVoice("off"); model.reload() }
                    }
                }
            }
            Section("다른 목소리라 넘긴 말") {
                if model.skipped.isEmpty { empty("없습니다. 앱이 켜져 있는 동안의 최근 다섯 마디만 보이고, 파일로 남기지 않습니다.") }
                ForEach(model.skipped.suffix(Self.shown)) { skippedRow($0) }
                more("skipped", model.skipped.count)
            }
        }
        .formStyle(.grouped)
    }

    private var safety: some View {
        Form {
            Section("권한") {
                ForEach(OnboardingModel.Permission.allCases) { p in
                    LabeledContent(p.rawValue) {
                        HStack(spacing: 8) {
                            Image(systemName: model.granted[p] == true ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(model.granted[p] == true ? .green : .orange)
                            Button("설정 열기") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(p.pane)")!) }
                        }
                    }
                }
            }
            Section("보지 않게 가려 둔 것") {
                if model.veils.isEmpty { empty("없습니다. \"이 창은 보지 마\"라고 말하면 여기에 생깁니다.") }
                ForEach(model.veils.prefix(Self.shown)) { veilRow($0) }
                more("veils", model.veils.count)
            }
            Section("묻지 않고 열도록 허락한 사이트") {
                if model.trusted.isEmpty { empty("없습니다.") }
                ForEach(model.trusted.prefix(Self.shown), id: \.self) { trustRow($0) }
                more("trusted", model.trusted.count)
            }
            Section("밖으로 나간 것") {
                LabeledContent(model.sent.isEmpty ? "최근 기록이 없습니다" : "최근 \(model.sent.count)건") {
                    Button("보기…") { model.listing = "sent" }.disabled(model.sent.isEmpty)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var doctor: some View {
        Form {
            Section {
                ForEach(model.checks) { c in
                    LabeledContent {
                        HStack(spacing: 8) {
                            if let fix = c.fix {
                                Button(fix.label) {
                                    switch fix.go {
                                    case .url(let u): if let url = URL(string: u) { NSWorkspace.shared.open(url) }
                                    case .pane(let p): NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(p)")!)
                                    case .tab(let t): model.tab = t
                                    }
                                }
                            }
                            switch c.ok {
                            case true?: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            case false?: Image(systemName: "xmark.circle.fill").foregroundStyle(.orange)
                            case nil: ProgressView().controlSize(.small)
                            }
                        }
                    } label: {
                        Text(c.name)
                        Text(c.detail).lineLimit(2).truncationMode(.middle)
                    }
                }
            } header: {
                Text("이 맥에서 쓸 준비")
            } footer: {
                HStack {
                    hint(model.checks.contains { $0.ok == false } ? "주황색 항목을 해결하면 쓸 수 있습니다." : "모두 준비됐습니다.")
                    Spacer()
                    Button("다시 점검") { model.reload() }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var memory: some View {
        Form {
            Section("잡아 둔 일정") {
                if model.plans.isEmpty { empty("없습니다. \"10분 뒤에 …해 줘\"처럼 말하면 여기에 생깁니다.") }
                ForEach(model.plans.prefix(Self.shown)) { planRow($0) }
                more("plans", model.plans.count)
            }
            Section("익힌 사용법") {
                if model.notes.isEmpty { empty("아직 없습니다. 프로그램을 쓰면서 스스로 적어 둡니다.") }
                ForEach(model.notes.prefix(Self.shown), id: \.self) { noteRow($0) }
                more("notes", model.notes.count)
                if !model.notes.isEmpty { hint("지운 노트는 휴지통으로 갑니다.") }
            }
            Section("작업 기록") {
                HStack {
                    Button("기록 폴더 열기") {
                        try? FileManager.default.createDirectory(at: Prefs.history, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                        NSWorkspace.shared.open(Prefs.history)
                    }
                    Button("모두 지우기…", role: .destructive) { model.onClearHistory(); model.reload() }
                }
                hint("최근 30일 동안 시킨 말과 연 앱, 파일, 주소의 기록입니다.")
            }
        }
        .formStyle(.grouped)
    }
}

@MainActor
final class SettingsWindow: NSWindow {
    let model: SettingsModel
    init(model: SettingsModel) {
        self.model = model
        super.init(contentRect: .init(x: 0, y: 0, width: 720, height: 700), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = "립싱크 설정"
        isReleasedWhenClosed = false
        contentView = NSHostingView(rootView: SettingsView(model: model))
        center()
    }

    override func becomeKey() {
        super.becomeKey()
        model.reload()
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
