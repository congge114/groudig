import AppKit
import ApplicationServices
import Combine
import Foundation

// MARK: - 1. PrivacyShield

/// Pre-capture privacy shield that blocks screenshots/inspection of password managers,
/// sensitive security apps, sensitive window titles, and user-blocked apps.
@MainActor
final class PrivacyShield: ObservableObject {
    static let shared = PrivacyShield()

    nonisolated static let enabledDefaultsKey = "GroudigPrivacyShieldEnabled"
    nonisolated static let blockedAppsDefaultsKey = "GroudigPrivacyBlockedApps"
    nonisolated static let defaultTemporaryAllowDuration: TimeInterval = 60
    nonisolated static let maxTemporaryAllowDuration: TimeInterval = 600

    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.enabledDefaultsKey)
        }
    }

    @Published var customBlockedApps: [String] {
        didSet {
            let normalized = Self.normalizeCustomApps(customBlockedApps)
            if normalized != customBlockedApps {
                customBlockedApps = normalized
                return
            }
            UserDefaults.standard.set(normalized, forKey: Self.blockedAppsDefaultsKey)
        }
    }

    /// Maps lowercased bundle identifier -> monotonic uptime deadline (`now()`).
    private var temporaryAllowUntil: [String: Double] = [:]

    private static let sensitiveBundlePrefixes: [String] = [
        "com.1password.",
        "com.agilebits.onepassword",
        "com.bitwarden.",
        "org.keepassxc.",
        "com.lastpass.",
        "com.dashlane.",
        "com.authy.",
        "com.twilio.authy"
    ]

    private static let sensitiveExactBundleIDs: Set<String> = [
        "com.1password",
        "com.1password.1password",
        "com.apple.keychainaccess",
        "com.apple.passwords",
        "com.apple.securityagent",
        "com.apple.coreauthui",
        "com.apple.loginwindow",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.lastpass.lastpass",
        "com.dashlane.dashlanephonefinal",
        "com.dashlane.dashlane",
        "com.authy.authy-mac"
    ]

    private static let sensitiveAppNamesExact: Set<String> = [
        "1password",
        "bitwarden",
        "keepassxc",
        "keychain access",
        "钥匙串访问",
        "passwords",
        "密码",
        "securityagent",
        "coreauthui",
        "loginwindow",
        "lastpass",
        "dashlane",
        "authy",
        "twilio authy"
    ]

    private static let sensitiveAppNameSubstrings: [String] = [
        "1password",
        "bitwarden",
        "keepassxc",
        "keychain access",
        "钥匙串访问",
        "lastpass",
        "dashlane",
        "authy"
    ]

    private static let sensitiveWindowKeywords: [String] = [
        "银行",
        "网银",
        "支付宝",
        "微信支付",
        "付款",
        "收银台",
        "密码",
        "登录",
        "无痕",
        "隐私浏览",
        "Private Browsing",
        "Incognito",
        "InPrivate",
        "Checkout",
        "Payment",
        "Keychain"
    ]

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.enabledDefaultsKey) == nil {
            self.enabled = true
        } else {
            self.enabled = defaults.bool(forKey: Self.enabledDefaultsKey)
        }
        let storedApps = defaults.stringArray(forKey: Self.blockedAppsDefaultsKey) ?? []
        self.customBlockedApps = Self.normalizeCustomApps(storedApps)
    }

    /// Temporarily allows a specific app (by bundle ID) for `duration` seconds (default 60s, capped at 600s).
    func allowTemporarily(bundleID: String, duration: TimeInterval = defaultTemporaryAllowDuration) {
        let key = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty, duration.isFinite, duration > 0 else { return }
        let clampedDuration = min(duration, Self.maxTemporaryAllowDuration)
        pruneExpiredTemporaryAllows()
        temporaryAllowUntil[key] = now() + clampedDuration
    }

    /// Returns whether `bundleID` currently has an active temporary allowlist exemption.
    func isTemporarilyAllowed(bundleID: String?) -> Bool {
        guard let raw = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return false
        }
        pruneExpiredTemporaryAllows()
        guard let deadline = temporaryAllowUntil[raw] else { return false }
        return now() < deadline
    }

    /// Revokes a single bundle ID's temporary allowlist entry, or all entries when nil.
    func revokeTemporaryAllow(bundleID: String? = nil) {
        guard let bundleID else {
            temporaryAllowUntil.removeAll()
            return
        }
        let key = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        temporaryAllowUntil.removeValue(forKey: key)
    }

    func addCustomBlockedApp(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !customBlockedApps.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            customBlockedApps.append(trimmed)
        }
    }

    func removeCustomBlockedApp(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        customBlockedApps.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    /// Checks whether capturing the target application / window should be blocked.
    /// Returns `nil` if capture is permitted, or a plain Chinese explanation if blocked.
    func blockReason(app: NSRunningApplication?, windowTitle: String) -> String? {
        blockReason(
            appName: app?.localizedName,
            bundleID: app?.bundleIdentifier,
            windowTitle: windowTitle
        )
    }

    /// String-based privacy check reusing built-in sensitive bundle IDs, app names, custom blocked items,
    /// and window title keywords (works even when the target app is not currently running).
    func blockReason(appName: String?, bundleID: String?, windowTitle: String) -> String? {
        guard enabled else { return nil }

        let rawBundleID = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowerBundleID = rawBundleID.lowercased()
        let rawAppName = appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowerAppName = rawAppName.lowercased()
        let displayApp = rawAppName.isEmpty ? rawBundleID : rawAppName
        let trimmedTitle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerTitle = trimmedTitle.lowercased()

        // Sensitive window title keywords remain enforced even during a temporary bundle allow.
        if !lowerTitle.isEmpty {
            for keyword in Self.sensitiveWindowKeywords {
                if lowerTitle.contains(keyword.lowercased()) {
                    return "隐私保护已拦截：窗口标题包含敏感内容（\(keyword)）"
                }
            }
        }

        // User-customizable blocked title keywords remain enforced even during a temporary bundle allow.
        if !lowerTitle.isEmpty {
            for custom in customBlockedApps {
                let needle = custom.lowercased()
                if lowerTitle.contains(needle) {
                    return "隐私保护已拦截：已命中自定义屏蔽项（\(custom)）"
                }
            }
        }

        let temporarilyAllowed = !lowerBundleID.isEmpty && isTemporarilyAllowed(bundleID: lowerBundleID)
        if temporarilyAllowed {
            return nil
        }

        // 1. Built-in password manager / security app bundle IDs
        if !lowerBundleID.isEmpty {
            if Self.sensitiveExactBundleIDs.contains(lowerBundleID)
                || Self.sensitiveBundlePrefixes.contains(where: { lowerBundleID.hasPrefix($0) })
            {
                return "隐私保护已拦截：敏感安全应用（\(displayApp)）不允许截屏"
            }
        }

        // 2. Built-in password manager / security app localized names
        if !lowerAppName.isEmpty {
            if Self.sensitiveAppNamesExact.contains(lowerAppName)
                || Self.sensitiveAppNameSubstrings.contains(where: { lowerAppName.contains($0) })
            {
                return "隐私保护已拦截：敏感安全应用（\(displayApp)）不允许截屏"
            }
        }

        // 3. User-customizable blocked apps (by app name or bundle ID)
        for custom in customBlockedApps {
            let needle = custom.lowercased()
            if (!lowerAppName.isEmpty && lowerAppName.contains(needle))
                || (!lowerBundleID.isEmpty && lowerBundleID.contains(needle))
            {
                return "隐私保护已拦截：已命中自定义屏蔽项（\(custom)）"
            }
        }

        return nil
    }

    private func pruneExpiredTemporaryAllows() {
        let current = now()
        temporaryAllowUntil = temporaryAllowUntil.filter { $0.value > current }
    }

    private static func normalizeCustomApps(_ names: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in names {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }
}

// MARK: - 2. ActionJournal

enum UndoKind: Equatable, Hashable, Sendable {
    case hotkey(String)
    case backNavigation
    case closeTab
    case none

    var isUndoable: Bool {
        self != .none
    }

    /// Suggested macOS shortcut combo to execute this undo hint, if applicable.
    var suggestedHotkey: String? {
        switch self {
        case .hotkey(let combo):
            let trimmed = combo.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .backNavigation:
            return "cmd+["
        case .closeTab:
            return "cmd+w"
        case .none:
            return nil
        }
    }

    var shortLabel: String {
        switch self {
        case .hotkey(let combo):
            if combo.lowercased().replacingOccurrences(of: " ", with: "") == "cmd+z" {
                return "⌘Z 撤销"
            }
            return "快捷键 \(combo)"
        case .backNavigation:
            return "返回上一页"
        case .closeTab:
            return "关闭标签页"
        case .none:
            return "不可自动撤销"
        }
    }
}

struct ActionRecord: Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let appName: String
    let bundleID: String
    let actionType: String
    let summary: String
    let undoHint: UndoKind

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        appName: String,
        bundleID: String = "",
        actionType: String,
        summary: String,
        undoHint: UndoKind = .none
    ) {
        self.id = id
        self.timestamp = timestamp
        self.appName = appName
        self.bundleID = bundleID
        self.actionType = actionType
        self.summary = summary
        self.undoHint = undoHint
    }
}

/// Rolling journal of recently executed desktop actions (latest 30 entries) with undo tracking.
@MainActor
final class ActionJournal: ObservableObject {
    static let shared = ActionJournal()
    static let maxRecords = 30

    @Published private(set) var records: [ActionRecord] = []

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private init() {}

    @discardableResult
    func record(
        appName: String,
        bundleID: String? = nil,
        actionType: String,
        summary: String,
        undoHint: UndoKind = .none
    ) -> ActionRecord {
        let entry = ActionRecord(
            appName: appName.trimmingCharacters(in: .whitespacesAndNewlines),
            bundleID: (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            actionType: actionType.trimmingCharacters(in: .whitespacesAndNewlines),
            summary: summary.trimmingCharacters(in: .whitespacesAndNewlines),
            undoHint: undoHint
        )
        records.append(entry)
        if records.count > Self.maxRecords {
            records.removeFirst(records.count - Self.maxRecords)
        }
        return entry
    }

    var canUndoLast: Bool {
        records.last?.undoHint.isUndoable ?? false
    }

    func describeLastUndo() -> String? {
        guard let last = records.last, last.undoHint.isUndoable else { return nil }
        let appPart = last.appName.isEmpty ? "" : "\(last.appName) · "
        switch last.undoHint {
        case .hotkey(let combo):
            let norm = combo.lowercased().replacingOccurrences(of: " ", with: "")
            let keyText = norm == "cmd+z" ? "⌘Z" : combo
            return "撤销上一步：\(appPart)\(last.summary)（\(keyText)）"
        case .backNavigation:
            return "返回上一页：撤销「\(appPart)\(last.summary)」"
        case .closeTab:
            return "关闭标签页：撤销「\(appPart)\(last.summary)」"
        case .none:
            return nil
        }
    }

    @discardableResult
    func popLastUndo() -> ActionRecord? {
        guard let last = records.last, last.undoHint.isUndoable else { return nil }
        records.removeLast()
        return last
    }

    func recentSummary(limit: Int = 5) -> [String] {
        guard limit > 0, !records.isEmpty else { return [] }
        return records.suffix(limit).map { entry in
            let time = Self.timeFormatter.string(from: entry.timestamp)
            let appPrefix = entry.appName.isEmpty ? "" : "\(entry.appName) · "
            let typePrefix = entry.actionType.isEmpty ? "" : "[\(entry.actionType)] "
            return "[\(time)] \(appPrefix)\(typePrefix)\(entry.summary)"
        }
    }

    func clear() {
        records.removeAll()
    }
}

// MARK: - 3. MemoryStore & DesktopContextBridge

struct MemoryItem: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var key: String
    var value: String
    var updatedAt: Date

    init(id: UUID = UUID(), key: String, value: String, updatedAt: Date = Date()) {
        self.id = id
        self.key = key
        self.value = value
        self.updatedAt = updatedAt
    }
}

/// Lightweight JSON-backed preference & fact store (`~/Library/Application Support/Groudig/memory.json`).
@MainActor
final class MemoryStore: ObservableObject {
    static let shared = MemoryStore()
    static let maxEntries = 40
    static let maxKeyLength = 60
    static let maxValueLength = 160
    static let maxPromptContextLength = 600

    @Published private(set) var items: [MemoryItem] = []

    let storageURL: URL

    private static let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return enc
    }()

    private static let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }()

    init(storageURL: URL? = nil) {
        self.storageURL = storageURL ?? Self.defaultStorageURL()
        self.items = Self.loadFromDisk(at: self.storageURL)
    }

    func remember(key: String, value: String) {
        let cleanKey = Self.cleanEntryText(key, maxLength: Self.maxKeyLength)
        let cleanValue = Self.cleanEntryText(value, maxLength: Self.maxValueLength)
        guard !cleanKey.isEmpty, !cleanValue.isEmpty else { return }

        let nowDate = Date()
        if let index = items.firstIndex(where: { $0.key.caseInsensitiveCompare(cleanKey) == .orderedSame }) {
            var existing = items.remove(at: index)
            existing.key = cleanKey
            existing.value = cleanValue
            existing.updatedAt = nowDate
            items.insert(existing, at: 0)
        } else {
            let newItem = MemoryItem(key: cleanKey, value: cleanValue, updatedAt: nowDate)
            items.insert(newItem, at: 0)
        }

        if items.count > Self.maxEntries {
            items.sort { $0.updatedAt > $1.updatedAt }
            items = Array(items.prefix(Self.maxEntries))
        }
        saveToDisk()
    }

    @discardableResult
    func forget(matching query: String) -> Int {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return 0 }

        let before = items.count
        items.removeAll { item in
            let keyLower = item.key.lowercased()
            let valLower = item.value.lowercased()
            let combined = "\(keyLower)=\(valLower)"
            return keyLower.contains(needle) || valLower.contains(needle) || combined.contains(needle)
        }
        let removed = before - items.count
        if removed > 0 {
            saveToDisk()
        }
        return removed
    }

    func clearAll() {
        guard !items.isEmpty else { return }
        items.removeAll()
        saveToDisk()
    }

    /// Returns a compact single-line summary of stored memories for Helium context, or `nil` if empty.
    func promptContext() -> String? {
        guard !items.isEmpty else { return nil }
        let sorted = items.sorted { $0.updatedAt > $1.updatedAt }
        let prefix = "用户记忆: "
        var parts: [String] = []
        var totalLength = prefix.count

        for item in sorted {
            let segment = "\(item.key)=\(item.value)"
            let separatorLength = parts.isEmpty ? 0 : 2
            if totalLength + separatorLength + segment.count > Self.maxPromptContextLength {
                if parts.isEmpty {
                    let remaining = max(16, Self.maxPromptContextLength - prefix.count - 1)
                    parts.append(String(segment.prefix(remaining)) + "…")
                } else {
                    parts.append("…")
                }
                break
            }
            parts.append(segment)
            totalLength += separatorLength + segment.count
        }

        guard !parts.isEmpty else { return nil }
        return prefix + parts.joined(separator: "; ")
    }

    private static func defaultStorageURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("Groudig", isDirectory: true)
            .appendingPathComponent("memory.json", isDirectory: false)
    }

    private static func loadFromDisk(at url: URL) -> [MemoryItem] {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return [] }
        guard let decoded = try? decoder.decode([MemoryItem].self, from: data) else { return [] }
        return Array(decoded.sorted { $0.updatedAt > $1.updatedAt }.prefix(maxEntries))
    }

    private func saveToDisk() {
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? Self.encoder.encode(items) {
            try? data.write(to: storageURL, options: [.atomic])
        }
    }

    private static func cleanEntryText(_ raw: String, maxLength: Int) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if singleLine.count <= maxLength {
            return singleLine
        }
        return String(singleLine.prefix(max(1, maxLength - 1))) + "…"
    }
}

/// Read-only desktop context bridge. Invoked ONLY when the user's utterance explicitly
/// references the clipboard or selected Finder files.
enum DesktopContextBridge {
    private static let clipboardTriggers: [String] = [
        "我复制的",
        "刚复制的",
        "刚刚复制",
        "复制的内容",
        "复制的文字",
        "复制的文本",
        "复制的链接",
        "复制的那",
        "剪贴板",
        "剪切板",
        "粘贴板",
        "clipboard",
        "what i copied"
    ]

    private static let selectionTriggers: [String] = [
        "选中的文件",
        "选中的文件夹",
        "选中的图片",
        "选中的内容",
        "选中的那",
        "所选文件",
        "这个文件",
        "这些文件",
        "这个文件夹",
        "访达选中",
        "selected file",
        "selected files",
        "this file",
        "these files"
    ]

    private static let finderQueue = DispatchQueue(label: "groudig.context.finder", qos: .userInitiated)

    private struct RedactionRule {
        let regex: NSRegularExpression
        let replacement: String
    }

    private static let redactionRules: [RedactionRule] = {
        let specs: [(String, String, NSRegularExpression.Options)] = [
            // PEM private keys
            (#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#, "[已脱敏:私钥]", []),
            // Common API keys & tokens (OpenAI, Anthropic, Stripe, GitHub, Google, AWS, Slack, HF, Groq, xAI)
            (#"\b(?:sk-(?:proj-|ant-|live-|test-)?[A-Za-z0-9_\-]{16,}|(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AIza[0-9A-Za-z_\-]{30,}|(?:AKIA|ASIA)[0-9A-Z]{16}|xox[baprs]-[0-9A-Za-z\-]{10,}|(?:hf_|gsk_|xai-)[A-Za-z0-9_\-]{16,})\b"#, "[已脱敏:密钥]", []),
            // JWTs
            (#"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\b"#, "[已脱敏:JWT]", []),
            // Bearer authorization tokens
            (#"\b(Bearer)\s+[A-Za-z0-9\-._~+/]{12,}=*"#, "$1 [已脱敏:令牌]", [.caseInsensitive]),
            // Key-value secrets in English
            (#"\b(api[_-]?key|access[_-]?token|refresh[_-]?token|auth[_-]?token|client[_-]?secret|secret[_-]?key|private[_-]?key|password|passwd|pwd)(\s*[:=]\s*)["']?[^\s"',;]{6,}["']?"#, "$1$2[已脱敏]", [.caseInsensitive]),
            // Key-value secrets in Chinese
            (#"(密码|口令|密钥|秘钥|授权码)(\s*[:：=]\s*)[^\s，,。;；]{4,}"#, "$1$2[已脱敏]", []),
            // Credit/bank card-like digit runs (13-19 digits, optionally grouped by space or hyphen)
            (#"(?<!\d)(?:\d{4}[ -]){3}\d{1,4}(?:[ -]\d{1,3})?(?!\d)"#, "[已脱敏:卡号]", []),
            (#"(?<!\d)\d{4}[ -]\d{6}[ -]\d{5}(?!\d)"#, "[已脱敏:卡号]", []),
            (#"(?<!\d)\d{13,19}(?!\d)"#, "[已脱敏:长数字串]", []),
            // 18-char Chinese ID number ending with X
            (#"(?<!\d)[1-9]\d{16}[Xx](?!\d)"#, "[已脱敏:证件号]", [])
        ]
        return specs.compactMap { pattern, replacement, options in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
            return RedactionRule(regex: regex, replacement: replacement)
        }
    }()

    /// Returns a redacted, whitespace-normalized preview of the current clipboard text.
    static func clipboardPreview(maxChars: Int = 360) -> String? {
        guard maxChars > 0 else { return nil }
        let pb = NSPasteboard.general
        var rawText = pb.string(forType: .string)

        if (rawText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty
        {
            rawText = urls.prefix(5).map { "\($0.lastPathComponent) (\($0.path))" }.joined(separator: "; ")
        }

        guard let text = rawText else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let redacted = redactSecrets(trimmed)
        let compact = redacted
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        guard !compact.isEmpty else { return nil }
        if compact.count <= maxChars {
            return compact
        }
        return String(compact.prefix(max(1, maxChars - 1))) + "…"
    }

    /// Reads the currently selected Finder items as `"basename (/full/path)"` strings.
    /// Non-blocking with a short timeout and safe empty-array fallback.
    static func finderSelectionPaths(maxCount: Int = 5) -> [String] {
        guard maxCount > 0 else { return [] }
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").isEmpty else {
            return []
        }
        // Fast-exit when Automation permission for Finder is explicitly denied.
        if automationStatusForFinder() == OSStatus(errAEEventNotPermitted) {
            return []
        }

        let capped = min(maxCount, 20)
        let source = """
        tell application "Finder"
            set sel to selection
            set outList to {}
            set lim to \(capped)
            repeat with i from 1 to (count of sel)
                if i > lim then exit repeat
                try
                    set end of outList to POSIX path of (item i of sel as alias)
                end try
            end repeat
            set AppleScript's text item delimiters to linefeed
            return outList as text
        end tell
        """

        final class ResultBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: [String] = []
            func set(_ items: [String]) {
                lock.lock()
                value = items
                lock.unlock()
            }
            func get() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }

        let box = ResultBox()
        let semaphore = DispatchSemaphore(value: 0)

        finderQueue.async {
            defer { semaphore.signal() }
            guard let script = NSAppleScript(source: source) else { return }
            var errorInfo: NSDictionary?
            let descriptor = script.executeAndReturnError(&errorInfo)
            guard errorInfo == nil, let raw = descriptor.stringValue, !raw.isEmpty else { return }

            let formatted: [String] = raw
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .prefix(capped)
                .map { rawPath in
                    let url = URL(fileURLWithPath: rawPath).standardizedFileURL
                    let cleanPath = url.path
                    let base = url.lastPathComponent
                    return base.isEmpty ? cleanPath : "\(base) (\(cleanPath))"
                }
            box.set(formatted)
        }

        let waitResult = semaphore.wait(timeout: .now() + .milliseconds(450))
        guard waitResult == .success else { return [] }
        return box.get()
    }

    /// Returns a contextual snippet ONLY when the user's utterance explicitly mentions
    /// the clipboard or selected files; otherwise returns `nil` without touching desktop state.
    static func contextualSnippet(forUtterance utterance: String) -> String? {
        let lower = utterance.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }

        let wantsClipboard = clipboardTriggers.contains { lower.contains($0) }
        let wantsSelection = selectionTriggers.contains { lower.contains($0) }
        guard wantsClipboard || wantsSelection else { return nil }

        var parts: [String] = []
        if wantsClipboard, let clip = clipboardPreview() {
            parts.append("剪贴板预览: \(clip)")
        }
        if wantsSelection {
            let files = finderSelectionPaths()
            if !files.isEmpty {
                parts.append("访达选中文件: \(files.joined(separator: "; "))")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " | ")
    }

    static func redactSecrets(_ text: String) -> String {
        var result = text
        for rule in redactionRules {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = rule.regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: rule.replacement)
        }
        return result
    }

    private static func automationStatusForFinder() -> OSStatus {
        let targetDesc = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
        guard let aeDesc = targetDesc.aeDesc else { return OSStatus(paramErr) }
        return AEDeterminePermissionToAutomateTarget(
            aeDesc,
            AEEventClass(typeWildCard),
            AEEventID(typeWildCard),
            false
        )
    }
}
