import Foundation

/// 되돌리기 어려운 동작인지 모델의 판단과 별개로 앱이 확인한다.
enum Guard {
    /// 파일로 내보내기는 이 맥 안에 파일을 만드는 일이라 "보내기"에서 뺀다.
    private static let words = try! NSRegularExpression(
        pattern: "(?<!내)보내기|전송|발송|삭제|휴지통 비우기|결제|구매|주문하기|송금|이체|게시|올리기|발행|제출|탈퇴|초기화"
            + #"|\b(send|delete|erase|purchase|buy|pay|checkout|place order|post|publish|submit|empty trash|discard)\b"#,
        options: [.caseInsensitive])
    /// 현금 가격. 게임 안의 재화는 화폐 기호가 없다.
    private static let price = try! NSRegularExpression(pattern: #"[₩$€¥]\s?\d|\d[\d,.]*\s?원(?![가-힣])|\b(KRW|USD)\b"#)
    private static let messengers = ["kakao", "slack", "com.apple.mobilesms", "telegram", "discord", "line", "teams", "whatsapp"]
    private static let terminals = ["terminal", "iterm", "ghostty", "warp", "alacritty", "kitty", "wezterm", "orca"]

    static func isMessenger(_ bundle: String) -> Bool { messengers.contains(where: bundle.lowercased().contains) }
    static func isTerminal(_ bundle: String) -> Bool { terminals.contains(where: bundle.lowercased().contains) }

    // MARK: 승인으로도 풀리지 않는 것

    /// 맥을 끄거나, 디스크를 지우거나, 관리자 권한을 얻는 일은 사용자가 승인해도 비서가 하지 않는다.
    /// 판단은 모델이 먼저 하고, 여기서는 화면과 입력에서 확실히 읽히는 것만 한 번 더 막는다.
    static let refusal = " 시스템을 끄거나 망가뜨리거나 관리자 권한을 얻는 일은 승인을 받아도 하지 않는다. 다른 길로 돌아서 하지도 않는다. 사용자에게 직접 해야 한다고 알린다."

    /// 관리자 암호나 Touch ID 를 묻는 창, 끄기 전에 확인하는 창을 띄우는 프로세스.
    private static let gates = ["com.apple.securityagent", "com.apple.localauthentication.ui", "com.apple.coreauthd", "com.apple.loginwindow"]
    static func isGate(_ bundle: String) -> Bool { gates.contains(where: bundle.lowercased().hasPrefix) }

    private static func rx(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: [.caseInsensitive]) }
    private static func hit(_ r: NSRegularExpression, _ t: String) -> Bool { r.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil }
    /// 애플 메뉴의 끄기 항목. 게임의 '다시 시작'과 섞이지 않게 맥이 쓰는 이름 그대로만 본다.
    private static let power = rx(#"^(시스템 종료|재시동|Shut Down|Restart)(…|\.\.\.)$|로그아웃(…|\.\.\.)$|^Log Out .*(…|\.\.\.)$"#)
    private static let wipe = rx(#"모든 콘텐츠 및 설정 지우기|Erase All Content and Settings|^(Mac 지우기|Erase Mac)"#)
    private static let diskWords = rx(#"^(지우기|파티션|복원|삭제|Erase|Partition|Restore|Delete)(…|\.\.\.)?$|볼륨 (그룹 )?(삭제|지우기)|Delete .*Volume|Erase Volume"#)
    private static let command = rx([
        #"(^|[\s;&|(`])(sudo|doas)(\s|$)"#, #"(^|[\s;&|(`])su(\s+-|\s+root|\s*$)"#,
        #"(^|[\s;&|(`])(shutdown|reboot|halt|poweroff)(\s|$)"#,
        #"diskutil\s+(erase|reformat|partition|zero|secureErase|randomDisk|apfs\s+(delete|erase)|cs\s+delete)"#,
        #"(^|[\s;&|(`])(mkfs|newfs)[\w.]*\s"#, #"(^|[\s;&|(`])dd\s.*of=/dev/"#, #">\s*/dev/r?disk"#,
        #"rm\s+(-[a-z]*\s+)*-[a-z]*[rR][a-z]*\s+(-[a-z]*\s+)*(/|~|\$HOME|/\*|~/\*|/(System|Library|Users|Applications|usr|bin|sbin|etc|var|private)/?)(\s|$)"#,
        #"csrutil\s|spctl\s+--(master|global)-disable|fdesetup\s+disable|nvram\s+[^-p]|(^|\s)bless\s"#,
        #"dseditgroup\s.*admin|dscl\s.*(admin|passwd|-create|-delete)|visudo|/etc/sudoers"#,
        #"ch(mod|own)\s+(-[a-z]*\s+)*-[a-z]*R[a-z]*\s.*\s/(System|Library|usr|bin|sbin|etc|var|private)?/?(\s|$)"#,
        #"launchctl\s+(reboot|bootout\s+system)|killall\s+(-\S+\s+)*(loginwindow|WindowServer)"#,
        #"(shut\s*down|restart|log\s*out)\b.*System Events|System Events.*\b(shut\s*down|restart|log\s*out)|with administrator privileges"#,
        #":\(\)\s*\{.*\|.*&\s*\}"#,
    ].joined(separator: "|"))
    private static let scripters = ["com.apple.scripteditor", "com.apple.automator", "com.apple.shortcuts"]
    private static func runsText(_ bundle: String) -> Bool { isTerminal(bundle) || scripters.contains(where: bundle.lowercased().hasPrefix) }

    static func forbidden(click names: [String], bundle: String) -> String? {
        if isGate(bundle) { return "관리자 권한이나 시스템 종료를 확인하는 창" }
        let short = names.filter { $0.count <= 40 }
        if let n = short.first(where: { hit(power, $0) }) { return "'\(n)'" }
        if let n = short.first(where: { hit(wipe, $0) }) { return "'\(n)'" }
        if bundle.lowercased() == "com.apple.diskutility", let n = short.first(where: { hit(diskWords, $0) }) { return "디스크 유틸리티의 '\(n)'" }
        return nil
    }

    static func forbidden(key combo: Set<String>, bundle: String) -> String? {
        if isGate(bundle) { return "관리자 권한이나 시스템 종료를 확인하는 창" }
        // 로그아웃, 그리고 묻지 않고 끄거나 재시동하는 단축키.
        if combo.contains("cmd"), combo.contains("shift"), combo.contains("q") { return "로그아웃 단축키" }
        if combo.contains("ctrl"), combo.contains("cmd") || combo.contains("alt") || combo.contains("opt") || combo.contains("option"),
           !combo.isDisjoint(with: ["eject", "power"]) { return "끄기 단축키" }
        return nil
    }

    static func forbidden(text: String, bundle: String) -> String? {
        if isGate(bundle) { return "관리자 권한이나 시스템 종료를 확인하는 창" }
        guard runsText(bundle), hit(command, text) else { return nil }
        return "시스템을 끄거나 지우거나 관리자 권한을 얻는 명령"
    }

    static func click(names: [String], bundle: String) -> String? {
        // 계산기의 '삭제'는 숫자 하나를 지우는 버튼이다.
        if bundle == "com.apple.calculator" { return nil }
        // 긴 글(본문 속 문장)은 버튼 이름이 아니다.
        return names.first { n in
            n.count <= 40 && [words, price].contains { $0.firstMatch(in: n, range: NSRange(n.startIndex..., in: n)) != nil }
        }.map { "'\($0)' 누르기" }
    }

    static func key(_ combo: Set<String>, bundle: String) -> String? {
        let enter = combo.contains("return") || combo.contains("enter")
        if enter, combo.contains("cmd") || combo.contains("ctrl") { return "보내기 단축키 누르기" }
        if enter, !combo.contains("shift"), isMessenger(bundle) { return "메시지 보내기" }
        if enter, isTerminal(bundle) { return "터미널 명령 실행" }
        if combo.contains("delete"), combo.contains("cmd"), bundle == "com.apple.finder" { return "파일을 휴지통으로 옮기기" }
        return nil
    }

    /// 값을 치르는 일로 보이는지. 승인 창에서 취소를 앞세우는 데만 쓴다: 사용자가 시킨 일이어도 돈은 한 번 더 조심한다.
    static func pays(_ what: String) -> Bool {
        price.firstMatch(in: what, range: NSRange(what.startIndex..., in: what)) != nil
            || what.range(of: "결제|구매|구입|충전|purchase|buy|pay|checkout", options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func text(_ text: String, bundle: String) -> String? {
        text.contains(where: \.isNewline) && isTerminal(bundle) ? "터미널 명령 실행" : nil
    }
}
