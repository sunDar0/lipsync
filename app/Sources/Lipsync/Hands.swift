import AppKit
import Carbon.HIToolbox

/// 마우스와 키보드 입력을 만든다. 우리가 만든 입력에는 표식을 달아 사용자의 입력과 구별한다.
@MainActor
final class Hands {
    nonisolated static let mark: Int64 = 0x5650_494C
    private let source = CGEventSource(stateID: .combinedSessionState)
    private var lastUserMove = Date.distantPast
    /// 사용자가 마지막으로 손을 댄 때: 글쇠나 마우스 버튼을 눌렀거나, 굴렸거나, 마우스를 일부러 옮겼다.
    /// 커서나 앞쪽 창이 바뀌었을 수 있고, 사용자가 마우스를 쥐고 있다는 뜻이다.
    private(set) var lastUserPress = Date.distantPast
    /// 사용자가 마우스를 옮기기 시작한 자리. 책상이 흔들려 조금 밀린 것과 일부러 옮긴 것을 가른다.
    private var moveFrom = CGPoint.zero
    /// 이만큼 넘게 옮기면 일부러 가져간 것으로 본다(포인트).
    private static let taken: CGFloat = 40
    private var monitors: [Any] = []

    /// 사용자가 마우스나 키보드를 쓰지 않은 지 얼마나 됐는지.
    var userIdle: TimeInterval { Date().timeIntervalSince(max(lastUserMove, lastUserPress)) }

    func watchUser() {
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .leftMouseDragged, .rightMouseDown, .scrollWheel, .keyDown]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in
            guard e.cgEvent?.getIntegerValueField(.eventSourceUserData) != Hands.mark else { return }
            var pressed = [.leftMouseDown, .rightMouseDown, .keyDown, .leftMouseDragged, .scrollWheel].contains(e.type)
            let at = e.cgEvent?.location
            MainActor.assumeIsolated {
                guard let self else { return }
                if e.type == .mouseMoved, let at {
                    // 한동안 가만히 있다가 다시 움직이면 거기서부터 잰다.
                    if Date().timeIntervalSince(self.lastUserMove) > 0.5 { self.moveFrom = at }
                    if hypot(at.x - self.moveFrom.x, at.y - self.moveFrom.y) >= Self.taken { pressed = true }
                }
                self.lastUserMove = Date()
                if pressed { self.lastUserPress = Date() }
            }
        }) { monitors.append(m) }
    }

    /// 사용자가 마우스나 키보드를 쓰는 중이면 손을 뗄 때까지 기다린다. 글을 쓰다 잠깐 쉬는 것은 쓰는 중으로 본다.
    func yieldToUser(limit: Double = 8) async throws {
        let deadline = Date().addingTimeInterval(limit)
        while Date().timeIntervalSince(lastUserMove) < 0.6 || Date().timeIntervalSince(lastUserPress) < 1.5 {
            guard Date() < deadline else { throw Failure("사용자가 마우스나 키보드를 계속 쓰고 있어 멈췄습니다.") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func click(_ p: CGPoint, right: Bool = false, count: Int = 1) async throws {
        try await move(p)
        let (down, up, button): (CGEventType, CGEventType, CGMouseButton) =
            right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
        for i in 1...count {
            for type in [down, up] {
                let e = mouse(type, p, button)
                e?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
                post(e)
                // 여기서 취소되면 버튼이 눌린 채 남으므로 취소와 무관하게 쉰다.
                usleep(18_000)
            }
        }
    }

    func drag(from a: CGPoint, to b: CGPoint) async throws {
        try await move(a)
        post(mouse(.leftMouseDown, a, .left))
        var last = a
        defer { post(mouse(.leftMouseUp, last, .left)) }
        try await Task.sleep(for: .milliseconds(60))
        for i in 1...24 {
            let t = CGFloat(i) / 24
            last = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            post(mouse(.leftMouseDragged, last, .left))
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(60))
    }

    func scroll(at p: CGPoint, dx: CGFloat, dy: CGFloat) async throws {
        try await move(p)
        let steps = 12
        for _ in 0..<steps {
            let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                            wheel1: Int32(dy / CGFloat(steps)), wheel2: Int32(dx / CGFloat(steps)), wheel3: 0)
            e?.flags = []
            post(e)
            try await Task.sleep(for: .milliseconds(12))
        }
    }

    /// 입력기와 무관하게 글자를 그대로 넣는다. 한 번에 여러 글자를 보내면 첫 글자만 받는 앱이 있어 하나씩 보낸다.
    /// 글자마다 check 를 불러, 사용자가 끼어들었거나 앞쪽 앱이 바뀌었으면 남은 글자를 보내지 않는다.
    func type(_ text: String, softBreaks: Bool, check: () async throws -> Void) async throws {
        for (n, c) in text.enumerated() {
            do { try await check() } catch is CancellationError { throw CancellationError() } catch {
                throw Failure("\(error.localizedDescription) 전체 \(text.count)자 중 앞의 \(n)자만 입력했다.")
            }
            if c.isNewline {
                try await press(softBreaks ? ["shift", "return"] : ["return"])
            } else if c == "\t" {
                try await press(["tab"])
            } else {
                let units = Array(String(c).utf16)
                let code = Self.codes[String(c).lowercased()] ?? 0
                for down in [true, false] {
                    let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
                    e?.flags = []
                    e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    post(e)
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        try await Task.sleep(for: .milliseconds(20))
    }

    func press(_ combo: [String]) async throws {
        var flags: CGEventFlags = []
        var code: CGKeyCode?
        for part in combo {
            switch part {
            case "cmd": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt": flags.insert(.maskAlternate)
            case "ctrl": flags.insert(.maskControl)
            case "fn": flags.insert(.maskSecondaryFn)
            default:
                guard let k = Self.codes[part] else { throw Failure("모르는 키입니다: \(part)") }
                code = k
            }
        }
        guard let code else { throw Failure("누를 키가 없습니다.") }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            e?.flags = flags
            post(e)
            usleep(12_000)
        }
        try await Task.sleep(for: .milliseconds(20))
    }

    /// 글쇠 조합을 글쇠 번호와 보조 글쇠로 바꾼다.
    static func keyCode(_ combo: [String]) throws -> (code: CGKeyCode, flags: CGEventFlags) {
        var flags: CGEventFlags = []
        var code: CGKeyCode?
        for part in combo {
            switch part {
            case "cmd": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt": flags.insert(.maskAlternate)
            case "ctrl": flags.insert(.maskControl)
            default:
                guard let k = codes[part] else { throw Failure("모르는 키입니다: \(part)") }
                code = k
            }
        }
        guard let code else { throw Failure("누를 키가 없습니다.") }
        return (code, flags)
    }

    static func parse(_ keys: String) -> [String] {
        let alias = ["command": "cmd", "⌘": "cmd", "option": "alt", "opt": "alt", "⌥": "alt", "control": "ctrl", "⌃": "ctrl",
                     "⇧": "shift", "enter": "return", "escape": "esc", "backspace": "delete", "arrowup": "up", "arrowdown": "down",
                     "arrowleft": "left", "arrowright": "right", "plus": "=", "minus": "-"]
        return keys.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }.map { alias[$0] ?? $0 }
    }

    private func move(_ p: CGPoint) async throws {
        try await yieldToUser()
        let from = CGEvent(source: nil)?.location ?? p
        let steps = hypot(p.x - from.x, p.y - from.y) < 4 ? 1 : 7
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let at = CGPoint(x: from.x + (p.x - from.x) * t, y: from.y + (p.y - from.y) * t)
            post(mouse(.mouseMoved, at, .left))
            try await Task.sleep(for: .milliseconds(8))
        }
    }

    /// 마우스 입력을 만든다. 직전에 보낸 단축키의 cmd 나 shift 가 따라붙지 않게 보조 글쇠를 비운다.
    /// 따라붙으면 누르기가 cmd+누르기가 되어, 뒤 창이 앞으로 오지 않고 끌기가 다른 동작이 된다.
    private func mouse(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton) -> CGEvent? {
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button)
        e?.flags = []
        return e
    }

    private func post(_ event: CGEvent?) {
        event?.setIntegerValueField(.eventSourceUserData, value: Self.mark)
        event?.post(tap: .cghidEventTap)
    }

    /// 글쇠 번호의 이름. 사용자가 누른 단축키를 적을 때 쓴다.
    static func keyName(_ code: CGKeyCode) -> String? { codes.first { $0.value == code }?.key }

    private static let codes: [String: CGKeyCode] = {
        var m: [String: Int] = [
            "return": kVK_Return, "tab": kVK_Tab, "space": kVK_Space, "delete": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
            "esc": kVK_Escape, "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
            "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash,
            "\\": kVK_ANSI_Backslash, "`": kVK_ANSI_Grave,
        ]
        let letters = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I,
                       kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
                       kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X, kVK_ANSI_Y, kVK_ANSI_Z]
        for (c, k) in zip("abcdefghijklmnopqrstuvwxyz", letters) { m[String(c)] = k }
        let digits = [kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        for (i, k) in digits.enumerated() { m[String(i)] = k }
        let f = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12]
        for (i, k) in f.enumerated() { m["f\(i + 1)"] = k }
        return m.mapValues { CGKeyCode($0) }
    }()
}
