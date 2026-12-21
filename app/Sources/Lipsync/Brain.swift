import Foundation

/// Claude Agent SDK 를 돌리는 자식 프로세스와 한 줄에 JSON 하나씩 주고받는다.
@MainActor
final class Brain {
    enum Event {
        case ready, busy, idle, exited, halted
        case judged(Bool?, String)
        case say(String)
        case todos([(what: String, state: String, note: String)])
        case proceed(String, after: Double)
        case step(String)
        case call(id: Int, name: String, args: [String: Any])
        case error(String, auth: Bool)
        /// 걸어 둔 일정 가운데 가장 가까운 때와 개수.
        case schedule(next: Double?, count: Int)
        case due(Due)
        case undue(Int)
        case permitted(Bool)
        /// 들은 말 하나를 비서가 자기에게 한 말로 받아들였는지.
        case heard(Int, heeded: Bool)
        /// 이 계정으로 쓸 수 있는 모델들.
        case models([SettingsModel.Choice])
    }

    /// 때가 된 일정. 언제 시작할지는 앱이 단계에 따라 정한다.
    struct Due {
        let id: Int
        /// 시작할 때 두뇌에 그대로 돌려보낼 글.
        let text: String
        let what: String
        let level: String
        /// 일정을 걸 때 사용자가 미리 허락한 범위.
        let allowed: String
        /// 정한 때보다 몇 초 늦었는지.
        let late: Double
        /// 사용자가 지금 하라고 했다. 기다리지 않는다.
        let force: Bool
    }

    static let home = URL.applicationSupportDirectory.appending(path: "Lipsync")
    /// 두뇌 모듈이 있는 곳.
    static var script: URL? {
        ProcessInfo.processInfo.environment["LIPSYNC_BRAIN"].map { URL(filePath: $0) } ?? Bundle.main.resourceURL?.appending(path: "brain/src/main.ts")
    }
    /// 앱에 함께 들어 있는 Claude 실행 파일. 로그인 명령을 돌리는 데 쓴다.
    static var claude: URL? {
        script?.deletingLastPathComponent().deletingLastPathComponent().appending(path: "node_modules/@anthropic-ai/claude-agent-sdk-darwin-arm64/claude")
    }
    /// 두뇌는 TypeScript 를 그대로 돌린다. 그게 되는 가장 낮은 Node.js 판.
    nonisolated static let needs = [22, 18, 0]

    /// 설치된 Node.js 가운데 쓸 수 있는 가장 새 것. 설치 방법마다 자리가 달라 흔한 자리를 모두 본다.
    nonisolated static func node(home: URL = URL(filePath: NSHomeDirectory())) -> String? {
        let fm = FileManager.default
        var places = ["/opt/homebrew/bin/node", "/usr/local/bin/node", home.appending(path: ".volta/bin/node").path, home.appending(path: ".local/bin/node").path]
        // 판 관리 도구는 판마다 폴더를 따로 둔다. (폴더, 그 안에서 node 까지의 길)
        let managed = [(".nvm/versions/node", "bin/node"), (".local/share/mise/installs/node", "bin/node"), (".asdf/installs/nodejs", "bin/node"),
                       (".local/share/fnm/node-versions", "installation/bin/node"), ("Library/Application Support/fnm/node-versions", "installation/bin/node"),
                       (".fnm/node-versions", "installation/bin/node"), ("n/n/versions/node", "bin/node")]
        for (dir, tail) in managed {
            let base = home.appending(path: dir)
            for name in (try? fm.contentsOfDirectory(atPath: base.path)) ?? [] { places.append(base.appending(path: name).appending(path: tail).path) }
        }
        var best: (path: String, version: [Int])?
        var seen = Set<String>()
        for place in places where fm.isExecutableFile(atPath: place) {
            // 같은 설치를 가리키는 바로가기는 한 번만 물어본다.
            guard seen.insert(URL(filePath: place).resolvingSymlinksInPath().path).inserted, let v = version(of: place) else { continue }
            if !v.lexicographicallyPrecedes(needs), best.map({ $0.version.lexicographicallyPrecedes(v) }) ?? true { best = (place, v) }
        }
        return best?.path
    }

    /// `node --version` 이 답한 판. 2초 안에 답하지 않으면 없는 것으로 친다.
    nonisolated private static func version(of path: String) -> [Int]? {
        let p = Process(), out = Pipe()
        p.executableURL = URL(filePath: path)
        p.arguments = ["--version"]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        guard (try? p.run()) != nil else { return nil }
        if done.wait(timeout: .now() + 2) == .timedOut { p.terminate(); return nil }
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).drop { $0 == "v" }.split(separator: ".").compactMap { Int($0) }
        return parts.count == 3 ? parts : nil
    }

    /// 익힌 사용법이 쌓이는 곳.
    static let guides = home.appending(path: "guides")
    /// 시킨 말과 한 일이 30일 동안 남는 곳.
    static let history = home.appending(path: "history")

    var onEvent: (Event) -> Void = { _ in }
    private var process: Process?
    private var input: FileHandle?
    var running: Bool { process?.isRunning == true }

    /// token 이 없으면 이 맥의 Claude Code 로그인을 쓴다(개발 점검용).
    func start(token: String?) throws {
        stop()
        let fm = FileManager.default
        guard let node = Self.node() else {
            throw Failure("Node.js \(Self.needs.map(String.init).joined(separator: ".")) 이상을 찾지 못했습니다. nodejs.org 나 Homebrew 로 설치해 주세요.")
        }
        let script = ProcessInfo.processInfo.environment["LIPSYNC_BRAIN"].map { URL(filePath: $0) }
            ?? Bundle.main.resourceURL?.appending(path: "brain/src/main.ts")
        guard let script, fm.fileExists(atPath: script.path) else { throw Failure("두뇌 모듈을 찾지 못했습니다.") }
        let home = Self.home
        let work = home.appending(path: "work")
        // 노트, 기록, 일정이 모이는 곳은 본인만 읽는다.
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        for dir in [home, work, home.appending(path: "claude")] { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(URL(filePath: node).deletingLastPathComponent().path):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["CLAUDE_CODE_OAUTH_TOKEN"] = nil
        for k in env.keys where k == "CLAUDECODE" || k.hasPrefix("CLAUDE_CODE_") { env[k] = nil }
        if env["LIPSYNC_GUIDES"] == nil { env["LIPSYNC_GUIDES"] = Self.guides.path }
        if env["LIPSYNC_HISTORY"] == nil { env["LIPSYNC_HISTORY"] = Self.history.path }
        // 설정 창에서 고른 모델과 생각 깊이. 고르지 않았으면 두뇌의 추천값을 쓴다.
        if env["LIPSYNC_MODEL"] == nil { env["LIPSYNC_MODEL"] = Prefs.model }
        if env["LIPSYNC_EFFORT"] == nil { env["LIPSYNC_EFFORT"] = Prefs.effort }
        if let token {
            env["CLAUDE_CODE_OAUTH_TOKEN"] = token
            env["CLAUDE_CONFIG_DIR"] = home.appending(path: "claude").path
        }

        let p = Process()
        p.executableURL = URL(filePath: node)
        p.arguments = [script.path]
        p.currentDirectoryURL = work
        p.environment = env
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stderr
        try p.run()
        // 자식이 먼저 죽었을 때 쓰기가 앱을 죽이지 않게 한다.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process = p
        input = stdin.fileHandleForWriting
        readLines(stdout.fileHandleForReading) { [weak self] line in
            guard let self else { return }
            if let line { return self.receive(line, from: p) }
            guard self.process === p else { return }
            self.process = nil
            self.onEvent(.exited)
        }
        readLines(stderr.fileHandleForReading) { line in
            if let line { NSLog("두뇌: %@", line) }
        }
    }

    /// 도착하는 즉시 줄 단위로 넘긴다. 끝나면 nil 을 넘긴다.
    private func readLines(_ handle: FileHandle, _ take: @escaping @MainActor (String?) -> Void) {
        let buffer = LineBuffer()
        handle.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty {
                h.readabilityHandler = nil
                DispatchQueue.main.async { MainActor.assumeIsolated { take(nil) } }
                return
            }
            for line in buffer.add(data) {
                DispatchQueue.main.async { MainActor.assumeIsolated { take(line) } }
            }
        }
    }

    func stop() {
        let p = process
        process = nil
        try? input?.close()
        input = nil
        p?.terminate()
    }

    func user(_ text: String, screen: [String: Any], fromApp: Bool, before: String? = nil, rest: TimeInterval? = nil, halted: Bool = false, uid: Int? = nil, spoken: Bool = false) {
        var m: [String: Any] = ["t": "user", "text": text, "screen": screen, "fromApp": fromApp]
        // 마이크로 들은 말은 두뇌의 듣는 담당이 먼저 가린다.
        if spoken { m["spoken"] = true }
        if let uid { m["uid"] = uid }
        if let before, let rest { m["follow"] = ["before": before, "after": rest] }
        if halted { m["halted"] = true }
        send(m)
    }
    func watched(_ id: Int, ok: Bool) { send(["t": "watched", "id": id, "ok": ok]) }
    /// 앱이 직접 처리한 일을 알려 기억하게 한다.
    func note(_ said: String, place: [String: String]?) {
        var m: [String: Any] = ["t": "note", "said": said]
        m["place"] = place
        send(m)
    }
    /// 승인을 기다리는 중에 들린 말이 승인인지 감독에게 묻는다.
    func judge(_ text: String, what: String) { send(["t": "judge", "text": text, "what": what]) }
    /// 일정으로 걸린 일을 시작했다고 알린다. 두뇌가 다음 때로 넘긴다.
    func began(_ id: Int) { send(["t": "began", "id": id]) }
    /// 하려는 동작이 일정을 걸 때 미리 허락한 범위 안인지 감독에게 묻는다.
    func permit(_ what: String, allowed: String) { send(["t": "permit", "what": what, "allowed": allowed]) }
    func forget() { send(["t": "forget"]) }
    func unschedule(_ id: Int) { send(["t": "unschedule", "id": id]) }
    func untrust(_ host: String) { send(["t": "untrust", "host": host]) }
    func interrupt() { send(["t": "interrupt"]) }
    func result(id: Int, text: String, image: String?, error: Bool, place: [String: String]? = nil, film: String? = nil) {
        var m: [String: Any] = ["t": "result", "id": id, "text": text, "error": error]
        m["image"] = image
        m["film"] = film
        m["place"] = place
        send(m)
    }

    private func send(_ message: [String: Any]) {
        guard let input, var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(0x0A)
        do { try input.write(contentsOf: data) } catch { NSLog("두뇌에 쓰지 못함: \(error.localizedDescription)") }
    }

    private func receive(_ line: String, from p: Process) {
        guard process === p, let m = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let t = m["t"] as? String else { return }
        switch t {
        case "ready": onEvent(.ready)
        case "busy": onEvent(.busy)
        case "idle": onEvent(.idle)
        case "halted": onEvent(.halted)
        case "judged": onEvent(.judged(m["ok"] as? Bool, m["text"] as? String ?? ""))
        case "say": onEvent(.say(m["text"] as? String ?? ""))
        case "todos":
            onEvent(.todos((m["items"] as? [[String: Any]] ?? []).map { ($0["what"] as? String ?? "", $0["state"] as? String ?? "", $0["note"] as? String ?? "") }))
        case "continue": onEvent(.proceed(m["text"] as? String ?? "", after: (m["after"] as? NSNumber)?.doubleValue ?? 0.3))
        case "step": onEvent(.step(m["text"] as? String ?? ""))
        case "schedule": onEvent(.schedule(next: (m["next"] as? NSNumber)?.doubleValue, count: m["count"] as? Int ?? 0))
        case "due":
            onEvent(.due(Due(id: m["id"] as? Int ?? 0, text: m["text"] as? String ?? "", what: m["what"] as? String ?? "", level: m["level"] as? String ?? "normal",
                             allowed: m["allowed"] as? String ?? "", late: (m["late"] as? NSNumber)?.doubleValue ?? 0, force: m["force"] as? Bool ?? false)))
        case "undue": onEvent(.undue(m["id"] as? Int ?? 0))
        case "models":
            onEvent(.models((m["items"] as? [[String: Any]] ?? []).map {
                .init(value: $0["value"] as? String ?? "", name: $0["name"] as? String ?? "", about: $0["about"] as? String ?? "", efforts: $0["efforts"] as? [String] ?? [])
            }))
        case "permitted": onEvent(.permitted(m["ok"] as? Bool ?? false))
        case "heard": onEvent(.heard(m["uid"] as? Int ?? 0, heeded: m["heeded"] as? Bool ?? false))
        case "error": onEvent(.error(m["message"] as? String ?? "알 수 없는 오류", auth: m["auth"] as? Bool ?? false))
        case "call":
            onEvent(.call(id: m["id"] as? Int ?? 0, name: m["name"] as? String ?? "", args: m["args"] as? [String: Any] ?? [:]))
        default: break
        }
    }
}

/// readabilityHandler 는 한 번에 하나씩만 불리므로 따로 잠그지 않는다.
private final class LineBuffer: @unchecked Sendable {
    private var rest = Data()

    func add(_ data: Data) -> [String] {
        rest.append(data)
        var parts = rest.split(separator: 0x0A, omittingEmptySubsequences: false)
        rest = Data(parts.removeLast())
        return parts.map { String(decoding: $0, as: UTF8.self) }
    }
}
