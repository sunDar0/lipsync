import AppKit
import SwiftTerm
import SwiftUI

/// 터미널에 찍히는 글에서 토큰을 가로챈다. 토큰이 시작되는 자리부터는 화면에 내보내지 않는다.
final class TokenCatcher {
    private static let prefix = Array("sk-ant-oat01-".utf8)
    private var held: [UInt8] = []
    private var caught: [UInt8] = []
    private(set) var seen = false

    /// 받은 글 가운데 화면에 보여도 되는 부분을 돌려준다.
    func take(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        if seen {
            caught += bytes
            return []
        }
        let data = held + bytes
        held = []
        if let at = data.indices.first(where: { data[$0...].starts(with: Self.prefix) }) {
            seen = true
            caught = Array(data[at...])
            return Array(data[..<at])
        }
        // 토큰의 앞머리가 끊겨 들어왔을 수 있다. 그만큼은 다음 글과 이어 본다.
        let keep = (1..<Self.prefix.count).reversed().first { $0 <= data.count && data.suffix($0).elementsEqual(Self.prefix.prefix($0)) } ?? 0
        held = Array(data.suffix(keep))
        return Array(data.dropLast(keep))
    }

    /// 가로챈 글에서 읽어 낸 토큰.
    var token: String? {
        guard seen, var text = String(bytes: caught, encoding: .utf8) ?? String(data: Data(caught), encoding: .ascii) else { return nil }
        // 색과 커서를 다루는 제어 글자를 걷어 낸다.
        for pattern in ["\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)", "\u{1B}\\[[0-?]*[ -/]*[@-~]", "\u{1B}[@-Z\\\\-_]"] {
            text = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        let lines = text.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
        let isPart: (Character) -> Bool = { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        var token = String(lines[0].prefix(while: isPart))
        // 긴 토큰은 창 너비에서 줄이 바뀐다. 첫 줄이 토큰으로 끝났고 다음 줄이 통째로 토큰 글자면 이어 붙인다.
        if lines[0].trimmingCharacters(in: .whitespaces).count == token.count {
            for line in lines.dropFirst() {
                let part = line.trimmingCharacters(in: .whitespaces)
                guard !part.isEmpty, part.allSatisfy(isPart) else { break }
                token += part
            }
        }
        return TokenStore.clean(token)
    }
}

/// 로그인 명령 하나만 돌리는 터미널. 사용자는 엔터만 누른다.
struct LoginTerminal: NSViewRepresentable {
    enum Outcome { case started, token(String), failed(String) }
    /// 돌릴 명령. 시험할 때는 다른 것으로 바꿔 넣는다.
    let command: (path: String, args: [String])
    /// 사용자가 누르지 않아도 바로 시작한다(시험용).
    var autostart = false
    let onOutcome: (Outcome) -> Void

    func makeCoordinator() -> Runner { Runner(command: command, onOutcome: onOutcome) }

    func makeNSView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .init(x: 0, y: 0, width: 660, height: 290), font: .monospacedSystemFont(ofSize: 11, weight: .regular))
        view.nativeBackgroundColor = NSColor(red: 0.07, green: 0.06, blue: 0.10, alpha: 1)
        view.nativeForegroundColor = NSColor(white: 0.92, alpha: 1)
        view.terminalDelegate = context.coordinator
        context.coordinator.view = view
        view.feed(text: "\u{1B}[2m# 엔터를 누르면 브라우저가 열립니다. 토큰은 화면에 보이지 않고 키체인에 저장됩니다.\u{1B}[0m\r\n\r\n\u{1B}[35m$\u{1B}[0m claude setup-token")
        DispatchQueue.main.async {
            view.window?.makeFirstResponder(view)
            if autostart { context.coordinator.start() }
        }
        return view
    }

    func updateNSView(_ view: TerminalView, context: Context) {}

    static func dismantleNSView(_ view: TerminalView, coordinator: Runner) { coordinator.stop() }

    final class Runner: NSObject, TerminalViewDelegate, LocalProcessDelegate {
        private let command: (path: String, args: [String])
        private let onOutcome: (Outcome) -> Void
        weak var view: TerminalView?
        private var process: LocalProcess?
        private let catcher = TokenCatcher()
        private var done = false
        private var closing: DispatchWorkItem?
        /// 터미널 화면의 칸 수.
        private var size = (cols: 94, rows: 18)

        init(command: (path: String, args: [String]), onOutcome: @escaping (Outcome) -> Void) {
            self.command = command
            self.onOutcome = onOutcome
        }

        func start() {
            guard process == nil else { return }
            view?.feed(text: "\r\n")
            guard FileManager.default.isExecutableFile(atPath: command.path) else {
                view?.feed(text: "\u{1B}[31m로그인 명령을 찾지 못했습니다.\u{1B}[0m\r\n")
                return onOutcome(.failed("로그인 명령을 찾지 못했습니다."))
            }
            let home = Brain.home.appending(path: "claude")
            try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // 사용자의 다른 Claude 설정을 건드리지 않게 이 앱의 자리에서 돌린다.
            let env = ["PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "HOME=\(NSHomeDirectory())", "TERM=xterm-256color", "LANG=en_US.UTF-8",
                       "CLAUDE_CONFIG_DIR=\(home.path)"]
            let p = LocalProcess(delegate: self, dispatchQueue: .main)
            process = p
            p.startProcess(executable: command.path, args: command.args, environment: env, currentDirectory: NSTemporaryDirectory())
            onOutcome(.started)
        }

        func stop() {
            closing?.cancel()
            if process?.running == true { process?.terminate() }
        }

        /// 토큰 뒤에 더 나올 글이 멎으면 읽어 낸다.
        private func finish() {
            guard !done else { return }
            done = true
            closing?.cancel()
            if let token = catcher.token {
                view?.feed(text: "\r\n\u{1B}[32m✓ 토큰을 받았습니다. 화면에는 보이지 않게 가렸습니다.\u{1B}[0m\r\n")
                onOutcome(.token(token))
            } else if catcher.seen {
                view?.feed(text: "\r\n\u{1B}[31m토큰을 읽지 못했습니다. 아래의 '직접 붙여 넣기'를 써 주세요.\u{1B}[0m\r\n")
                onOutcome(.failed("토큰을 읽지 못했습니다."))
            } else {
                onOutcome(.failed("로그인이 끝나지 않았습니다. 엔터를 눌러 다시 시작할 수 있습니다."))
                // 다시 해 볼 수 있게 처음 상태로 돌린다.
                process = nil
                done = false
                view?.feed(text: "\r\n\u{1B}[35m$\u{1B}[0m claude setup-token")
                return
            }
            stop()
        }

        // MARK: 명령이 찍는 글

        func dataReceived(slice: ArraySlice<UInt8>) {
            let visible = catcher.take(slice)
            if !visible.isEmpty { view?.feed(byteArray: visible[...]) }
            guard catcher.seen, !done else { return }
            closing?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.finish() }
            closing = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
        }

        func processTerminated(_ source: LocalProcess, exitCode: Int32?) { finish() }

        func getWindowSize() -> winsize {
            winsize(ws_row: UInt16(size.rows), ws_col: UInt16(size.cols), ws_xpixel: 0, ws_ypixel: 0)
        }

        // MARK: 사용자가 누른 글쇠

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            if let process, process.running {
                process.send(data: data)
            } else if process == nil, data.contains(13) {
                start()
            }
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) { size = (newCols, newRows) }
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
        func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
            // 로그인 주소만 연다.
            if let url = URL(string: request.link), url.scheme == "https" { NSWorkspace.shared.open(url) }
        }
    }
}
