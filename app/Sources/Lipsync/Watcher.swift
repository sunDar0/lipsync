import AppKit

/// 설치나 내려받기처럼 오래 걸리는 일을 답을 마친 뒤에도 지켜본다. 화면을 건드리지 않고 Claude 도 부르지 않는다.
@MainActor
final class Watcher {
    struct Job: Identifiable {
        let id: Int
        let what: String
        /// 끝난 뒤 이어서 할 일. 없으면 알리기만 한다.
        let then: String
        let kind: String
        let since: Date
        let until: Date
        var name = "", path = "", text = ""
        var gone = false
        var nextLook = Date.distantFuture
        var hits = 0
    }
    enum Outcome { case done(detail: String), look, expired }

    var onFinish: (Job, Outcome) -> Void = { _, _ in }
    private(set) var jobs: [Job] = []
    private let elements: Elements
    private var loop: Task<Void, Never>?
    private var lastId = 0

    init(elements: Elements) { self.elements = elements }

    /// began 은 이 일을 시킨 때. 지켜보기 전에 이미 끝난 것도 잡아낸다.
    func add(_ args: [String: Any], began: Date) async throws -> String {
        guard jobs.count < 5 else { throw Failure("이미 다섯 가지를 지켜보고 있다.") }
        let minutes = min(max((args["limit_min"] as? NSNumber)?.doubleValue ?? 60, 1), 240)
        lastId += 1
        var job = Job(id: lastId, what: args["what"] as? String ?? "하던 일", then: args["then"] as? String ?? "",
                      kind: args["kind"] as? String ?? "", since: began, until: Date().addingTimeInterval(minutes * 60))
        job.name = args["name"] as? String ?? ""
        job.path = ((args["path"] as? String ?? "") as NSString).expandingTildeInPath
        job.text = args["text"] as? String ?? ""
        job.gone = args["gone"] as? Bool ?? false
        switch job.kind {
        case "app" where !job.name.isEmpty, "file": break
        case "text" where !job.name.isEmpty && !job.text.isEmpty: break
        case "look": job.nextLook = Date().addingTimeInterval(max((args["after_sec"] as? NSNumber)?.doubleValue ?? 60, 30))
        default: throw Failure("kind 에 필요한 값이 빠졌다.")
        }
        if let found = await check(job) { return "이미 끝나 있다: \(found). 지켜보지 않는다." }
        jobs.append(job)
        start()
        return "지켜보기 시작했다(id \(job.id)). 끝나면 앱이 사용자에게 알린다. 기다리지 말고 답을 마친다."
    }

    func remove(_ id: Int?) -> Int {
        let before = jobs.count
        jobs.removeAll { id == nil || $0.id == id }
        return before - jobs.count
    }

    private func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while let self, !self.jobs.isEmpty {
                try? await Task.sleep(for: .seconds(2))
                await self.round()
            }
            self?.loop = nil
        }
    }

    private func round() async {
        for job in jobs {
            let now = Date()
            if job.kind == "look", now >= job.nextLook { finish(job, .look); continue }
            if let found = await check(job) {
                // 막 만들어지는 중일 수 있어 연달아 두 번 맞아야 끝난 것으로 본다.
                guard let i = jobs.firstIndex(where: { $0.id == job.id }) else { continue }
                jobs[i].hits += 1
                if jobs[i].hits >= 2 { finish(job, .done(detail: found)) }
                continue
            }
            if let i = jobs.firstIndex(where: { $0.id == job.id }), jobs[i].hits > 0 { jobs[i].hits = 0 }
            if now > job.until { finish(job, .expired) }
        }
    }

    private func finish(_ job: Job, _ outcome: Outcome) {
        guard remove(job.id) > 0 else { return }
        onFinish(job, outcome)
    }

    /// 끝났으면 무엇이 확인됐는지, 아니면 nil.
    private func check(_ job: Job) async -> String? {
        switch job.kind {
        case "app":
            let key = Operator.appKey(job.name)
            let fresh = Operator.installedApps().filter { Self.added($0) > job.since && Self.isWhole($0) }
            // 스토어에 적힌 이름과 설치된 이름이 다를 수 있어, 이름이 맞는 것을 먼저 찾고 없으면 새로 생긴 앱을 본다.
            let hit = fresh.first { Operator.appNames($0).contains { $0.contains(key) || key.contains($0) } } ?? fresh.first
            return hit.map { "새 앱 '\($0.deletingPathExtension().lastPathComponent)'" }
        case "file":
            let url: URL?
            if job.path.isEmpty {
                let all = (try? FileManager.default.contentsOfDirectory(at: .downloadsDirectory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
                if all.contains(where: { Self.partial.contains($0.pathExtension.lowercased()) && Self.added($0) > job.since }) { return nil }
                url = all.filter { Self.added($0) > job.since }.max { Self.added($0) < Self.added($1) }
            } else {
                url = URL(filePath: job.path)
            }
            guard let url, let v = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let changed = v[.modificationDate] as? Date, (v[.size] as? Int ?? 0) > 0,
                  Date().timeIntervalSince(changed) > 3, max(changed, Self.added(url)) > job.since else { return nil }
            return "파일 '\(url.lastPathComponent)'"
        case "text":
            guard let app = NSWorkspace.shared.runningApplications.first(where: { a in
                a.activationPolicy == .regular && Operator.appKey(a.localizedName ?? "") == Operator.appKey(job.name)
            }) else { return nil }
            guard let seen = await elements.contains(pid: app.processIdentifier, text: job.text) else { return nil }
            return seen != job.gone ? "\(job.name) 화면에서 '\(job.text)' \(job.gone ? "사라짐" : "나타남")" : nil
        default: return nil
        }
    }

    private static let partial: Set = ["crdownload", "download", "part", "partial", "appdownload"]
    private static func added(_ u: URL) -> Date {
        (try? u.resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate) ?? .distantPast
    }
    /// App Store 는 다 받기 전에 껍데기 앱을 먼저 만든다. 실행 파일까지 있고 몇 초 동안 바뀌지 않아야 끝난 것으로 본다.
    private static func isWhole(_ u: URL) -> Bool {
        let fm = FileManager.default
        let phone = u.appending(path: "WrappedBundle").resolvingSymlinksInPath()
        let (info, binaries) = fm.fileExists(atPath: phone.appending(path: "Info.plist").path)
            ? (phone.appending(path: "Info.plist"), phone) : (u.appending(path: "Contents/Info.plist"), u.appending(path: "Contents/MacOS"))
        guard let plist = NSDictionary(contentsOf: info), let name = plist["CFBundleExecutable"] as? String,
              let size = (try? fm.attributesOfItem(atPath: binaries.appending(path: name).path))?[.size] as? Int, size > 0 else { return false }
        return [u, u.appending(path: "Wrapper"), phone, u.appending(path: "Contents"), binaries].allSatisfy { f in
            guard let changed = (try? fm.attributesOfItem(atPath: f.path))?[.modificationDate] as? Date else { return true }
            return Date().timeIntervalSince(changed) > 4
        }
    }
}
