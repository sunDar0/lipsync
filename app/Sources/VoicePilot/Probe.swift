import AppKit

/// 터미널에서 실행하는 점검 모드.
@MainActor
final class Probe {
    let text: String
    let dryRun: Bool
    let approve: Bool
    let stopAfter: Double?
    /// 글 대신 이 소리 파일을 마이크처럼 흘려 넣는다.
    let audio: URL?
    /// 소리를 다 흘려 넣기 전에는 한 명령이 끝나도 계속 실행한다.
    var playing = false
    private let begin = Date()

    init(text: String, dryRun: Bool, approve: Bool, stopAfter: Double?, audio: URL?) {
        self.text = text
        self.dryRun = dryRun
        self.approve = approve
        self.stopAfter = stopAfter
        self.audio = audio
    }

    func log(_ s: String) { print(String(format: "[%6.2f] ", Date().timeIntervalSince(begin)) + s) }

    func finish(_ s: String, failed: Bool) {
        log(failed ? "실패: \(s)" : "끝: \(s)")
        if playing { return }
        fflush(stdout)
        exit(failed ? 1 : 0)
    }

    static func json(_ v: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .withoutEscapingSlashes])).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
}
