import Foundation

/// 되돌리기 어려운 동작인지 모델의 판단과 별개로 앱이 확인한다.
enum Guard {
    private static let words = try! NSRegularExpression(
        pattern: "보내기|전송|발송|삭제|휴지통 비우기|결제|구매|주문하기|송금|이체|게시|올리기|발행|제출|탈퇴|초기화"
            + #"|\b(send|delete|erase|purchase|buy|pay|checkout|place order|post|publish|submit|empty trash|discard)\b"#,
        options: [.caseInsensitive])
    /// 현금 가격. 게임 안의 재화는 화폐 기호가 없다.
    private static let price = try! NSRegularExpression(pattern: #"[₩$€¥]\s?\d|\d[\d,.]*\s?원(?![가-힣])|\b(KRW|USD)\b"#)
    private static let messengers = ["kakao", "slack", "com.apple.mobilesms", "telegram", "discord", "line", "teams", "whatsapp"]
    private static let terminals = ["terminal", "iterm", "ghostty", "warp", "alacritty", "kitty", "wezterm", "orca"]

    static func isMessenger(_ bundle: String) -> Bool { messengers.contains(where: bundle.lowercased().contains) }
    static func isTerminal(_ bundle: String) -> Bool { terminals.contains(where: bundle.lowercased().contains) }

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

    static func text(_ text: String, bundle: String) -> String? {
        text.contains(where: \.isNewline) && isTerminal(bundle) ? "터미널 명령 실행" : nil
    }
}
