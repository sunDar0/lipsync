import AppKit

/// 터미널에서 실행하는 점검 모드.
@MainActor
final class Probe {
    let text: String
    let dryRun: Bool
    let approve: Bool
    let stopAfter: Double?
    private let begin = Date()

    init(text: String, dryRun: Bool, approve: Bool, stopAfter: Double?) {
        self.text = text
        self.dryRun = dryRun
        self.approve = approve
        self.stopAfter = stopAfter
    }

    func log(_ s: String) { print(String(format: "[%6.2f] ", Date().timeIntervalSince(begin)) + s) }

    func finish(_ s: String, failed: Bool) {
        log(failed ? "실패: \(s)" : "끝: \(s)")
        fflush(stdout)
        exit(failed ? 1 : 0)
    }

    static func json(_ v: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .withoutEscapingSlashes])).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
}
