import AppKit
import ApplicationServices
import Carbon.HIToolbox

@MainActor
final class Controller: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let brain = Brain()
    private let ears = Ears()
    private let speaker = Speaker()
    let op = Operator()
    let model = PanelModel()
    private lazy var watcher = Watcher(elements: op.elements)
    private var askedAt = Date.distantPast
    private var proceeding: Task<Void, Never>?
    /// 멈추라고 할 때까지 되풀이하는 일이 있다. 차례 사이에 쉬는 동안에도 멈출 수 있어야 한다.
    private var keeping: Bool { model.todos.contains { $0.state == "keep" } }
    private lazy var panel = StatusPanel(model: model, wave: ears.wave)
    private lazy var ring = PointerRing()
    private lazy var note = Note()
    private var statusItem: NSStatusItem?
    private var hotKey: EventHotKeyRef?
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
                    stopAll()
                }
            }
            startBrain(token: nil)
            return
        }
        buildMenus()
        registerHotKey()
        watchEscape()
        askPermissions()
        if let token = TokenStore.load() { startBrain(token: token) } else { changeToken() }
    }

    private func wire() {
        model.speaks = speaks
        model.onSpeaks = { [weak self] in self?.toggleSpeaks() }
        op.hands.watchUser()
        watcher.onFinish = { [weak self] job, outcome in self?.finished(job, outcome) }
        op.onView = { [weak self] d in self?.panel.display = d }
        op.onStep = { [weak self] t in self?.model.step = t }
        op.onNote = { [weak self] p, text in
            self?.panel.avoid(p)
            self?.ring.show(at: p, seconds: 15)
            self?.note.show(text, at: p)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }
        op.approve = { [weak self] what in await self?.ask(what) ?? false }
        op.clearWay = { [weak self] p in self?.panel.avoid(p) }
        op.onPoint = { [weak self] p in self?.ring.show(at: p) }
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
        ears.onUtterance = { [weak self] t, rest in self?.utterance(t, spoken: true, rest: rest) }
        model.onStop = { [weak self] in self?.stopAll() }
        model.onAnswer = { [weak self] ok in self?.reply(ok) }
        model.onToggle = { [weak self] in self?.toggleListening() }
        model.onSubmit = { [weak self] t in self?.utterance(t) }
        model.onTyping = { [weak self] on in
            guard let self else { return }
            self.model.typing = on
            self.panel.wantsKey = on
            if on { self.panel.makeKey() } else { self.panel.resignKey(); self.panel.orderFrontRegardless() }
        }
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
        if busy || keeping || answer != nil, Phrases.isStop(text) {
            probe?.log("정지로 들음: \(text)")
            stopAll()
        } else if busy, answer == nil, !Phrases.isChatter(text) {
            op.hold()
        }
    }

    /// 점검 기록용: 말이 끝난 뒤 지난 시간.
    private var sinceVoice: String {
        let v = ears.lastVoice
        return v == .distantPast ? "" : String(format: " (말 끝난 뒤 %.2f초)", Date().timeIntervalSince(v))
    }

    func utterance(_ text: String, spoken: Bool = false, rest: TimeInterval? = nil) {
        defer { op.release() }
        // 잠깐 쉬었다 이어진 말이면 앞 말과 함께 넘겨 한 문장으로 이해하게 한다.
        // 이어지는 말인지는 쉰 시간으로 자르지 않고 Claude 가 정한다. 여기서는 사실만 넘긴다.
        let before = rest == nil ? nil : lastHeard
        if spoken { lastHeard = text }
        probe?.log("들음: \(text)" + sinceVoice + (before.map { " (앞 말 \"\($0)\" 뒤 \(String(format: "%.1f", rest ?? 0))초)" } ?? ""))
        model.heard = text
        // 끝맺지 않은 말에 이어진 뒷부분은 혼자서는 뜻이 다를 수 있어 앱이 바로 처리하지 않는다.
        let tail = (rest ?? .infinity) <= Self.tailWithin && (before.map(Phrases.soundsUnfinished) ?? false)
        if Phrases.isStop(text) {
            if busy || keeping || answer != nil { stopAll() }
            return
        }
        if answer != nil {
            if let ok = Phrases.answer(text) { return reply(ok) }
            // 고쳐 달라는 말이면 거절하고 그 말을 전한다. 그 밖의 말은 배경 소리일 수 있어 승인 창을 그대로 둔다.
            if Phrases.corrects(text) { reply(false) }
        }
        if let on = Phrases.voice(text) {
            speaks = on
            model.reply = on ? "답을 소리로도 읽어 드릴게요." : "이제 글로만 보여 드릴게요."
            return
        }
        if tail { return askClaude(text, before: before, rest: rest) }
        if !busy, let down = Phrases.scroll(text) {
            spawn { try? await self.op.quickScroll(down: down) }
            return
        }
        // 비서가 물어본 뒤라면 짧은 말도 대답일 수 있다.
        if spoken, answer == nil, !model.reply.contains("?"), Phrases.isChatter(text) {
            probe?.log("혼잣말로 보고 넘김")
            return
        }
        if !busy, let step = Phrases.instant(text, app: op.hasApp, browser: Self.browsers.contains(op.frontBundle)) {
            return instant(text, step)
        }
        askClaude(text, before: before, rest: rest)
    }

    /// 끝맺지 않은 말 뒤 이 시간(초) 안에 온 말은 앱이 바로 처리하지 않고 Claude 에게 넘긴다.
    private static let tailWithin = 30.0
    private var lastHeard: String?

    private static let browsers: Set = ["com.google.Chrome", "com.apple.Safari", "company.thebrowser.Browser", "com.microsoft.edgemac", "org.mozilla.firefox", "com.brave.Browser"]

    /// 뜻이 하나뿐인 짧은 명령은 바로 한다. 안 되면 Claude 에게 넘긴다.
    private func instant(_ text: String, _ step: [String: Any]) {
        model.reply = ""
        setBusy(true)
        spawn {
            // 두뇌가 모르는 일이라 끝났다는 소식이 오지 않는다. 정지 상태를 여기서 푼다.
            defer { self.stopping = false }
            do {
                let place = try await self.op.quick(step)
                self.probe?.log("바로 실행함" + self.sinceVoice)
                self.brain.note(text, place: place)
                self.setBusy(false)
                self.probe?.finish("바로 실행함", failed: false)
            } catch is CancellationError {
                self.setBusy(false)
            } catch {
                self.probe?.log("바로 실행하지 못함: \(error.localizedDescription)")
                self.askClaude(text)
            }
        }
    }

    private func askClaude(_ text: String, fromApp: Bool = false, before: String? = nil, rest: TimeInterval? = nil) {
        guard brain.running else {
            setBusy(false)
            show("Claude 와 연결돼 있지 않습니다. 메뉴에서 토큰을 확인해 주세요.")
            return
        }
        askedAt = Date()
        op.voiceCount += 1
        model.step = ""
        lastError = ""
        setBusy(true)
        Task {
            do {
                let o = try await op.prepared()
                var screen: [String: Any] = ["text": o.text]
                screen["image"] = o.image
                brain.user(text, screen: screen, fromApp: fromApp, before: before, rest: rest)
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
        case .busy: setBusy(true)
        case .idle:
            stopping = false
            setBusy(false)
            probe?.finish(lastError.isEmpty ? model.reply : lastError, failed: !lastError.isEmpty)
        case .say(let text):
            guard !stopping else { return }
            model.reply = text
            probe?.log("답: \(text)")
            if speaks, probe == nil { speaker.say(text) }
        case .todos(let items):
            model.todos = items
            probe?.log("목록: " + items.map { "\($0.state)=\($0.what.prefix(40))" }.joined(separator: " | "))
        case .proceed(let text, let after):
            proceeding?.cancel()
            proceeding = Task {
                try? await Task.sleep(for: .seconds(after))
                // 사용자가 맥을 쓰는 중이면 화면을 빼앗지 않고 손을 뗄 때까지 기다린다.
                while !Task.isCancelled, keeping, op.hands.userIdle < 5 { try? await Task.sleep(for: .milliseconds(500)) }
                // 그사이 새 명령이 시작됐으면, 그 일이 끝날 때 다시 이어서 하게 된다.
                if !Task.isCancelled, !busy, answer == nil { askClaude(text, fromApp: true) }
            }
        case .step(let text):
            model.step = text
            probe?.log("  \(text)")
        case .call(let id, let name, let args): perform(id, name, args)
        case .error(let message, let auth):
            lastError = message
            show(message)
            if auth, probe == nil { changeToken(reason: message) }
        case .exited:
            stopping = false
            setBusy(false)
            show("두뇌가 멈췄습니다. 메뉴의 '다시 연결'을 눌러 주세요.")
            probe?.finish("두뇌가 종료됨", failed: true)
        }
    }

    private func perform(_ id: Int, _ name: String, _ args: [String: Any]) {
        guard !stopping else { return brain.result(id: id, text: "사용자가 멈췄다.", image: nil, error: true) }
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
                case "watch": Operator.Report(text: try await self.watcher.add(args, began: self.askedAt))
                case "unwatch": Operator.Report(text: "\(self.watcher.remove((args["id"] as? NSNumber)?.intValue))가지를 그만 지켜본다.")
                default: try await self.op.look(args)
                }
                self.probe?.log(String(r.text.prefix(400)))
                self.brain.result(id: id, text: r.text, image: r.image, error: r.failed, place: r.place)
            } catch is CancellationError {
                self.brain.result(id: id, text: "사용자가 멈췄다.", image: nil, error: true)
            } catch {
                self.brain.result(id: id, text: error.localizedDescription, image: nil, error: true)
            }
        }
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

    func stopAll() {
        speaker.stop()
        reply(false)
        tasks.values.forEach { $0.cancel() }
        proceeding?.cancel()
        if busy { stopping = true }
        if busy || keeping { brain.interrupt() }
        model.reply = "멈췄습니다."
    }

    // MARK: - 승인

    private func ask(_ what: String) async -> Bool {
        if let probe { probe.log("승인 요청: \(what) -> \(probe.approve ? "승인" : "거절")"); return probe.approve }
        reply(false)
        model.question = what
        if speaks { speaker.say("\(what), 실행하려면 승인이라고 말해 주세요.") }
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

    private func setBusy(_ on: Bool) {
        busy = on
        if !on { panel.home() }
        refresh(speaking: false)
    }

    private func refresh(speaking: Bool) {
        model.hearing = ears.listening
        model.mode = speaking ? .speaking : busy ? .working : ears.listening ? .listening : .off
        let icon = switch model.mode {
        case .off: "mic.slash"
        case .listening: "mic.fill"
        case .working: "cursorarrow.motionlines"
        case .speaking: "speaker.wave.2.fill"
        }
        statusItem?.button?.image = NSImage(systemSymbolName: icon, accessibilityDescription: "Moonwalk")
    }

    private func show(_ text: String) {
        model.reply = text
        NSLog("%@", text)
        panel.orderFrontRegardless()
    }

    @objc func toggleListening() {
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
                } catch { show(error.localizedDescription) }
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
        do { try brain.start(token: token) } catch { show(error.localizedDescription) }
    }

    @objc private func reconnect() {
        if let t = TokenStore.load() { startBrain(token: t) } else { changeToken() }
    }

    @objc private func changeTokenFromMenu() { changeToken() }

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
        } catch { show(error.localizedDescription) }
    }

    @objc private func deleteToken() {
        TokenStore.delete()
        stopAll()
        brain.stop()
        setBusy(false)
        show("토큰을 지우고 연결을 끊었습니다.")
    }

    @objc private func openHistory() {
        try? FileManager.default.createDirectory(at: Brain.history, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NSWorkspace.shared.open(Brain.history)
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
        add(ears.listening ? "듣기 끄기 (⌃⌥Space)" : "듣기 켜기 (⌃⌥Space)", #selector(toggleListening))
        add("답을 소리로 읽기", #selector(toggleSpeaks), on: speaks)
        add("스피커 소리 걸러내기", #selector(toggleEcho), on: filtersSpeakers)
        add("상태 바 보이기", #selector(togglePanel), on: panel.isVisible)
        menu.addItem(.separator())
        add("토큰 바꾸기…", #selector(changeTokenFromMenu))
        add("토큰 지우기", #selector(deleteToken))
        add("다시 연결", #selector(reconnect))
        add("익힌 사용법 보기", #selector(openGuides))
        add("작업 기록 보기", #selector(openHistory))
        add("작업 기록 지우기…", #selector(clearHistory))
        add("권한 설정 열기", #selector(openPrivacy))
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
            do { try await ears.start() } catch { show(error.localizedDescription) }
            refresh(speaking: false)
        }
    }
    @objc private func toggleSpeaks() { speaks.toggle() }
    @objc private func togglePanel() { if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() } }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func openGuides() {
        try? FileManager.default.createDirectory(at: Brain.guides, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NSWorkspace.shared.open(Brain.guides)
    }
    @objc private func openPrivacy() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    func applicationWillTerminate(_ n: Notification) { brain.stop() }

    private func askPermissions() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let touch = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        let screen = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
        var missing: [String] = []
        if !touch { missing.append("손쉬운 사용") }
        if !screen { missing.append("화면 및 시스템 오디오 녹음") }
        if !missing.isEmpty {
            show("시스템 설정 > 개인정보 보호 및 보안에서 \(missing.joined(separator: ", ")) 권한을 켠 뒤 앱을 다시 열어 주세요.")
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
        let status = RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x5650_494C, id: 1),
                                         GetApplicationEventTarget(), 0, &hotKey)
        if status != noErr { show("⌃⌥Space 단축키를 다른 앱이 쓰고 있습니다. 메뉴에서 켜 주세요.") }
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

/// Claude 를 거치지 않고 앱이 바로 알아듣는 말.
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

    /// 승인에는 "승인"이라는 말이 꼭 있어야 한다. "네", "좋아"만으로는 영상이나 옆 사람의 말과 구별할 수 없다.
    static func answer(_ s: String) -> Bool? {
        let t = bare(s)
        let yes = "승인(?:해|해줘|해줘요|해주세요|해요|할게|할게요|할께|할께요|합니다|하겠습니다|한다|하자|이야|이요|요)?"
        let then = "(?:(?:진행|실행|계속|보내|전송)(?:해|해줘|해주세요|줘|주세요)?)?"
        if fits(t, opening + yes + then) { return true }
        if t.contains("승인"), ["안", "하지마", "말아", "못", "취소"].contains(where: t.contains) { return false }
        if fits(t, opening + "(?:아니|아니야|아니요|아니오|취소|거절|안돼|안돼요|하지마|하지마요|하지마세요|하지말아줘|보내지마|보내지마세요)+(?:할게|할게요|할께|할래)?" + ending) { return false }
        return nil
    }

    static func corrects(_ s: String) -> Bool {
        let t = bare(s)
        return t.hasPrefix("아니") || t.hasPrefix("취소") || t.hasPrefix("잠깐") || t.contains("말고")
    }

    static func voice(_ s: String) -> Bool? {
        let t = bare(s)
        let subject = opening + "(?:비서)?(?:음성|목소리)(?:답변|안내|출력)?(?:은|는|을|를|좀)*"
        if fits(t, subject + "(?:꺼|끄기|끄자)" + ending) || fits(t, opening + "(?:소리내서|소리로)?(?:읽지마|읽어주지마|말하지마)(?:세요|요)?") { return false }
        if fits(t, subject + "(?:켜|켜기|켜자)" + ending) || fits(t, opening + "소리(?:내서|로)(?:읽어|말해|답해)" + ending) { return true }
        return nil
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
        guard t.count >= 4, !isStop(s), scroll(s) == nil, !soundsComplete(s) else { return false }
        return ["고", "을", "를", "은", "는", "에", "로", "랑", "에서", "해서", "아서", "어서", "면서", "려고", "도록", "지만", "하면", "으면", "되면", "나면",
                "는데", "은데", "인데", "한데", "던데", "니까", "다가", "부터", "까지", "한테", "에게", "처럼", "그리고", "다음에", "그다음"].contains(where: t.hasSuffix)
    }

    /// 시키는 말이나 묻는 말이 끝맺어졌는지. 이어지는 "~하고", "~해서"는 끝이 아니다.
    static func soundsComplete(_ s: String) -> Bool {
        let t = bare(s)
        guard t.count >= 4 else { return isStop(s) || answer(s) != nil }
        return ["줘", "줘요", "주세요", "줄래", "줄래요", "봐", "봐요", "해라", "할까", "있어", "뭐야", "뭐지", "얼마야", "인가요", "나요", "까요", "승인"].contains(where: t.hasSuffix)
    }

    /// 누가 들어도 비서에게 시키는 말이 아닌 감탄과 인사만. 조금이라도 다른 말이 섞이면 Claude 가 판단한다.
    static func isChatter(_ s: String) -> Bool {
        let adverb = "(?:진짜|정말|너무|엄청|되게|오늘|이거|이게|아주|참)*"
        let sigh = "아|어|오|와|우와|음|야|에이|아이고|헐|대박|이야|네|예|응|그래|그렇죠|그렇지|그쵸|그치|맞아|맞아요|맞죠|깜짝이야"
        let mood = "피곤하다|피곤하네|졸리다|졸려|배고프다|배고파|힘들다|덥다|춥다|신기하다|신기하네|신기하네요|신기하죠|재밌다|재밌네|재밌네요|대단하다|대단하네|대단하네요|좋네|좋네요|좋다|안녕하세요|여러분|여러분안녕하세요|감사합니다|고마워|고마워요|수고했어|수고하셨습니다"
        return fits(bare(s), "(?:\(sigh)|\(adverb)(?:\(mood)))+")
    }

    private static let nicknames = ["크롬": "Google Chrome", "구글크롬": "Google Chrome", "카톡": "KakaoTalk", "카카오톡": "KakaoTalk", "슬랙": "Slack",
                                    "엑셀": "Microsoft Excel", "워드": "Microsoft Word", "파워포인트": "Microsoft PowerPoint", "파인더": "Finder", "터미널": "Terminal"]
    /// 앱 이름이면서 흔한 낱말. "음악 켜 줘"는 앱을 열라는 뜻이 아닐 수 있다.
    private static let commonWords: Set = ["음악", "사진", "메일", "지도", "시계", "도서", "홈", "날씨", "메시지", "연락처", "주식", "뉴스", "전화", "게임", "팁", "암호", "메모", "미리알림", "캘린더", "단축어", "미리보기", "tv", "화면공유"]

    /// Claude 에게 묻지 않고 바로 해도 되는 명령.
    static func instant(_ s: String, app: (String) -> Bool, browser: Bool) -> [String: Any]? {
        let t = bare(s).lowercased()
        if browser {
            if fits(t, opening + "새탭(?:을|하나|하나만)?(?:열어|만들어|띄워)" + ending) { return ["action": "key", "keys": "cmd+t"] }
            if fits(t, opening + "(?:뒤로(?:가|가기)|이전페이지(?:로)?(?:가)?)" + ending) { return ["action": "key", "keys": "cmd+["] }
            if fits(t, opening + "(?:페이지)?새로고침" + ending) { return ["action": "key", "keys": "cmd+r"] }
        }
        guard let verb = t.range(of: "(?:좀|을|를)?(?:열어|켜|실행해|실행시켜|띄워)" + ending + "$", options: .regularExpression) else { return nil }
        var name = String(t[..<verb.lowerBound])
        for word in ["이제", "일단", "그럼", "자"] where name.hasPrefix(word) && !app(name) { name.removeFirst(word.count) }
        let explicit = name.hasSuffix("앱")
        if explicit { name.removeLast() }
        if commonWords.contains(name), !explicit { return nil }
        let real = nicknames[name] ?? name
        return app(real) ? ["action": "open_app", "name": real] : nil
    }

    static func scroll(_ s: String) -> Bool? {
        let t = bare(s)
        if ["아래로스크롤", "아래로스크롤해줘", "스크롤내려", "스크롤내려줘", "스크롤내려봐", "밑으로스크롤", "밑으로스크롤해줘", "스크롤다운"].contains(t) { return true }
        if ["위로스크롤", "위로스크롤해줘", "스크롤올려", "스크롤올려줘", "스크롤올려봐", "스크롤업"].contains(t) { return false }
        return nil
    }
}
