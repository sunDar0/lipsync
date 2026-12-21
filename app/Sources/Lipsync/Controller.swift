import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine

@MainActor
final class Controller: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let brain = Brain()
    private let ears = Ears()
    private let speaker = Speaker()
    let op = Operator()
    let model = PanelModel()
    private lazy var watcher = Watcher(elements: op.elements)
    private var askedAt = Date.distantPast
    /// 방금 두뇌에 넘긴 말. 비서가 손을 대면 알약에 시킨 일로 올린다.
    private var asked = ""
    private var proceeding: Task<Void, Never>?
    /// 멈추라고 할 때까지 되풀이하는 일이 있다. 차례 사이에 쉬는 동안에도 멈출 수 있어야 한다.
    private var keeping: Bool { model.todos.contains { $0.state == "keep" } }
    private var probeTimeUp = false
    /// 사용자가 정지 단추나 Esc 두 번으로 전부 멈췄다. 다시 시킬 때까지 앱이 스스로 이어 가지 않는다.
    private var stoppedByUser = false
    /// 지금 차례를 사용자가 아니라 앱이 스스로 시켰는지.
    private var appAsked = false
    /// 점검 실행: 정지 뒤에 스스로 다시 시작한 횟수.
    private var resumedAfterStop = 0
    /// 때가 됐지만 아직 시작하지 않은 일정. 사용자가 쓰는 중이거나 비서가 다른 일을 하는 중이라 기다린다.
    private var dues: [Int: Task<Void, Never>] = [:]
    /// 지금 하고 있는 일이 일정으로 시작된 것이면 그 일정.
    private var running: Brain.Due?
    /// 정각에 시작하려고 초를 세는 중인 일정. 사용자가 말리면 미룬다.
    private var counting: Brain.Due?
    private var nextDue: Date?
    private var permit: CheckedContinuation<Bool, Never>?
    private lazy var panel = StatusPanel(model: model, wave: ears.wave)
    private lazy var ring = PointerRing()
    private lazy var note = Note()
    private lazy var bubble = Answer()
    /// 이번 일에서 비서가 마지막으로 누른 자리. 답을 그 근처에 띄운다.
    private var lastPoint: (at: CGPoint, when: Date)?
    private var placing: Task<Void, Never>?
    private var statusItem: NSStatusItem?
    private var hotKey: EventHotKeyRef?
    private let voice = Voice()
    private var heardCount = 0
    private var monitors: [Any] = []

    private var busy = false
    /// 멈춘 뒤 두뇌가 실제로 끝날 때까지 늦게 도착하는 조작을 막는다.
    private var stopping = false
    private var tasks: [Int: Task<Void, Never>] = [:]
    private var chain: Task<Void, Never>?
    private var taskId = 0
    private var answer: CheckedContinuation<Bool, Never>?
    private var lastEsc = Date.distantPast
    private var lastError = ""
    private var replyWatch: AnyCancellable?
    private var replyFade: Task<Void, Never>?

    /// 답을 검은 말풍선으로 띄운다. 이번 일에서 화면을 조작했으면 일하던 창 옆이나 일한 자리에, 아니면 캐릭터 아래에 둔다.
    private func float(_ text: String) {
        placing?.cancel()
        guard !text.isEmpty, probe == nil else { return bubble.close() }
        let fix = replyFix.flatMap { $0.text == text ? $0.permission : nil }
        let size = bubble.measure(text, action: fix.map { p in .init(label: "\(p.rawValue) 설정 열기") { p.openSettings() } })
        let near = lastPoint.flatMap { $0.when > askedAt ? $0.at : nil }
        placing = Task { [weak self] in
            guard let self else { return }
            // 캐릭터와 알약이 있는 자리는 피한다.
            let h = NSScreen.screens.first?.frame.height ?? 0
            let solid = self.panel.solid
            let mine = CGRect(x: solid.minX, y: h - solid.maxY, width: solid.width, height: solid.height)
            // 화면을 건드리지 않은 답은 캐릭터 바로 아래에 둔다.
            let spot = self.op.actedAt > self.askedAt ? await self.op.quietSpot(for: size, near: near, avoiding: [mine])
                : CGPoint(x: mine.midX - size.width / 2, y: mine.maxY + 6 - AnswerView.margin)
            guard !Task.isCancelled, self.model.reply == text else { return }
            self.bubble.show(at: spot, size: size)
        }
    }

    /// 답은 사용자가 읽을 만큼 보인 뒤에 치운다. 자리에 없을 때 나온 답은 돌아와서 볼 때까지 남겨 둔다.
    private func fade(_ text: String) {
        replyFade?.cancel()
        // 되물은 말은 대답을 기다린다.
        guard !text.isEmpty, probe == nil, !text.hasSuffix("?") else { return }
        replyFade = Task { [weak self] in
            let shown = Date()
            var seen: Date?
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.model.reply == text else { return }
                // 일하는 중이거나 승인을 기다리는 동안에는 세지 않는다.
                if self.busy || self.answer != nil { seen = nil; continue }
                // 시킨 지 얼마 안 돼 나온 답은 보고 있다고 본다. 오래 걸린 일의 답은 마우스나 키보드를 쓸 때까지 기다린다.
                if seen == nil, self.op.hands.userIdle < 5 || shown.timeIntervalSince(self.askedAt) < 120 { seen = Date() }
                // 읽는 데 걸리는 시간: 짧은 답은 10초, 긴 답은 글자 수만큼 더.
                if let seen, Date().timeIntervalSince(seen) > max(10, Double(text.count) / 8) {
                    self.model.reply = ""
                    return
                }
            }
        }
    }

    /// 점검 실행이면 메뉴와 토큰 없이 명령 하나를 처리하고 끝낸다.
    let probe: Probe?
    init(probe: Probe?) {
        self.probe = probe
        super.init()
    }

    private var speaks: Bool {
        get { UserDefaults.standard.object(forKey: "speaks") as? Bool ?? false }
        set {
            UserDefaults.standard.set(newValue, forKey: "speaks")
            model.speaks = newValue
            if !newValue { speaker.stop() }
        }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        wire()
        panel.orderFrontRegardless()
        panel.place()
        if let probe {
            op.dryRun = probe.dryRun
            op.trace = { probe.log("  " + $0) }
            if let after = probe.stopAfter {
                Task {
                    try? await Task.sleep(for: .seconds(after))
                    probe.log("정지 요청")
                    probeTimeUp = true
                    let resting = !busy
                    stopAll()
                    // 쉬는 틈에 정지하면 끝나는 차례가 없어 점검이 끝나지 않는다. 여기서 지켜보고 끝낸다.
                    if resting {
                        let linger = ProcessInfo.processInfo.environment["LIPSYNC_PROBE_LINGER"].flatMap(Double.init) ?? 0
                        probe.log("쉬는 틈에 정지함. \(Int(linger))초 동안 지켜봄")
                        try? await Task.sleep(for: .seconds(linger))
                        probe.finish("정지 뒤 스스로 다시 시작한 횟수 \(resumedAfterStop). 남은 목록: " + model.todos.map { "\($0.state)=\($0.what.prefix(30))" }.joined(separator: " | "), failed: resumedAfterStop > 0)
                    }
                }
            }
            watchEscape()
            startBrain(token: nil)
            return
        }
        buildMenus()
        registerHotKey()
        watchEscape()
        let token = TokenStore.load()
        if let token { startBrain(token: token) }
        // 처음이거나 연결이 없으면 처음 설정을 연다. 권한도 거기서 하나씩 안내한다.
        if token == nil || !UserDefaults.standard.bool(forKey: "onboarded") { showOnboarding() } else { askPermissions() }
    }

    // MARK: - 설정

    private var settings: SettingsWindow?
    private var choices: [SettingsModel.Choice] = []
    /// 모델이나 생각 깊이를 바꿨다. 하던 일이 끝나면 새로 연결한다.
    private var brainPrefsChanged = false

    private func applyBrainPrefs() {
        guard !busy else { brainPrefsChanged = true; return }
        brainPrefsChanged = false
        if let t = TokenStore.load() { startBrain(token: t) }
    }

    @objc private func showSettings() {
        if let w = settings { w.makeKeyAndOrderFront(nil); NSApp.activate(); return }
        let m = SettingsModel()
        m.command = (Brain.claude?.path ?? "", ["setup-token"])
        m.onReload = { [weak self, weak m] in
            guard let self, let m else { return }
            m.choices = self.choices
            m.trouble = self.lastError
            m.brainUp = self.brain.running
            m.panelShown = self.panel.isVisible
            m.speaks = self.speaks
            m.filtersSpeakers = self.filtersSpeakers
            m.voice = self.voice.summary
            m.skipped = self.voice.skipped.enumerated().map { .init(id: $0.offset, text: $0.element.text) }
            m.veils = self.op.veiled.map { .init(key: $0.key, name: $0.name, whole: $0.whole) }.sorted { $0.name < $1.name }
        }
        m.onBrainPrefs = { [weak self] in self?.applyBrainPrefs() }
        m.onToken = { [weak self] token in
            do { try TokenStore.save(token) } catch { return false }
            self?.lastError = ""
            self?.startBrain(token: token)
            return true
        }
        m.onDeleteToken = { [weak self] in self?.deleteToken() }
        m.onPanel = { [weak self] on in if on { self?.panel.orderFrontRegardless() } else { self?.panel.orderOut(nil) } }
        m.onHotKey = { [weak self] in self?.bindHotKey() ?? false }
        m.onSpeaks = { [weak self] on in self?.speaks = on }
        m.onFilter = { [weak self] on in if on != self?.filtersSpeakers { self?.toggleEcho() } }
        m.onVoice = { [weak self] action in
            guard let self else { return }
            switch action {
            case "enroll": self.enroll(true)
            case "enroll-cancel": self.enroll(false)
            default: _ = self.voice.handle(["action": action])
            }
        }
        m.onAdopt = { [weak self] i in self?.voice.adopt(i) }
        m.onUnveil = { [weak self, weak m] v in
            Task {
                await self?.op.unveil(v.key, whole: v.whole)
                m?.reload()
            }
        }
        m.onUntrust = { [weak self] host in self?.brain.untrust(host) }
        m.onUnschedule = { [weak self] id in self?.brain.unschedule(id) }
        m.onClearHistory = { [weak self] in self?.clearHistory() }
        m.onOnboarding = { [weak self] in self?.showOnboarding() }
        let w = SettingsWindow(model: m)
        settings = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    // MARK: - 처음 설정

    private var onboarding: OnboardingWindow?

    @objc private func showOnboarding() {
        if let w = onboarding { w.makeKeyAndOrderFront(nil); NSApp.activate(); return }
        let m = OnboardingModel()
        m.command = (Brain.claude?.path ?? "", ["setup-token"])
        if TokenStore.load() != nil { m.link = .connected }
        m.onToken = { [weak self] token in
            do { try TokenStore.save(token) } catch { return false }
            self?.startBrain(token: token)
            return true
        }
        m.onPaste = { [weak self, weak m] in
            self?.changeToken()
            if TokenStore.load() != nil { m?.link = .connected }
        }
        m.onListen = { [weak self] in
            guard let self, !self.ears.listening else { return }
            self.toggleListening()
        }
        m.onRestart = {
            // 화면 기록 권한은 새로 켠 앱부터 적용된다.
            let p = Process()
            p.executableURL = URL(filePath: "/usr/bin/open")
            p.arguments = ["-n", Bundle.main.bundlePath]
            try? p.run()
            NSApp.terminate(nil)
        }
        m.onFinish = { [weak self] in
            UserDefaults.standard.set(true, forKey: "onboarded")
            let w = self?.onboarding
            self?.onboarding = nil
            w?.close()
        }
        let w = OnboardingWindow(model: m)
        onboarding = w
        // 다른 앱 뒤에 숨어 있다가 나중에 딸려 나오지 않게, 처음부터 맨 앞에 띄운다.
        w.orderFrontRegardless()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func wire() {
        model.speaks = speaks
        model.onSpeaks = { [weak self] in self?.toggleSpeaks() }
        op.hands.watchUser()
        watcher.onFinish = { [weak self] job, outcome in self?.finished(job, outcome) }
        op.onView = { [weak self] d in self?.panel.display = d }
        op.onStep = { [weak self] t in
            guard let self else { return }
            self.model.step = t
            // 손을 대기 시작했으면 방금 들은 말은 시킨 일이다. 그때부터 알약에 보인다.
            if !self.asked.isEmpty { (self.model.task, self.asked) = (self.asked, "") }
        }
        op.onNote = { [weak self] p, text in
            self?.panel.avoid(p)
            self?.ring.show(at: p, seconds: 15)
            self?.note.show(text, at: p)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }
        op.approve = { [weak self] what, asked in await self?.ask(what, asked: asked) ?? false }
        op.clearWay = { [weak self] p in self?.panel.avoid(p) }
        op.onPoint = { [weak self] p in
            self?.ring.show(at: p)
            self?.lastPoint = (p, Date())
        }
        brain.onEvent = { [weak self] e in self?.handle(e) }
        speaker.onChange = { [weak self] on in
            self?.ears.muted = on
            self?.refresh(speaking: on)
        }
        ears.onPause = { [weak self] in
            guard let self, !self.busy, self.answer == nil else { return }
            self.op.prepare()
        }
        ears.onPartial = { [weak self] t in self?.partial(t) }
        ears.onUtterance = { [weak self] t, rest in
            guard let self else { return }
            self.speechBegan = nil
            // 목소리를 등록하는 중이면 읽은 문장을 일로 받지 않는다.
            if self.voice.enrolling {
                if self.voice.enroll(self.ears.lastClip) { self.enrollDone() }
                self.model.heard = ""
                self.settings?.model.reload()
                self.op.release()
                return
            }
            // 주인 목소리가 정해졌으면 다른 사람의 말은 Claude 에게 넘기지 않는다.
            guard self.voice.accepts(self.ears.lastClip, text: t) else {
                self.probe?.log("다른 목소리라 넘김: \(t)")
                self.model.heard = "(다른 목소리라 넘김) \(t)"
                self.op.release()
                return
            }
            self.utterance(t, spoken: true, rest: rest)
        }
        voice.onLog = { [weak self] in self?.probe?.log($0) }
        voice.onDecided = { [weak self] text in
            guard let self else { return }
            self.probe?.log("주인 목소리 정함")
            // 방금 한 답을 지우지 않고 그 아래에 알린다.
            self.model.reply = [self.model.reply, text].filter { !$0.isEmpty }.joined(separator: "\n\n")
            if self.speaks, self.probe == nil { self.speaker.say(text) }
        }
        voice.start()
        replyWatch = model.$reply.removeDuplicates().sink { [weak self] text in
            self?.fade(text)
            self?.float(text)
        }
        bubble.onDismiss = { [weak self] in self?.model.reply = "" }
        model.onStop = { [weak self] in self?.stopAll() }
        model.onResume = { [weak self] in self?.utterance("계속해", spoken: false) }
        model.onAnswer = { [weak self] ok in self?.reply(ok) }
        model.onToggle = { [weak self] in self?.toggleListening() }
        model.onSubmit = { [weak self] t in self?.utterance(t) }
        model.onTyping = { [weak self] on in self?.panel.typing(on) }
        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.panel.place() }
        }
    }

    /// 모니터를 꽂거나 빼면 예전 화면을 버린다.
    private func screensChanged() {
        panel.display = Display.all.first { $0.id == panel.display.id } ?? .main
        panel.place()
        Task { await op.eyes.stop() }
    }

    // MARK: - 말 처리

    private func partial(_ text: String) {
        model.heard = text
        if busy || keeping || answer != nil || counting != nil, !halted, Phrases.isStop(text) {
            probe?.log("멈추라는 말로 들음: \(text)")
            halt()
            // 말이 끝내 확정되지 않아도 Claude 가 알 수 있게 한다.
            haltTimer = Task {
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled, halted { utterance(text, spoken: true) }
            }
        } else if busy, answer == nil, mayBeForMe() {
            // 무슨 말인지 알 때까지 손을 잠깐 멈춘다.
            op.hold()
        }
    }

    /// 목소리를 등록하느라 듣기를 켰는지. 끝나면 되돌린다.
    private var enrollTurnedOn = false

    private func enroll(_ on: Bool) {
        voice.enroll(on)
        if on, voice.enrolling, !ears.listening {
            enrollTurnedOn = true
            toggleListening()
        } else if !on {
            enrollDone()
        }
    }

    private func enrollDone() {
        if enrollTurnedOn, ears.listening { toggleListening() }
        enrollTurnedOn = false
    }

    /// 이 마디의 말이 들리기 시작한 때.
    private var speechBegan: Date?

    /// 일하는 중에 들리는 말이 나에게 하는 말일 수 있어 손을 멈출 만한지.
    /// 때를 맞춰 조작하는 중이면 멈추지 않고, 주인 목소리가 정해졌으면 그 목소리일 때만 멈춘다.
    private func mayBeForMe() -> Bool {
        let began = speechBegan ?? Date()
        speechBegan = began
        if op.realtime {
            probe?.log("빠른 규칙이 도는 중이라 말소리에 손을 멈추지 않음")
            return false
        }
        // 인식된 글은 소리보다 조금 늦게 온다. 그만큼 앞에서부터 본다.
        let who = voice.glance(ears.recent(min(3, Date().timeIntervalSince(began) + 0.5)))
        if who == .other { probe?.log("다른 목소리로 들려 손을 멈추지 않음") }
        return who == .owner || who == .undecided
    }

    /// 멈추라는 말이 들리면 손부터 멈춘다. 무엇을 그만두라는 뜻인지는 Claude 가 정한다.
    private var halted = false
    private var haltTimer: Task<Void, Never>?
    private func halt() {
        halted = true
        speaker.stop()
        reply(false)
        postpone()
        tasks.values.forEach { $0.cancel() }
        proceeding?.cancel()
        if busy { stopping = true }
        model.step = "멈췄어요"
    }

    /// 점검 기록용: 말이 끝난 뒤 지난 시간.
    private var sinceVoice: String {
        let v = ears.lastVoice
        return v == .distantPast ? "" : String(format: " (말 끝난 뒤 %.2f초)", Date().timeIntervalSince(v))
    }

    /// 들은 말은 모두 Claude 에게 넘긴다. 앱은 뜻을 가리지 않는다.
    func utterance(_ text: String, spoken: Bool = false, rest: TimeInterval? = nil) {
        defer { op.release() }
        if !spoken { voice.clear() }
        // 이어지는 말인지는 쉰 시간으로 자르지 않고 Claude 가 정한다. 여기서는 사실만 넘긴다.
        let before = rest == nil ? nil : lastHeard
        if spoken { lastHeard = text }
        // 사용자가 다시 시켰으니 멈춤은 풀린다.
        stoppedByUser = false
        // 말로 시켰으면 열어 둔 글 칸은 쓸 일이 없다.
        if spoken { panel.typing(false) }
        op.watchHeard(text)
        onboarding?.model.heard = text
        probe?.log("들음: \(text)" + sinceVoice + (before.map { " (앞 말 \"\($0)\" 뒤 \(String(format: "%.1f", rest ?? 0))초)" } ?? ""))
        model.heard = text
        haltTimer?.cancel()
        if !halted, Phrases.isStop(text), busy || keeping || answer != nil || counting != nil { halt() }
        // 승인을 기다리는 중에 들린 말은 대답인지 감독이 판단한다.
        if !halted, let what = model.question, answer != nil {
            probe?.log("승인 대답인지 감독에게 물음")
            return brain.judge(text, what: what)
        }
        let stopped = halted
        halted = false
        askClaude(text, before: before, rest: rest, halted: stopped, spoken: spoken)
    }

    private var lastHeard: String?

    private var lingering: Task<Void, Never>?

    /// 마이크로 들었고 아직 비서에게 한 말인지 가려지지 않은 말들.
    private var unjudged: Set<Int> = []

    private func askClaude(_ text: String, fromApp: Bool = false, before: String? = nil, rest: TimeInterval? = nil, halted: Bool = false, spoken: Bool = false) {
        if fromApp, probeTimeUp { resumedAfterStop += 1; probe?.log("정지 뒤에 앱이 스스로 일을 다시 시킴: \(text.prefix(60))") }
        guard brain.running else {
            setBusy(false)
            show("Claude 와 연결돼 있지 않습니다. 메뉴에서 토큰을 확인해 주세요.")
            return
        }
        askedAt = Date()
        if !fromApp { asked = text }
        heardCount += 1
        let uid = heardCount
        // 마이크로 들은 말은 주변 소리일 수 있다. 두뇌가 비서에게 한 말로 가렸을 때에야 새 말로 세어, 그 전에는 하던 조작과 빠른 규칙을 끊지 않는다.
        // 멈추라는 말과 글로 넣은 말, 앱이 보낸 소식은 바로 센다. 끊길 조작이 없을 때도 바로 센다.
        let gated = spoken && !fromApp && !halted
        if gated, busy || op.realtime { unjudged.insert(uid) } else { op.voiceCount += 1 }
        if fromApp { voice.clear() } else { voice.mark(uid) }
        model.step = ""
        lastError = ""
        let fresh = !busy
        // 앱이 스스로 이어 시키는 차례는 방금 나온 답을 지우지 않는다. 답이 뜬 직후에 이어 시키면 읽기도 전에 사라진다.
        appAsked = fromApp
        setBusy(true, clearsReply: !fromApp)
        Task {
            do {
                let o = try await op.prepared()
                // 새 일이면 지금 화면을 기억해 둔다. 끝난 뒤 어디가 바뀌었는지 보고 답을 그 옆에 둔다.
                if fresh { await op.remember() }
                var screen: [String: Any] = ["text": o.text]
                screen["image"] = o.image
                brain.user(text, screen: screen, fromApp: fromApp, before: before, rest: rest, halted: halted, uid: fromApp ? nil : uid, spoken: gated)
                probe?.log("Claude 에 보냄" + sinceVoice)
            } catch {
                show(error.localizedDescription)
                setBusy(false)
                probe?.finish(error.localizedDescription, failed: true)
            }
        }
    }

    /// 지켜보던 일이 끝났다. 하던 일이 있으면 마친 뒤에 알린다.
    private func finished(_ job: Watcher.Job, _ outcome: Watcher.Outcome) {
        if case .expired = outcome { brain.watched(job.id, ok: false) } else { brain.watched(job.id, ok: true) }
        Task {
            while busy || answer != nil || speaker.speaking { try? await Task.sleep(for: .milliseconds(300)) }
            probe?.log("지켜보기 끝: \(job.what) \(outcome)")
            switch outcome {
            case .look:
                askClaude("[앱 알림] 확인할 때가 됐다: \(job.what)." + (job.then.isEmpty ? "" : " 끝났으면 이어서 할 일: \(job.then)"), fromApp: true)
            case .done(let detail) where !job.then.isEmpty:
                askClaude("[앱 알림] 기다리던 일이 끝났다: \(job.what) (\(detail)). 사용자가 미리 시킨 다음 일: \(job.then)", fromApp: true)
            case .done(let detail):
                announce("\(job.what) 끝났어요." + (job.kind == "text" ? "" : " (\(detail))"))
                brain.note("(앱 알림) \(job.what) 끝남, \(detail)", place: nil)
            case .expired:
                announce("\(job.what): 정한 시간 안에 끝나지 않아 그만 지켜볼게요. 직접 확인해 주세요.")
                brain.note("(앱 알림) \(job.what) 시간 안에 끝나지 않음", place: nil)
            }
        }
    }

    private func announce(_ text: String) {
        show(text)
        guard probe == nil else { return }
        if speaks { speaker.say(text) } else { NSSound(named: "Glass")?.play() }
    }

    private func play(_ file: URL, _ probe: Probe) {
        probe.playing = true
        Task {
            do { try await ears.play(file: file) } catch { probe.log("소리 재생 실패: \(error.localizedDescription)") }
            probe.playing = false
            probe.log("소리 끝")
            if !busy { probe.finish(model.reply, failed: false) }
        }
    }

    private func handle(_ e: Brain.Event) {
        switch e {
        case .ready:
            guard let probe else { return }
            probe.log("두뇌 준비됨")
            if let audio = probe.audio { play(audio, probe) } else { utterance(probe.text) }
            // 점검: 일하는 도중에 소리 파일을 마이크처럼 들려준다. "초|파일;초|파일" 꼴.
            for part in (ProcessInfo.processInfo.environment["LIPSYNC_PROBE_NOISE"] ?? "").split(separator: ";") {
                let pair = part.split(separator: "|", maxSplits: 1).map(String.init)
                guard pair.count == 2, let at = Double(pair[0]) else { continue }
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(at))
                    self?.probe?.log("도중에 들려주는 소리: \(URL(filePath: pair[1]).lastPathComponent)")
                    do { try await self?.ears.play(file: URL(filePath: pair[1])) } catch { self?.probe?.log("소리 재생 실패: \(error.localizedDescription)") }
                }
            }
            // 점검: 일하는 도중에 말을 더 넣는다. "초|말;초|말" 꼴.
            for part in (ProcessInfo.processInfo.environment["LIPSYNC_PROBE_THEN"] ?? "").split(separator: ";") {
                let pair = part.split(separator: "|", maxSplits: 1).map(String.init)
                guard pair.count == 2, let at = Double(pair[0]) else { continue }
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(at))
                    self?.probe?.log("도중에 넣는 말: \(pair[1])")
                    self?.utterance(pair[1])
                }
            }
        case .busy: setBusy(true, clearsReply: !appAsked)
        case .halted: stopping = false
        case .judged(let ok, let text):
            probe?.log("감독의 승인 판단: \(ok.map { $0 ? "승인" : "거절" } ?? "모름")")
            guard answer != nil, let ok else { return }
            reply(ok)
            // 거절하며 한 말에는 고칠 내용이 들어 있을 수 있다.
            if !ok { askClaude(text) }
        case .schedule(let next, let count):
            nextDue = next.map { Date(timeIntervalSince1970: $0) }
            probe?.log("걸린 일정 \(count)개" + (nextDue.map { String(format: ", 다음은 %.0f초 뒤", $0.timeIntervalSinceNow) } ?? ""))
        case .due(let d): onDue(d)
        case .models(let all):
            choices = all
            settings?.model.choices = all
        case .undue(let id):
            dues[id]?.cancel()
            dues[id] = nil
        case .heard(let uid, let heeded):
            probe?.log("들은 말 \(uid): " + (heeded ? "받아들임" : "무시함"))
            if unjudged.remove(uid) != nil, heeded { op.voiceCount += 1 }
            voice.verdict(uid, heeded: heeded)
        case .permitted(let ok):
            permit?.resume(returning: ok)
            permit = nil
        case .idle:
            stopping = false
            // 처음 설정의 '한번 말해 보세요'는 답이 나오면 된 것이다.
            if busy, lastError.isEmpty, onboarding?.model.step == .tryIt, !model.reply.isEmpty { onboarding?.model.tried = true }
            setBusy(false)
            if brainPrefsChanged { DispatchQueue.main.async { [weak self] in self?.applyBrainPrefs() } }
            running = nil
            // 점검 실행: 곧 시작할 일정이 있으면 그 일까지 본다.
            if probe != nil, lastError.isEmpty, !dues.isEmpty || (nextDue.map { $0.timeIntervalSinceNow < 180 } ?? false) { return }
            // 계속하는 일을 정한 시간만큼 돌려 보는 점검이면 차례가 끝나도 그 시간까지 이어 간다.
            if let probe, probe.stopAfter != nil, keeping, !probeTimeUp, lastError.isEmpty { return }
            // 점검 실행: 정지한 뒤 LIPSYNC_PROBE_LINGER 초 동안 더 지켜보며 스스로 다시 시작하는지 본다.
            if let probe, probeTimeUp, let linger = ProcessInfo.processInfo.environment["LIPSYNC_PROBE_LINGER"].flatMap(Double.init) {
                if lingering == nil {
                    probe.log("정지 뒤 \(Int(linger))초 동안 지켜봄. 남은 목록: " + model.todos.map { "\($0.state)=\($0.what.prefix(30))" }.joined(separator: " | "))
                    lingering = Task {
                        try? await Task.sleep(for: .seconds(linger))
                        probe.finish("정지 뒤 스스로 다시 시작한 횟수 \(resumedAfterStop). 남은 목록: " + model.todos.map { "\($0.state)=\($0.what.prefix(30))" }.joined(separator: " | "), failed: resumedAfterStop > 0)
                    }
                }
                return
            }
            // 점검 실행: 사용자가 해 보이는 것을 지켜보는 중이면 답을 했어도 끝내지 않는다.
            if probe != nil, op.watching { return }
            probe?.finish(lastError.isEmpty ? model.reply : lastError, failed: !lastError.isEmpty)
        case .say(let text):
            guard !stopping else { return }
            model.reply = text
            probe?.log("답: \(text)")
            // 계속하는 일이 아니면 답을 마친 뒤까지 키를 누르고 있지 않는다.
            if !keeping { Task { await op.stopReflex("답을 마침") } }
            if speaks, probe == nil { speaker.say(text) }
        case .todos(let items):
            model.todos = items
            probe?.log("목록: " + items.map { "\($0.state)=\($0.what.prefix(40))" }.joined(separator: " | "))
        case .proceed(let text, let after):
            proceeding?.cancel()
            // 멈춘 뒤에 온 "이어서 하기"는 따르지 않는다. 멈추는 사이 끝나 가던 차례가 보냈을 수 있다.
            if stoppedByUser {
                probe?.log("정지 뒤에 온 '이어서 하기'를 버림")
                return
            }
            proceeding = Task {
                try? await Task.sleep(for: .seconds(after))
                // 사용자가 맥을 쓰는 중이면 화면을 빼앗지 않고 손을 뗄 때까지 기다린다.
                // 기다리는 동안에는 그렇다고 알약에 적는다. 적지 않으면 멈춘 것처럼 보인다.
                var waited = false
                while !Task.isCancelled, keeping, op.hands.userIdle < 5 {
                    if !waited, !busy { waited = true; model.step = PanelModel.yielding }
                    try? await Task.sleep(for: .milliseconds(500))
                }
                if waited, model.step == PanelModel.yielding { model.step = "" }
                // 그사이 새 명령이 시작됐으면, 그 일이 끝날 때 다시 이어서 하게 된다.
                if !Task.isCancelled, !busy, answer == nil { askClaude(text, fromApp: true) }
            }
        case .step(let text):
            // 정지한 뒤에도 계획과 노트를 맡은 쪽이 하던 것을 마치며 글을 보낸다. 알약에 다시 띄우지 않는다.
            if stoppedByUser {
                probe?.log("  (정지 뒤라 띄우지 않음) \(text)")
                break
            }
            model.step = text
            probe?.log("  \(text)")
        case .call(let id, let name, let args): perform(id, name, args)
        case .error(let message, let auth):
            lastError = message
            show(message)
            if auth, probe == nil { changeToken(reason: message) }
        case .exited:
            stopping = false
            permit?.resume(returning: false)
            permit = nil
            setBusy(false)
            show("두뇌가 멈췄습니다. 메뉴의 '다시 연결'을 눌러 주세요.")
            probe?.finish("두뇌가 종료됨", failed: true)
        }
    }

    private func perform(_ id: Int, _ name: String, _ args: [String: Any]) {
        guard !stopping else { return brain.result(id: id, text: "사용자가 멈췄다.", image: nil, error: true) }
        // 화면만 보는 것은 조작의 줄에 세우지 않는다. 조작이 도는 동안에도 계획 담당이 볼 수 있다.
        if name == "watch_me" {
            let on = args["on"] as? Bool ?? true
            probe?.log("지켜보기 \(on ? "시작" : "끝")")
            spawn {
                do {
                    let r = on ? await self.op.watchStart() : try await self.op.watchStop()
                    if !on { self.probe?.log(String(r.text.prefix(2400))) }
                    self.brain.result(id: id, text: r.text, image: r.image, error: r.failed, place: nil, film: r.film)
                } catch {
                    self.brain.result(id: id, text: error.localizedDescription, image: nil, error: true)
                }
            }
            return
        }
        // 사용자가 직접 해 보이는 동안에는 손대지 않는다.
        if op.watching, ["act", "reflex"].contains(name) {
            return brain.result(id: id, text: "사용자가 직접 하는 것을 지켜보는 중이라 조작하지 않는다. 끝내려면 watch_me 를 off 로 부른다.", image: nil, error: true)
        }
        if name == "peek" {
            spawn {
                do {
                    let r = try await self.op.peek(args)
                    self.brain.result(id: id, text: r.text, image: r.image, error: r.failed, place: nil)
                } catch {
                    self.brain.result(id: id, text: error.localizedDescription, image: nil, error: true)
                }
            }
            return
        }
        probe?.log("\(name) \(Probe.json(args))")
        probe?.log("첫 조작 도착" + sinceVoice)
        // 혼잣말에는 읽던 답을 지우지 않도록, 실제로 일을 시작할 때 지운다.
        model.reply = ""
        note.close()
        let previous = chain
        chain = spawn {
            // 조작은 한 번에 하나씩만 한다.
            await previous?.value
            do {
                try Task.checkCancellation()
                let r = switch name {
                case "act": try await self.op.act(args)
                case "menus": try await self.op.menus(args)
                case "hide": await self.op.hide(args)
                case "voice": { let r = self.voice.handle(args); return Operator.Report(text: r.text, failed: r.failed) }()
                case "reflex": try await self.op.reflex(args)
                case "watch": Operator.Report(text: try await self.watcher.add(args, began: self.askedAt))
                case "speak": self.setSpeaks(args["on"] as? Bool ?? false)
                case "unwatch": Operator.Report(text: "\(self.watcher.remove((args["id"] as? NSNumber)?.intValue))가지를 그만 지켜본다.")
                default: try await self.op.look(args)
                }
                self.probe?.log(String(r.text.prefix(400)))
                self.brain.result(id: id, text: r.text, image: r.image, error: r.failed, place: r.place, film: r.film)
            } catch is CancellationError {
                self.brain.result(id: id, text: "사용자가 멈췄다.", image: nil, error: true)
            } catch {
                self.brain.result(id: id, text: error.localizedDescription, image: nil, error: true)
            }
        }
    }

    private func setSpeaks(_ on: Bool) -> Operator.Report {
        speaks = on
        return Operator.Report(text: on ? "이제 답을 소리로도 읽는다." : "이제 답을 글로만 보여 준다.")
    }

    @discardableResult
    private func spawn(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        taskId += 1
        let id = taskId
        let t = Task { @MainActor in
            await work()
            self.tasks[id] = nil
        }
        tasks[id] = t
        return t
    }

    // MARK: - 일정

    /// 때가 된 일정을 언제 시작할지 정한다. 자리가 비었으면 바로, 쓰는 중이면 단계에 따라.
    private func onDue(_ d: Brain.Due) {
        dues[d.id]?.cancel()
        dues[d.id] = Task {
            let inUse = { self.op.hands.userIdle < Operator.awayLimit }
            probe?.log("일정 때가 됨(\(d.level)\(d.force ? ", 지금 하라고 함" : ""), 사용자 \(inUse() ? "쓰는 중" : "자리 비움")): \(d.what)")
            var waitsForUser = !d.force
            if !d.force {
                switch d.level {
                case "exact":
                    waitsForUser = false
                    if inUse() {
                        counting = d
                        announce("\(d.what), 5초 뒤에 시작합니다.")
                        try? await Task.sleep(for: .seconds(5))
                        counting = nil
                    }
                case "urgent":
                    // 늦으면 뜻이 없을 수 있는 일이다. 쓰는 중이거나 이미 늦었으면 지금 할지 묻는다.
                    if inUse() || d.late > 300 {
                        let late = d.late > 300 ? " \(Int(d.late / 60))분 늦었습니다." : ""
                        if !busy, answer == nil {
                            // 사용자가 잡아 둔 일정이다. 시작하는 쪽을 앞세운다.
                            if await ask("일정 시간입니다.\(late) \(d.what)", asked: true) { waitsForUser = false }
                        } else {
                            announce("급한 일정 시간입니다.\(late) \(d.what). 하던 일이 끝나면 시작합니다.")
                            waitsForUser = false
                        }
                    }
                case "normal":
                    if inUse() { announce("일정 시간입니다. \(d.what). 손을 떼시면 시작합니다.") }
                default: break
                }
            }
            // 비서가 하던 일은 끊지 않는다. 그 일이 끝난 뒤, 사용자의 자리를 뺏지 않을 때 시작한다.
            while !Task.isCancelled, busy || answer != nil || (waitsForUser && inUse()) { try? await Task.sleep(for: .milliseconds(500)) }
            guard !Task.isCancelled else { return }
            dues[d.id] = nil
            running = d
            brain.began(d.id)
            probe?.log("일정 시작: \(d.what)")
            askClaude(d.text, fromApp: true)
        }
    }

    /// 정각에 시작하려던 일정을 사용자가 말렸으면 없애지 않고, 손을 뗄 때까지 미룬다.
    private func postpone() {
        guard let d = counting else { return }
        counting = nil
        onDue(Brain.Due(id: d.id, text: d.text, what: d.what, level: "normal", allowed: d.allowed, late: d.late, force: false))
    }

    func stopAll() {
        postpone()
        speaker.stop()
        reply(false)
        tasks.values.forEach { $0.cancel() }
        proceeding?.cancel()
        Task { await op.stopReflex("사용자가 멈춤") }
        stoppedByUser = true
        if busy { stopping = true }
        // 일하는 중이 아니어도 알린다. 두뇌가 멈춘 것을 알아야 남은 일을 이어서 시키지 않는다.
        brain.interrupt()
        model.reply = "멈췄습니다."
    }

    // MARK: - 승인

    private func ask(_ what: String, asked: Bool) async -> Bool {
        // 일정으로 시작한 일이면 사용자가 자리에 없을 수 있다. 일정을 걸 때 미리 허락한 범위 안인지 감독이 먼저 본다.
        if let allowed = running?.allowed, !allowed.isEmpty, permit == nil {
            let ok = await withCheckedContinuation { c in
                permit = c
                brain.permit(what, allowed: allowed)
            }
            probe?.log("미리 허락한 범위인지 감독에게 물음: \(what) -> \(ok ? "범위 안" : "범위 밖")")
            if ok { return true }
        }
        if let probe {
            // 점검 실행: 승인하되, 환경 변수에 적은 낱말이 든 요청은 거절한다.
            let denied = ProcessInfo.processInfo.environment["LIPSYNC_PROBE_DENY"].map { what.range(of: $0, options: .regularExpression) != nil } ?? false
            let ok = probe.approve && !denied
            probe.log("승인 요청(\(asked ? "승인을 앞세움: 사용자가 시킨 일" : "취소를 앞세움")): \(what) -> \(ok ? "승인" : "거절")")
            return ok
        }
        reply(false)
        model.favorsApprove = asked
        model.question = what
        if speaks { speaker.say("\(what), 실행할까요?") }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(45))
            if !Task.isCancelled { reply(false) }
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { answer = $0 }
    }

    private func reply(_ ok: Bool) {
        model.question = nil
        answer?.resume(returning: ok)
        answer = nil
    }

    // MARK: - 상태

    private func setBusy(_ on: Bool, clearsReply: Bool = true) {
        busy = on
        if !on {
            panel.home()
            (model.task, asked) = ("", "")
        }
        // 새 일을 시작하면 앞선 답의 말풍선은 치운다. 누를 자리를 가리지 않게 한다.
        if on, clearsReply { model.reply = "" }
        refresh(speaking: false)
    }

    private func refresh(speaking: Bool) {
        model.hearing = ears.listening
        model.mode = speaking ? .speaking : busy ? .working : ears.listening ? .listening : .off
        // 메뉴 막대도 같은 입술이다. 꺼지면 빗금, 일하거나 말하는 동안에는 벌린 입.
        let image = switch model.mode {
        case .off: LipsOutline.menuImage(open: 0, off: true)
        case .listening: LipsOutline.menuImage(open: 0, off: false)
        case .working: LipsOutline.menuImage(open: 0.55, off: false)
        case .speaking: LipsOutline.menuImage(open: 0.9, off: false)
        }
        image.accessibilityDescription = "Lipsync"
        statusItem?.button?.image = image
    }

    /// 지금 떠 있는 알림이 어느 권한을 켜면 풀리는지. 말풍선에 그 설정을 여는 단추를 단다.
    private var replyFix: (text: String, permission: OnboardingModel.Permission)?

    private func show(_ text: String, fix: OnboardingModel.Permission? = nil) {
        replyFix = fix.map { (text, $0) }
        model.reply = text
        NSLog("%@", text)
        panel.orderFrontRegardless()
    }

    @objc func toggleListening() {
        // 점검 실행: 주변 소리가 시험에 섞이지 않게 듣지 않고 돌릴 수 있다. 시킬 말은 --do 와 LIPSYNC_PROBE_THEN 으로만 들어온다.
        if probe != nil, ProcessInfo.processInfo.environment["LIPSYNC_PROBE_DEAF"] != nil, !ears.listening { return }
        Task {
            if ears.listening {
                await ears.stop()
                if !busy { await op.eyes.stop() }
                model.heard = ""
            } else {
                do {
                    ears.wantsEchoCancelling = filtersSpeakers
                    try await ears.start()
                    _ = try await op.observe()
                } catch { show(error.localizedDescription, fix: (error as? Failure)?.fix) }
            }
            refresh(speaking: false)
        }
    }

    // MARK: - 토큰과 연결

    private func startBrain(token: String?) {
        tasks.values.forEach { $0.cancel() }
        reply(false)
        stopping = false
        setBusy(false)
        do { try brain.start(token: token) } catch { show(error.localizedDescription, fix: (error as? Failure)?.fix) }
    }

    @objc private func reconnect() {
        if let t = TokenStore.load() { startBrain(token: t) } else { changeToken() }
    }

    private func changeToken(reason: String? = nil) {
        let alert = NSAlert()
        alert.messageText = TokenStore.load() == nil ? "Claude 장기 토큰 입력" : "Claude 장기 토큰 바꾸기"
        alert.informativeText = (reason.map { $0 + "\n\n" } ?? "")
            + "터미널에서 claude setup-token 을 실행해 받은 토큰을 붙여넣으세요. 토큰은 이 맥의 키체인에만 저장됩니다."
        let field = NSSecureTextField(frame: .init(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = "sk-ant-oat…"
        alert.accessoryView = field
        alert.addButton(withTitle: "저장")
        alert.addButton(withTitle: "취소")
        alert.window.initialFirstResponder = field
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let token = TokenStore.clean(field.stringValue) else {
            return changeToken(reason: "토큰 형식이 아닙니다. sk-ant-oat 로 시작해야 합니다.")
        }
        do {
            try TokenStore.save(token)
            startBrain(token: token)
            show("토큰을 저장했습니다. 첫 명령에서 유효한지 확인됩니다.")
        } catch { show(error.localizedDescription, fix: (error as? Failure)?.fix) }
    }

    @objc private func deleteToken() {
        TokenStore.delete()
        stopAll()
        brain.stop()
        setBusy(false)
        show("토큰을 지우고 연결을 끊었습니다.")
    }

    @objc private func clearHistory() {
        let alert = NSAlert()
        alert.messageText = "작업 기록을 모두 지울까요?"
        alert.informativeText = "최근 30일 동안 시킨 말과 연 앱, 파일, 주소의 기록을 지웁니다. 되돌릴 수 없습니다. 익힌 사용법은 그대로 둡니다."
        alert.addButton(withTitle: "지우기")
        alert.addButton(withTitle: "취소")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            if FileManager.default.fileExists(atPath: Brain.history.path) { try FileManager.default.removeItem(at: Brain.history) }
            brain.forget()
            show("작업 기록을 모두 지웠습니다.")
        } catch { show("작업 기록을 지우지 못했습니다: \(error.localizedDescription)") }
    }

    // MARK: - 메뉴, 단축키, 권한

    private func buildMenus() {
        // 메뉴바 앱에는 편집 메뉴가 없어서, 없으면 토큰 입력란에 ⌘V 가 먹지 않는다.
        let main = NSMenu(), holder = NSMenuItem(), edit = NSMenu(title: "편집")
        edit.addItem(withTitle: "오려두기", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "복사", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "붙여넣기", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "전체 선택", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        holder.submenu = edit
        main.addItem(holder)
        NSApp.mainMenu = main

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
        refresh(speaking: false)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector, on: Bool = false) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            i.state = on ? .on : .off
            menu.addItem(i)
        }
        add(ears.listening ? "듣기 끄기 (\(Prefs.hotKeyLabel))" : "듣기 켜기 (\(Prefs.hotKeyLabel))", #selector(toggleListening))
        add("답을 소리로 읽기", #selector(toggleSpeaks), on: speaks)
        add("글로 시키기…", #selector(typeRequest))
        add("캐릭터 보이기", #selector(togglePanel), on: panel.isVisible)
        menu.addItem(.separator())
        add("설정…", #selector(showSettings))
        add("다시 연결", #selector(reconnect))
        menu.addItem(.separator())
        add("종료", #selector(quit))
    }

    private var filtersSpeakers: Bool { UserDefaults.standard.object(forKey: "filtersSpeakers") as? Bool ?? true }
    @objc private func toggleEcho() {
        UserDefaults.standard.set(!filtersSpeakers, forKey: "filtersSpeakers")
        guard ears.listening else { return }
        Task {
            await ears.stop()
            ears.wantsEchoCancelling = filtersSpeakers
            do { try await ears.start() } catch { show(error.localizedDescription, fix: (error as? Failure)?.fix) }
            refresh(speaking: false)
        }
    }
    @objc private func toggleSpeaks() { speaks.toggle() }
    @objc private func typeRequest() {
        panel.orderFrontRegardless()
        model.onTyping(true)
    }
    @objc private func togglePanel() { if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() } }
    @objc private func quit() { NSApp.terminate(nil) }
    func applicationWillTerminate(_ n: Notification) { brain.stop() }

    private func askPermissions() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let touch = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        let screen = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
        var missing: [String] = []
        if !touch { missing.append("손쉬운 사용") }
        if !screen { missing.append("화면 및 시스템 오디오 녹음") }
        if !missing.isEmpty {
            show("\(missing.joined(separator: ", ")) 권한이 꺼져 있습니다. 시스템 설정에서 Lipsync 를 켠 뒤 앱을 다시 열어 주세요.", fix: touch ? .screen : .touch)
        }
    }

    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return noErr }
            let me = Unmanaged<Controller>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { me.toggleListening() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        if !bindHotKey() { show("\(Prefs.hotKeyLabel) 단축키를 다른 앱이 쓰고 있습니다. 설정에서 바꾸거나 메뉴에서 켜 주세요.") }
    }

    /// 설정에서 고른 조합으로 단축키를 건다. 다른 앱이 쓰고 있으면 false.
    private func bindHotKey() -> Bool {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        let k = Prefs.hotKey
        return RegisterEventHotKey(UInt32(k.code), UInt32(k.mods), EventHotKeyID(signature: 0x5650_494C, id: 1), GetApplicationEventTarget(), 0, &hotKey) == noErr
    }

    private func watchEscape() {
        let check: (NSEvent) -> Void = { [weak self] e in
            guard e.keyCode == UInt16(kVK_Escape), !e.isARepeat,
                  e.cgEvent?.getIntegerValueField(.eventSourceUserData) != Hands.mark else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                if Date().timeIntervalSince(self.lastEsc) < 1 { self.stopAll() }
                self.lastEsc = Date()
            }
        }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: check) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { check($0); return $0 }) { monitors.append(m) }
    }
}

/// 소리를 다루는 데 필요한 말의 꼴. 뜻은 가리지 않는다. 멈추라는 말은 손을 먼저 멈추려고, 말끝은 언제 넘길지 정하려고 본다.
enum Phrases {
    private static func bare(_ s: String) -> String { s.filter { $0.isLetter || $0.isNumber } }
    private static func fits(_ s: String, _ pattern: String) -> Bool {
        s.range(of: "^(?:\(pattern))$", options: .regularExpression) != nil
    }
    /// 말머리와 말끝. 이 밖의 말이 섞이면 다른 뜻일 수 있어 Claude 에게 넘긴다.
    private static let opening = "(?:네|예|응|어|음|야|자|아|그래|그래요|좋아|좋아요|오케이|그럼|이제|일단|그거|이거|바로|좀)*"
    private static let ending = "(?:해|해줘|해줘요|해주세요|해봐|해라|해요|줘|줘요|주세요|봐|봐요|좀|요)*"

    /// "영상 멈춰 줘"처럼 대상이 있는 말은 정지가 아니라 시키는 일이다.
    static func isStop(_ s: String) -> Bool {
        fits(bare(s), opening + "(?:아니|잠깐|잠깐만|잠시|잠시만)*" + opening + "(?:정지|멈춰|멈춰라|멈추|스톱|스탑|그만|그만하자|중지|중단)(?:시켜)?" + ending)
    }

    static func hasNumber(_ s: String) -> Bool {
        if s.contains(where: \.isNumber) || ["곱하", "나누", "더하", "빼기", "퍼센트"].contains(where: s.contains) { return true }
        return s.split(separator: " ").contains { w in
            w.range(of: "^[영공일이삼사오육칠팔구십백천만억]+(?:하기|원|시|분|개|번|월|일|년|명|장|쪽)?(?:에|을|를|은|는|부터|까지|으로|로)?$", options: .regularExpression) != nil && w != "이" && w != "일"
        }
    }

    /// 뒤에 말이 더 이어질 꼴로 끝났는지. 흔한 낱말의 끝과 겹치는 한 글자 조사는 넣지 않는다.
    static func soundsUnfinished(_ s: String) -> Bool {
        let t = bare(s)
        guard t.count >= 4, !isStop(s), !soundsComplete(s) else { return false }
        return ["고", "을", "를", "은", "는", "에", "로", "랑", "에서", "해서", "아서", "어서", "면서", "려고", "도록", "지만", "하면", "으면", "되면", "나면",
                "는데", "은데", "인데", "한데", "던데", "니까", "다가", "부터", "까지", "한테", "에게", "처럼", "그리고", "다음에", "그다음"].contains(where: t.hasSuffix)
    }

    /// 시키는 말이나 묻는 말이 끝맺어졌는지. 이어지는 "~하고", "~해서"는 끝이 아니다.
    static func soundsComplete(_ s: String) -> Bool {
        let t = bare(s)
        guard t.count >= 4 else { return isStop(s) }
        return ["줘", "줘요", "주세요", "줄래", "줄래요", "봐", "봐요", "해라", "할까", "있어", "뭐야", "뭐지", "얼마야", "인가요", "나요", "까요", "승인"].contains(where: t.hasSuffix)
    }
}
