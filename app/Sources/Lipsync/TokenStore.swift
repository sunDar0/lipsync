import Foundation
import Security

/// 장기 토큰을 로그인 키체인에만 둔다.
enum TokenStore {
    private static let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "local.voicepilot.claude-token",
        kSecAttrAccount: "claude",
    ]

    static func load() -> String? {
        var q = query
        q[kSecReturnData] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func save(_ token: String) throws {
        let data = Data(token.utf8)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query
            q[kSecValueData] = data
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw Failure("키체인에 저장하지 못했습니다: \(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")")
        }
    }

    static func delete() { SecItemDelete(query as CFDictionary) }

    static func clean(_ raw: String) -> String? {
        let t = raw.filter { !$0.isWhitespace }
        return t.hasPrefix("sk-ant-oat") && t.count > 40 ? t : nil
    }
}
