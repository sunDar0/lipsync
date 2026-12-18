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
    }

    static let home = URL.applicationSupportDirectory.appending(path: "Moonwalk")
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
        guard let node = ["/opt/homebrew/bin/node", "/usr/local/bin/node"].first(where: fm.isExecutableFile) else {
            throw Failure("Node.js 를 찾지 못했습니다.")
        }
        let script = ProcessInfo.processInfo.environment["MOONWALK_BRAIN"].map { URL(filePath: $0) }
            ?? Bundle.main.resourceURL?.appending(path: "brain/src/main.ts")
        guard let script, fm.fileExists(atPath: script.path) else { throw Failure("두뇌 모듈을 찾지 못했습니다.") }
        let home = Self.home
        let work = home.appending(path: "work")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["CLAUDE_CODE_OAUTH_TOKEN"] = nil
        for k in env.keys where k == "CLAUDECODE" || k.hasPrefix("CLAUDE_CODE_") { env[k] = nil }
        if env["MOONWALK_GUIDES"] == nil { env["MOONWALK_GUIDES"] = Self.guides.path }
        if env["MOONWALK_HISTORY"] == nil { env["MOONWALK_HISTORY"] = Self.history.path }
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

    func user(_ text: String, screen: [String: Any], fromApp: Bool, before: String? = nil, rest: TimeInterval? = nil, halted: Bool = false) {
        var m: [String: Any] = ["t": "user", "text": text, "screen": screen, "fromApp": fromApp]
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
    func forget() { send(["t": "forget"]) }
    func interrupt() { send(["t": "interrupt"]) }
    func result(id: Int, text: String, image: String?, error: Bool, place: [String: String]? = nil) {
        var m: [String: Any] = ["t": "result", "id": id, "text": text, "error": error]
        m["image"] = image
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
