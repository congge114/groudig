import Foundation

/// Tracks the most recent local scroll so follow-up nudges ("再滚一下", "again")
/// can safely repeat within a short time window.
struct InstantCommandState: Equatable {
    static let defaultRepeatWindow: Double = 8.0

    var lastScrollDirection: String?
    var lastScrollTimestamp: Double?
    var lastScrollBundleID: String?

    init(
        lastScrollDirection: String? = nil,
        lastScrollTimestamp: Double? = nil,
        lastScrollBundleID: String? = nil
    ) {
        self.lastScrollDirection = lastScrollDirection
        self.lastScrollTimestamp = lastScrollTimestamp
        self.lastScrollBundleID = lastScrollBundleID
    }

    mutating func recordScroll(direction: String, at timestamp: Double = now(), bundleID: String? = nil) {
        let dir = direction.lowercased()
        guard ["up", "down", "left", "right"].contains(dir) else { return }
        lastScrollDirection = dir
        lastScrollTimestamp = timestamp
        lastScrollBundleID = Self.normalizedBundleID(bundleID)
    }

    mutating func record(_ match: InstantCommands.Match, at timestamp: Double = now(), bundleID: String? = nil) {
        switch match.action {
        case .scroll(let direction, _):
            recordScroll(direction: direction, at: timestamp, bundleID: bundleID)
        case .hotkey(let keys, _):
            if Self.pageChangingHotkeys.contains(keys) {
                clear()
            }
        case .open:
            clear()
        }
    }

    mutating func clear() {
        lastScrollDirection = nil
        lastScrollTimestamp = nil
        lastScrollBundleID = nil
    }

    func recentScrollDirection(
        at timestamp: Double = now(),
        bundleID: String? = nil,
        window: Double = InstantCommandState.defaultRepeatWindow
    ) -> String? {
        guard let dir = lastScrollDirection,
              let ts = lastScrollTimestamp else { return nil }
        let age = timestamp - ts
        guard age >= 0, age <= window else { return nil }
        guard let saved = lastScrollBundleID,
              let current = Self.normalizedBundleID(bundleID),
              saved == current else { return nil }
        return dir
    }

    private static let pageChangingHotkeys: Set<String> = [
        "cmd+[", "cmd+]", "cmd+r", "cmd+t", "ctrl+tab", "ctrl+shift+tab"
    ]

    private static func normalizedBundleID(_ raw: String?) -> String? {
        guard let clean = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !clean.isEmpty else { return nil }
        return clean
    }
}

/// Zero-model, context-aware 1ms local command matcher.
/// Fails closed on ASR disagreement, negations, questions, multi-step speech,
/// sensitive terms, or browser-only shortcuts outside known browsers.
enum InstantCommands {
    enum Action: Equatable {
        case scroll(direction: String, amount: Int)
        case hotkey(keys: String, label: String)
        case open(String, followUp: Bool)
    }

    struct Match: Equatable {
        let action: Action
        let label: String
        let requiresBrowser: Bool
        let isRepeatScroll: Bool

        var decision: Helium.Decision {
            switch action {
            case .scroll(let direction, let amount):
                return .scroll(direction: direction, amount: amount, x: nil, y: nil)
            case .hotkey(let keys, let label):
                return .hotkey(keys: keys, label: label)
            case .open(let target, let followUp):
                return .open(target, followUp: followUp)
            }
        }
    }

    private static let maxRawInputLength = 128
    private static let maxInputLength = 40
    private static let gentleScrollAmount = 2
    private static let defaultScrollAmount = 4
    private static let halfPageScrollAmount = 5
    private static let fullPageScrollAmount = 8

    // Strictly curated macOS browser bundle IDs:
    // Safari, Chrome, Edge, Arc, Brave, Firefox, Dia, Orion, Comet.
    private static let knownBrowserBundleIDs: Set<String> = [
        "com.apple.safari",
        "com.apple.safaritechnologypreview",
        "com.google.chrome",
        "com.google.chrome.beta",
        "com.google.chrome.dev",
        "com.google.chrome.canary",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.beta",
        "com.microsoft.edgemac.dev",
        "com.microsoft.edgemac.canary",
        "company.thebrowser.browser",
        "company.thebrowser.browser.beta",
        "com.brave.browser",
        "com.brave.browser.beta",
        "com.brave.browser.dev",
        "com.brave.browser.nightly",
        "org.mozilla.firefox",
        "org.mozilla.firefox.beta",
        "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly",
        "company.thebrowser.dia",
        "company.thebrowser.dia.beta",
        "com.kagi.kagimacos",
        "com.kagi.kagimacos.rc",
        "com.kagi.orion",
        "ai.perplexity.comet",
        "ai.perplexity.comet.beta",
        "ai.perplexity.comet.canary"
    ]

    static func isKnownBrowser(bundleID: String?) -> Bool {
        guard let clean = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !clean.isEmpty else { return false }
        return knownBrowserBundleIDs.contains(clean)
    }

    /// Matches a finalized utterance (and optional secondary ASR transcript) to a safe local command.
    /// When `alternative` is non-nil, both transcripts must resolve to the exact same `Match`.
    @MainActor
    static func match(
        _ words: String,
        alternative: String? = nil,
        bundleID: String? = nil,
        state: InstantCommandState = InstantCommandState(),
        at timestamp: Double = now(),
        repeatWindow: Double = InstantCommandState.defaultRepeatWindow
    ) -> Match? {
        guard let primary = matchSingle(
            words,
            bundleID: bundleID,
            state: state,
            at: timestamp,
            repeatWindow: repeatWindow
        ) else { return nil }

        if let alternative {
            guard let secondary = matchSingle(
                alternative,
                bundleID: bundleID,
                state: state,
                at: timestamp,
                repeatWindow: repeatWindow
            ), secondary == primary else { return nil }
        }
        return primary
    }

    @MainActor
    private static func matchSingle(
        _ raw: String,
        bundleID: String?,
        state: InstantCommandState,
        at timestamp: Double,
        repeatWindow: Double
    ) -> Match? {
        guard raw.count <= maxRawInputLength,
              raw.rangeOfCharacter(from: .newlines) == nil,
              raw.range(of: #"\p{Cf}"#, options: .regularExpression) == nil,
              !raw.contains("[unk]") else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxInputLength else { return nil }

        // Keep 100% non-conflicting with Session's ActionJournal undo phrases.
        guard !Session.isUndoPhrase(trimmed) else { return nil }

        // Reject questions, multi-step sentences, reported speech, and sensitive content.
        guard !isQuestionOrUncertain(trimmed),
              !isMultiStepOrBlocked(trimmed),
              SafetyGuard.riskReason(action: "click", detail: trimmed) == nil else {
            return nil
        }

        let phrase = normalize(trimmed)
        guard !phrase.isEmpty else { return nil }

        // Standalone app-level undo ("撤销", "撤回", etc.) is checked before Session.hasCorrection,
        // because Session.hasCorrection treats "撤销" itself as a correction keyword.
        if !hasNonUndoNegation(trimmed), undoPhrases.contains(phrase) {
            return safeHotkey("cmd+z", label: "撤销", requiresBrowser: false)
        }

        // All other commands require full correction/negation clearance.
        guard !Session.hasCorrection(trimmed), !hasNonUndoNegation(trimmed) else { return nil }

        if let scroll = matchScroll(phrase) {
            return scroll
        }
        if let repeatScroll = matchRepeatScroll(
            phrase,
            bundleID: bundleID,
            state: state,
            at: timestamp,
            repeatWindow: repeatWindow
        ) {
            return repeatScroll
        }
        if let zoom = matchZoom(phrase) {
            return zoom
        }
        if let universal = matchUniversalShortcut(phrase) {
            return universal
        }
        if let folder = matchInstantFolderOpen(phrase) {
            return folder
        }
        if isKnownBrowser(bundleID: bundleID), let browser = matchBrowserShortcut(phrase) {
            return browser
        }
        return nil
    }

    @MainActor
    private static func normalize(_ text: String) -> String {
        var value = Session.comparable(text)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip courtesy prefixes and suffixes only at utterance boundaries.
        value = value.replacingOccurrences(
            of: #"^(?:(?:请|麻烦你|麻烦|帮我|给我|帮忙|小助手|groudig)[,，、 ]*)+"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        value = value.replacingOccurrences(
            of: #"^(?:(?:please|hey groudig|groudig)[, ]+)+"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        value = value.replacingOccurrences(
            of: #"(?:[,，、 ]*(?:吧|谢谢你|谢谢))+$"#,
            with: "",
            options: .regularExpression
        )
        value = value.replacingOccurrences(
            of: #"(?:[, ]+(?:please|thank you|thanks))+$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        // Collapse ASR-inserted spaces between Chinese characters while preserving English spaces.
        value = value.replacingOccurrences(
            of: #"(?<=\p{Han}) +(?=\p{Han})"#,
            with: "",
            options: .regularExpression
        )
        value = value.replacingOccurrences(
            of: #"(?<=\p{Han}) +(?=\d)"#,
            with: "",
            options: .regularExpression
        )
        value = value.replacingOccurrences(
            of: #"(?<=\d) +(?=%)"#,
            with: "",
            options: .regularExpression
        )
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isQuestionOrUncertain(_ text: String) -> Bool {
        text.range(
            of: #"[？\?]|吗|呢|是不是|是否|能不能|可不可以|要不要|行不行|为什么|为何|怎么|怎样|什么|哪里|哪儿|哪个|也许|可能|\b(?:can|could|would|should|what|why|how|where|when|which|maybe)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func isMultiStepOrBlocked(_ text: String) -> Bool {
        text.range(
            of: #"然后|接着|随后|之后|最后|并且|顺便|同时|如果|假如|除非|或者|但是|不过|而是|除了|听说|他说|她说|他们说|别人说|刚才说|再点击|再点|再按|再输入|再填入|再键入|再打开|再关闭|再搜|再查|点击|点一下|点开|点按|轻点|双击|右击|右键|单击|选中|勾选|输入|填入|键入|拖动|拖拽|悬停|关闭|退出|发送|提交|保存|删除|清空|登录|安装|卸载|确认|允许|授权|\b(?:then|after|click|type|enter|drag|hover|close|quit|delete|send|submit|save|confirm|allow|login|install|if|unless|or|but)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func hasNonUndoNegation(_ text: String) -> Bool {
        text.range(
            of: #"不|别|取消|停止|改为|等一下|先等等|暂停|算了|无需|没必要|\b(?:no|not|don't|dont|never|stop|cancel|instead|wait|nope)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func safeHotkey(_ keys: String, label: String, requiresBrowser: Bool) -> Match? {
        guard SafetyGuard.riskReason(action: "hotkey", detail: keys) == nil else { return nil }
        return Match(
            action: .hotkey(keys: keys, label: label),
            label: label,
            requiresBrowser: requiresBrowser,
            isRepeatScroll: false
        )
    }

    private static func scrollMatch(direction: String, amount: Int, isRepeat: Bool) -> Match? {
        let dir = direction.lowercased()
        let dirLabel: String
        switch dir {
        case "up": dirLabel = "向上滚动"
        case "down": dirLabel = "向下滚动"
        case "left": dirLabel = "向左滚动"
        case "right": dirLabel = "向右滚动"
        default: return nil
        }
        let clamped = min(8, max(1, amount))
        return Match(
            action: .scroll(direction: dir, amount: clamped),
            label: isRepeat ? "继续" + dirLabel : dirLabel,
            requiresBrowser: false,
            isRepeatScroll: isRepeat
        )
    }

    // MARK: - Scroll

    private static let directionMap: [String: String] = [
        "上": "up", "下": "down", "左": "left", "右": "right"
    ]

    private static func matchScroll(_ phrase: String) -> Match? {
        if let zh = matchChineseScroll(phrase) { return zh }
        return matchEnglishScroll(phrase)
    }

    private static func matchChineseScroll(_ phrase: String) -> Match? {
        guard let regex = chineseScrollRegex else { return nil }
        let ns = phrase as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let m = regex.firstMatch(in: phrase, range: range), m.range == range else { return nil }

        let leadObj = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : ""
        let gentlePrefix = m.range(at: 2).location != NSNotFound && m.range(at: 2).length > 0
        let dirChar = ns.substring(with: m.range(at: 3))
        let verb = ns.substring(with: m.range(at: 4))
        let tail = m.range(at: 5).location != NSNotFound ? ns.substring(with: m.range(at: 5)) : ""

        guard let direction = directionMap[dirChar] else { return nil }
        // Restrict 翻/翻页 to vertical scrolling to avoid false positives on horizontal page controls.
        if (verb == "翻" || verb == "翻页"), direction != "up" && direction != "down" {
            return nil
        }

        let amount: Int
        switch tail {
        case "":
            if gentlePrefix {
                guard verb != "翻页" else { return nil }
                amount = gentleScrollAmount
            } else {
                amount = (verb == "翻页") ? fullPageScrollAmount : defaultScrollAmount
            }
        case "一点", "一点点", "一点儿", "一下", "少许":
            guard verb != "翻页" else { return nil }
            amount = gentleScrollAmount
        case "半页", "半屏":
            guard !gentlePrefix, verb != "翻页" else { return nil }
            amount = halfPageScrollAmount
        case "一页", "整页", "一屏":
            guard !gentlePrefix, verb != "翻页" else { return nil }
            amount = fullPageScrollAmount
        case "页面", "网页", "画面", "屏幕":
            guard leadObj.isEmpty, verb != "翻页" else { return nil }
            amount = gentlePrefix ? gentleScrollAmount : defaultScrollAmount
        default:
            return nil
        }

        return scrollMatch(direction: direction, amount: amount, isRepeat: false)
    }

    private static func matchEnglishScroll(_ phrase: String) -> Match? {
        if phrase == "page down" {
            return scrollMatch(direction: "down", amount: fullPageScrollAmount, isRepeat: false)
        }
        if phrase == "page up" {
            return scrollMatch(direction: "up", amount: fullPageScrollAmount, isRepeat: false)
        }
        let ns = phrase as NSString
        let range = NSRange(location: 0, length: ns.length)

        if let regex = englishScrollRegex,
           let m = regex.firstMatch(in: phrase, range: range), m.range == range {
            let direction = ns.substring(with: m.range(at: 1))
            let mod = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)) : ""
            let amount: Int
            switch mod {
            case "": amount = defaultScrollAmount
            case "a bit", "a little", "a little bit", "slightly": amount = gentleScrollAmount
            case "half page", "half a page": amount = halfPageScrollAmount
            case "a page", "one page", "full page": amount = fullPageScrollAmount
            default: return nil
            }
            return scrollMatch(direction: direction, amount: amount, isRepeat: false)
        }

        if let regex = englishGentlePrefixScrollRegex,
           let m = regex.firstMatch(in: phrase, range: range), m.range == range {
            let direction = ns.substring(with: m.range(at: 1))
            return scrollMatch(direction: direction, amount: gentleScrollAmount, isRepeat: false)
        }
        return nil
    }

    // MARK: - Repeat Scroll

    private static let repeatScrollGentlePhrases: Set<String> = [
        "再滚一下", "再滚一点", "再滚一点点", "再滚一点儿", "再滚动一下", "再滚动一点",
        "再滑一下", "再滑一点", "再滑一点点", "再滑动一下", "再滑动一点",
        "再翻一下", "再翻一点",
        "再来一下", "再来一点", "再来一点点",
        "继续滚", "继续滚动", "继续滑", "继续滑动",
        "多滚一点", "多滑一点",
        "again", "scroll again", "a little more", "a bit more",
        "scroll a little more", "scroll a bit more", "scroll more", "keep scrolling"
    ]

    private static let repeatScrollHalfPagePhrases: Set<String> = [
        "再滚半页", "再滑半页", "再翻半页", "再来半页",
        "half a page more", "scroll half a page more"
    ]

    private static let repeatScrollFullPagePhrases: Set<String> = [
        "再滚一页", "再滑一页", "再翻一页", "再翻页", "再来一页",
        "one more page", "scroll another page"
    ]

    private static func matchRepeatScroll(
        _ phrase: String,
        bundleID: String?,
        state: InstantCommandState,
        at timestamp: Double,
        repeatWindow: Double
    ) -> Match? {
        guard let lastDirection = state.recentScrollDirection(
            at: timestamp,
            bundleID: bundleID,
            window: repeatWindow
        ) else { return nil }

        if repeatScrollGentlePhrases.contains(phrase) {
            return scrollMatch(direction: lastDirection, amount: gentleScrollAmount, isRepeat: true)
        }
        if repeatScrollHalfPagePhrases.contains(phrase) {
            return scrollMatch(direction: lastDirection, amount: halfPageScrollAmount, isRepeat: true)
        }
        if repeatScrollFullPagePhrases.contains(phrase) {
            return scrollMatch(direction: lastDirection, amount: fullPageScrollAmount, isRepeat: true)
        }

        let ns = phrase as NSString
        let range = NSRange(location: 0, length: ns.length)

        if let regex = chineseDirectionalRepeatRegex,
           let m = regex.firstMatch(in: phrase, range: range), m.range == range {
            let prep = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : ""
            let dirChar = ns.substring(with: m.range(at: 2))
            let verb = m.range(at: 3).location != NSNotFound ? ns.substring(with: m.range(at: 3)) : ""
            let tail = m.range(at: 4).location != NSNotFound ? ns.substring(with: m.range(at: 4)) : ""
            guard !prep.isEmpty || !verb.isEmpty,
                  let direction = directionMap[dirChar] else { return nil }
            if verb == "翻", direction != "up" && direction != "down" { return nil }

            let amount: Int
            switch tail {
            case "", "一点", "一点点", "一点儿", "一下": amount = gentleScrollAmount
            case "半页", "半屏": amount = halfPageScrollAmount
            case "一页", "整页", "一屏": amount = fullPageScrollAmount
            default: return nil
            }
            return scrollMatch(direction: direction, amount: amount, isRepeat: true)
        }

        if let regex = englishDirectionalRepeatRegex,
           let m = regex.firstMatch(in: phrase, range: range), m.range == range {
            let dirRange = (1..<m.numberOfRanges).first { m.range(at: $0).location != NSNotFound }
            if let idx = dirRange {
                let direction = ns.substring(with: m.range(at: idx))
                return scrollMatch(direction: direction, amount: gentleScrollAmount, isRepeat: true)
            }
        }

        return nil
    }

    // MARK: - Zoom & Undo

    private static let undoPhrases: Set<String> = [
        "撤销", "撤销一下", "撤回", "撤回一下", "撤销编辑", "撤销打字", "撤销操作",
        "undo edit", "undo typing", "undo change", "command z", "cmd z"
    ]

    private static let zoomInPhrases: Set<String> = [
        "放大", "放大一点", "放大一点点", "放大一下", "放大页面", "放大网页", "放大视图",
        "放大窗口", "放大字体", "页面放大", "网页放大", "视图放大", "画面放大", "字放大一点",
        "zoom in", "zoom in a bit", "zoom in a little"
    ]

    private static let zoomOutPhrases: Set<String> = [
        "缩小", "缩小一点", "缩小一点点", "缩小一下", "缩小页面", "缩小网页", "缩小视图",
        "缩小窗口", "缩小字体", "页面缩小", "网页缩小", "视图缩小", "画面缩小", "字缩小一点",
        "zoom out", "zoom out a bit", "zoom out a little"
    ]

    private static let resetZoomPhrases: Set<String> = [
        "恢复默认大小", "恢复原始大小", "恢复原大小", "恢复默认缩放", "恢复缩放",
        "重置缩放", "重置大小", "默认大小", "原始大小", "实际大小", "恢复页面大小",
        "恢复100%", "恢复百分之百",
        "reset zoom", "actual size", "default size", "default zoom", "normal size"
    ]

    private static func matchZoom(_ phrase: String) -> Match? {
        if zoomInPhrases.contains(phrase) {
            return safeHotkey("cmd+=", label: "放大", requiresBrowser: false)
        }
        if zoomOutPhrases.contains(phrase) {
            return safeHotkey("cmd+-", label: "缩小", requiresBrowser: false)
        }
        if resetZoomPhrases.contains(phrase) {
            return safeHotkey("cmd+0", label: "恢复默认大小", requiresBrowser: false)
        }
        return nil
    }

    // MARK: - Universal Low-Risk Shortcuts & Safe Folder Open

    private static let findPhrases: Set<String> = [
        "查找", "查找一下", "打开查找", "打开查找框",
        "打开页面查找", "页面查找", "页内查找", "网页查找",
        "在页面中查找", "在网页中查找", "查找页面",
        "find", "find in page", "find on page", "open find", "page find"
    ]

    private static let copyPhrases: Set<String> = [
        "复制", "复制一下", "拷贝", "拷贝一下", "copy", "copy selection"
    ]

    private static let selectAllPhrases: Set<String> = [
        "全选", "全选一下", "select all"
    ]

    private static let safeInstantFolderNames: Set<String> = [
        "桌面", "桌面文件夹", "desktop", "desktop folder",
        "下载", "下载文件夹", "下载目录", "downloads", "downloads folder",
        "文稿", "文稿文件夹", "文档", "文档文件夹", "documents", "documents folder",
        "应用程序", "应用程序文件夹", "应用文件夹", "applications", "applications folder"
    ]

    private static func matchUniversalShortcut(_ phrase: String) -> Match? {
        if findPhrases.contains(phrase) {
            return safeHotkey("cmd+f", label: "页面查找", requiresBrowser: false)
        }
        if copyPhrases.contains(phrase) {
            return safeHotkey("cmd+c", label: "复制", requiresBrowser: false)
        }
        if selectAllPhrases.contains(phrase) {
            return safeHotkey("cmd+a", label: "全选", requiresBrowser: false)
        }
        return nil
    }

    private static func matchInstantFolderOpen(_ phrase: String) -> Match? {
        let folderName: String
        if phrase.hasPrefix("打开") {
            folderName = String(phrase.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if phrase.hasPrefix("open ") {
            folderName = String(phrase.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            return nil
        }

        guard !folderName.isEmpty,
              safeInstantFolderNames.contains(folderName),
              OpenTarget.safeFolderURL(for: folderName) != nil else {
            return nil
        }

        return Match(
            action: .open(folderName, followUp: false),
            label: "打开" + folderName,
            requiresBrowser: false,
            isRepeatScroll: false
        )
    }

    // MARK: - Browser-Only Shortcuts

    private static let browserBackPhrases: Set<String> = [
        "返回上一页", "回到上一页", "退回上一页", "返回上个页面", "回到上个页面",
        "后退", "后退一页", "向后退", "往回退", "页面后退", "网页后退", "浏览器后退",
        "go back", "back a page", "navigate back", "browser back"
    ]

    private static let browserForwardPhrases: Set<String> = [
        "前进下一页", "前进到下一页", "前进一页", "前进",
        "页面前进", "网页前进", "浏览器前进", "向前进",
        "go forward", "forward a page", "navigate forward", "browser forward"
    ]

    private static let browserReloadPhrases: Set<String> = [
        "刷新", "刷新一下", "刷新页面", "刷新网页", "刷新当前页面", "刷新当前网页",
        "刷新标签页", "重新加载", "重新加载页面", "重新加载网页",
        "refresh", "refresh page", "reload", "reload page", "reload tab"
    ]

    private static let browserNewTabPhrases: Set<String> = [
        "新建标签页", "新建标签", "新建一个标签页", "新标签页", "打开新标签页",
        "开新标签页", "开个新标签页", "开一个新标签页", "新建网页标签",
        "new tab", "open new tab", "open a new tab"
    ]

    private static let browserNextTabPhrases: Set<String> = [
        "下一个标签页", "下一个标签", "下个标签页", "下个标签",
        "切换下一个标签页", "切换到下一个标签页", "切到下一个标签页",
        "切换下个标签页", "切换到下个标签页", "切到下个标签页",
        "切换下一个标签", "切换到下一个标签", "切到下一个标签", "切到下个标签",
        "后一个标签页", "切换到后一个标签页",
        "next tab", "switch to next tab", "go to next tab"
    ]

    private static let browserPrevTabPhrases: Set<String> = [
        "上一个标签页", "上一个标签", "上个标签页", "上个标签",
        "切换上一个标签页", "切换到上一个标签页", "切到上一个标签页",
        "切换上个标签页", "切换到上个标签页", "切到上个标签页",
        "切换上一个标签", "切换到上一个标签", "切到上一个标签", "切到上个标签",
        "前一个标签页", "切换到前一个标签页",
        "previous tab", "prev tab", "switch to previous tab", "go to previous tab"
    ]

    private static func matchBrowserShortcut(_ phrase: String) -> Match? {
        if browserBackPhrases.contains(phrase) {
            return safeHotkey("cmd+[", label: "返回上一页", requiresBrowser: true)
        }
        if browserForwardPhrases.contains(phrase) {
            return safeHotkey("cmd+]", label: "前进下一页", requiresBrowser: true)
        }
        if browserReloadPhrases.contains(phrase) {
            return safeHotkey("cmd+r", label: "刷新页面", requiresBrowser: true)
        }
        if browserNewTabPhrases.contains(phrase) {
            return safeHotkey("cmd+t", label: "新建标签页", requiresBrowser: true)
        }
        if browserNextTabPhrases.contains(phrase) {
            return safeHotkey("ctrl+tab", label: "下一个标签页", requiresBrowser: true)
        }
        if browserPrevTabPhrases.contains(phrase) {
            return safeHotkey("ctrl+shift+tab", label: "上一个标签页", requiresBrowser: true)
        }
        return nil
    }

    // MARK: - Compiled Regexes

    private static let chineseScrollRegex = try? NSRegularExpression(
        pattern: #"^(页面|网页|画面|屏幕)?(稍微)?(?:向|往|朝)?([上下左右])(滚动|滚|滑动|滑|翻页|翻)(一点点|一点儿|一点|一下|少许|半页|半屏|一页|整页|一屏|页面|网页|画面|屏幕)?$"#
    )

    private static let englishScrollRegex = try? NSRegularExpression(
        pattern: #"^scroll (up|down|left|right)(?: (a little bit|a bit|a little|slightly|half a page|half page|a page|one page|full page))?$"#
    )

    private static let englishGentlePrefixScrollRegex = try? NSRegularExpression(
        pattern: #"^scroll (?:a little bit|a bit|a little|slightly) (up|down|left|right)$"#
    )

    private static let chineseDirectionalRepeatRegex = try? NSRegularExpression(
        pattern: #"^再(向|往|朝)?([上下左右])(滚动|滚|滑动|滑|翻)?(一点点|一点儿|一点|一下|半页|半屏|一页|整页|一屏)?$"#
    )

    private static let englishDirectionalRepeatRegex = try? NSRegularExpression(
        pattern: #"^(?:scroll (up|down|left|right) (?:again|a little more|a bit more|more)|(up|down|left|right) (?:a little more|a bit more)|(?:a little more|a bit more) (up|down|left|right))$"#
    )
}
