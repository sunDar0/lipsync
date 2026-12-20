import AppKit
import ApplicationServices

/// 앞쪽 앱의 화면 요소를 접근성 정보로 읽는다.
actor Elements {
    struct Item: @unchecked Sendable {
        let ref: AXUIElement
        let pid: pid_t
        let role: String
        let name: String
        let value: String
        let frame: CGRect
        let focused: Bool
    }

    struct Scene: Sendable {
        var app = ""
        var pid: pid_t = 0
        var bundle = ""
        var window = ""
        var items: [Item] = []
    }

    /// 앞쪽 창이 보여 주는 파일 경로나 웹 주소. 모르면 빈 글.
    func document(pid: pid_t) -> (window: String, document: String) {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.25)
        guard let w = Self.element(root, kAXFocusedWindowAttribute) ?? Self.element(root, kAXMainWindowAttribute) else { return ("", "") }
        let raw = Self.string(w, kAXDocumentAttribute)
        let url = URL(string: raw)
        return (Self.string(w, kAXTitleAttribute), url?.isFileURL == true ? url!.path(percentEncoded: false) : raw)
    }

    /// 앱의 창들에 이 글이 보이는지. 다 훑지 못했고 찾지도 못했으면 모른다는 뜻으로 nil.
    func contains(pid: pid_t, text: String) -> Bool? {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.25)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &raw) == .success,
              var queue = raw as? [AXUIElement], !queue.isEmpty else { return nil }
        let deadline = Date().addingTimeInterval(1)
        var head = 0
        while head < queue.count {
            guard Date() < deadline else { return nil }
            let node = queue[head]
            head += 1
            if let v = Self.values(node), [v[1], v[2], v[3]].contains(where: { ($0 as? String)?.localizedCaseInsensitiveContains(text) == true }) { return true }
            queue += Self.children(node)
        }
        return false
    }

    private static let maxItems = 140
    private static let budget: TimeInterval = 0.45
    private static let roles: [String: String] = [
        "AXButton": "버튼", "AXMenuButton": "메뉴 버튼", "AXPopUpButton": "선택 상자", "AXCheckBox": "체크",
        "AXRadioButton": "선택", "AXTextField": "입력창", "AXTextArea": "입력창", "AXSearchField": "검색창",
        "AXComboBox": "입력 상자", "AXLink": "링크", "AXMenuItem": "메뉴 항목", "AXMenuBarItem": "메뉴",
        "AXSlider": "슬라이더", "AXDisclosureTriangle": "펼침", "AXTab": "탭", "AXCell": "칸", "AXRow": "행",
        "AXStaticText": "글", "AXImage": "그림", "AXIncrementor": "증감", "AXSwitch": "스위치",
        "AXColorWell": "색",
    ]
    private static let attributes = [
        kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXPositionAttribute,
        kAXSizeAttribute, kAXHelpAttribute, kAXFocusedAttribute, "AXPlaceholderValue", kAXChildrenAttribute,
        "AXVisibleChildren", kAXSubroleAttribute,
    ] as CFArray

    private var prepared: Set<pid_t> = []

    /// window 를 주면 그 자리에 있는 창을, 안 주면 포커스된 창을 읽는다.
    func read(pid: pid_t, app: String, bundle: String, screen: CGRect, window: CGRect?) -> Scene {
        var scene = Scene(app: app, pid: pid, bundle: bundle)
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.25)
        prepare(root, pid: pid, bundle: bundle)

        var starts: [AXUIElement] = []
        if let w = window.flatMap({ Self.window(root, at: $0) }) ?? Self.element(root, kAXFocusedWindowAttribute) ?? Self.element(root, kAXMainWindowAttribute) {
            scene.window = Self.string(w, kAXTitleAttribute)
            starts.append(w)
        }
        if let bar = Self.element(root, kAXMenuBarAttribute) { starts.append(bar) }

        let deadline = Date().addingTimeInterval(Self.budget)
        var queue = starts.map { ($0, screen) }
        var texts: [Item] = []
        var head = 0
        while head < queue.count, scene.items.count < Self.maxItems, Date() < deadline {
            let (node, clip) = queue[head]
            head += 1
            guard let v = Self.values(node) else { continue }
            let role = v[0] as? String ?? ""
            let frame = Self.frame(v[4], v[5])
            // 닫혀 있는 메뉴의 항목은 화면에 없다.
            if role == "AXMenu", frame.width < 2 || frame.height < 2 { continue }
            var inner = clip
            if let word = Self.roles[role] {
                let seen = frame.intersection(clip)
                let item = Item(ref: node, pid: pid, role: word, name: Self.name(v), value: Self.value(v, role),
                                frame: seen, focused: v[7] as? Bool ?? false)
                let hasText = !item.name.isEmpty || !item.value.isEmpty
                if seen.width >= 4, seen.height >= 4 {
                    if role == "AXStaticText" || role == "AXImage" || role == "AXCell" || role == "AXRow" {
                        if hasText { texts.append(item) }
                    } else if hasText || word.hasPrefix("입력") || word == "검색창" {
                        scene.items.append(item)
                    }
                }
            }
            if role == "AXScrollArea" || role == "AXWebArea" || role == "AXWindow", !frame.isEmpty {
                inner = frame.intersection(clip)
                if inner.isEmpty { continue }
            }
            let children = (v[10] as? [AXUIElement]).flatMap { $0.isEmpty ? nil : $0 } ?? v[9] as? [AXUIElement] ?? []
            for c in children.prefix(400) { queue.append((c, inner)) }
        }
        scene.items += texts.prefix(max(0, Self.maxItems - scene.items.count))
        return scene
    }

    struct MenuItem: @unchecked Sendable {
        let ref: AXUIElement
        let path: String
        let shortcut: String
        let enabled: Bool
    }

    /// 메뉴를 열지 않고 끝 항목까지 모두 읽는다. 시스템 종료가 있는 Apple 메뉴는 뺀다.
    func menus(pid: pid_t) -> [MenuItem] {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.5)
        guard let bar = Self.element(root, kAXMenuBarAttribute) else { return [] }
        let deadline = Date().addingTimeInterval(3)
        var out: [MenuItem] = []
        func walk(_ node: AXUIElement, _ path: [String], _ depth: Int) {
            guard depth < 6, out.count < 1500, Date() < deadline else { return }
            for child in Self.children(node) {
                guard let v = Self.menuValues(child) else { continue }
                let title = Self.clean(v[0] as? String ?? "", 80)
                let inner = v[4] as? [AXUIElement] ?? []
                if v[5] as? String == "AXMenu" { walk(child, path, depth); continue }
                guard !title.isEmpty else { continue }
                if !inner.isEmpty {
                    walk(child, path + [title], depth + 1)
                } else {
                    out.append(MenuItem(ref: child, path: (path + [title]).joined(separator: " > "),
                                        shortcut: Self.shortcut(v[2] as? String, v[3] as? Int), enabled: v[1] as? Bool ?? true))
                }
            }
        }
        for top in Self.children(bar).dropFirst() {
            walk(top, [Self.string(top, kAXTitleAttribute)], 1)
        }
        return out
    }

    func menuItem(pid: pid_t, path: String) throws -> MenuItem {
        func key(_ s: String) -> [String] {
            s.components(separatedBy: ">").map { $0.lowercased().filter { !$0.isWhitespace && $0 != "…" && $0 != "." } }
        }
        let want = key(path)
        guard !want.contains(""), let last = want.last else { throw Failure("메뉴 경로가 비었습니다.") }
        let items = menus(pid: pid)
        if let exact = items.first(where: { key($0.path) == want }) { return exact }
        // 앞 단계를 빼먹었어도 이름이 하나뿐이면 그것이다.
        let same = items.filter { key($0.path).last == last }
        if same.count == 1 { return same[0] }
        throw Failure("'\(path)' 메뉴를 찾지 못했습니다." + (same.isEmpty ? " menus 로 확인한다." : " 후보: " + same.prefix(5).map(\.path).joined(separator: ", ")))
    }

    func press(_ item: MenuItem) throws {
        let r = AXUIElementPerformAction(item.ref, kAXPressAction as CFString)
        // 대화상자를 띄우는 메뉴는 실행되고도 응답이 늦어 시간 초과로 돌아온다.
        guard r == .success || r == .cannotComplete else { throw Failure("'\(item.path)' 메뉴를 실행하지 못했습니다.") }
    }

    private static func children(_ e: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &v)
        return v as? [AXUIElement] ?? []
    }

    private static func menuValues(_ e: AXUIElement) -> [Any]? {
        let keys = [kAXTitleAttribute, kAXEnabledAttribute, kAXMenuItemCmdCharAttribute, kAXMenuItemCmdModifiersAttribute,
                    kAXChildrenAttribute, kAXRoleAttribute] as CFArray
        var out: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, keys, AXCopyMultipleAttributeOptions(), &out) == .success,
              let list = out as? [Any], list.count == 6 else { return nil }
        return list
    }

    private static func shortcut(_ char: String?, _ modifiers: Int?) -> String {
        guard let char, !char.isEmpty, let c = char.unicodeScalars.first, c.value > 32 else { return "" }
        let m = modifiers ?? 0
        var parts = m & 8 == 0 ? ["cmd"] : []
        if m & 4 != 0 { parts.append("ctrl") }
        if m & 2 != 0 { parts.append("alt") }
        if m & 1 != 0 { parts.append("shift") }
        return (parts + [char.lowercased()]).joined(separator: "+")
    }

    /// 누르기 직전의 실제 위치. 요소가 사라졌거나 옮겨졌는지 알 수 있다.
    func currentFrame(_ item: Item) -> CGRect? {
        guard let v = Self.values(item.ref), v[0] is String else { return nil }
        let f = Self.frame(v[4], v[5])
        guard f.width > 0, f.height > 0, Self.name(v) == item.name else { return nil }
        return f
    }

    /// 그 점에 실제로 놓인 요소의 이름들(안쪽부터)과 주인 앱.
    func hit(_ p: CGPoint) -> (names: [String], pid: pid_t, secure: Bool)? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &found) == .success, let found else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(found, &pid)
        var names: [String] = []
        var secure = false
        var node: AXUIElement? = found
        for _ in 0..<3 {
            guard let n = node, let v = Self.values(n) else { break }
            let role = v[0] as? String ?? ""
            if role == "AXWindow" || role == "AXWebArea" || role == "AXScrollArea" { break }
            if v[11] as? String == "AXSecureTextField" { secure = true }
            let name = Self.name(v)
            if !name.isEmpty { names.append(name) }
            node = Self.element(n, kAXParentAttribute)
        }
        return (names, pid, secure)
    }

    /// 글을 쓰는 칸에 초점이 있는지.
    func focusIsText() -> Bool {
        guard let f = Self.element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) else { return false }
        return ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(Self.string(f, kAXRoleAttribute))
    }

    func focusIsSecure() -> Bool {
        guard let f = Self.element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) else { return false }
        return Self.string(f, kAXSubroleAttribute) == "AXSecureTextField"
    }

    /// 크로뮴 계열과 일렉트론 앱은 요청해야 웹 내용의 요소를 내준다.
    private func prepare(_ root: AXUIElement, pid: pid_t, bundle: String) {
        guard prepared.insert(pid).inserted else { return }
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let chromium = ["chrome", "chromium", "brave", "edge", "arc", "ego", "vivaldi", "opera"]
        if chromium.contains(where: bundle.lowercased().contains) {
            AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
    }

    private static func values(_ e: AXUIElement) -> [Any]? {
        var out: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, attributes, AXCopyMultipleAttributeOptions(), &out) == .success,
              let list = out as? [Any], list.count == 12 else { return nil }
        return list
    }

    private static func name(_ v: [Any]) -> String {
        for i in [1, 2, 8, 6] {
            if let s = v[i] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return clean(s, 80) }
        }
        if v[0] as? String == "AXStaticText", let s = v[3] as? String { return clean(s, 80) }
        return ""
    }

    private static func value(_ v: [Any], _ role: String) -> String {
        if role == "AXStaticText" || v[11] as? String == "AXSecureTextField" { return "" }
        if let s = v[3] as? String { return clean(s, 60) }
        if let n = v[3] as? NSNumber { return n.stringValue }
        return ""
    }

    private static func clean(_ s: String, _ max: Int) -> String {
        let one = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return one.count > max ? one.prefix(max) + "…" : one
    }

    private static func frame(_ position: Any, _ size: Any) -> CGRect {
        var p = CGPoint.zero, s = CGSize.zero
        let a = position as CFTypeRef, b = size as CFTypeRef
        guard CFGetTypeID(a) == AXValueGetTypeID(), CFGetTypeID(b) == AXValueGetTypeID(),
              AXValueGetValue(a as! AXValue, .cgPoint, &p), AXValueGetValue(b as! AXValue, .cgSize, &s) else { return .zero }
        return CGRect(origin: p, size: s)
    }

    private static func window(_ root: AXUIElement, at frame: CGRect) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &v) == .success, let list = v as? [AXUIElement] else { return nil }
        return list.first { w in
            guard let a = values(w) else { return false }
            let f = Self.frame(a[4], a[5])
            return abs(f.minX - frame.minX) < 3 && abs(f.minY - frame.minY) < 3 && abs(f.width - frame.width) < 3 && abs(f.height - frame.height) < 3
        }
    }

    private static func element(_ e: AXUIElement, _ key: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private static func string(_ e: AXUIElement, _ key: String) -> String {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(e, key as CFString, &v)
        return v as? String ?? ""
    }
}
