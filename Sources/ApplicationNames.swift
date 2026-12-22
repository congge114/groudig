import AppKit

struct RunningAppInfo: Equatable, Sendable {
    let bundleID: String?
    let localizedName: String?
    let executableName: String?
    let bundleURL: URL?
}

struct AppBundleEntry: Equatable, Sendable {
    let url: URL
    let bundleID: String?
    let identityNames: Set<String>
    let localizedNames: Set<String>
}

enum ApplicationNames {
    static let aliases: [String: [String]] = [
        "系统设置": ["System Settings", "系统设置"], "设置": ["System Settings", "系统设置"],
        "备忘录": ["Notes", "备忘录"], "计算器": ["Calculator", "计算器"],
        "日历": ["Calendar", "日历"], "时钟": ["Clock", "时钟"],
        "地图": ["Maps", "地图"], "文本编辑": ["TextEdit", "文本编辑"],
        "提醒事项": ["Reminders", "提醒事项"], "浏览器": ["Safari", "Safari浏览器"],
        "safari浏览器": ["Safari", "Safari浏览器"], "访达": ["Finder", "访达"],
        "终端": ["Terminal", "终端"], "邮件": ["Mail", "邮件"],
        "信息": ["Messages", "信息"], "音乐": ["Music", "音乐"],
        "照片": ["Photos", "照片"], "微信": ["WeChat", "微信"],
        "chrome": ["Google Chrome", "Chrome"], "预览": ["Preview", "预览"],
        "vscode": ["Visual Studio Code"], "vs code": ["Visual Studio Code"]
    ]

    private static func uniqueURL(_ urls: [URL]) -> URL? {
        guard let first = urls.first else { return nil }
        let path = first.standardizedFileURL.path
        return urls.dropFirst().allSatisfy { $0.standardizedFileURL.path == path } ? first : nil
    }

    static func resolve(_ rawQuery: String, running: [RunningAppInfo], catalog: [AppBundleEntry]) -> URL? {
        let name = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\") else { return nil }
        var seen = Set<String>()
        for candidate in [name] + (aliases[name] ?? []) {
            let query = candidate.lowercased()
            guard seen.insert(query).inserted else { continue }
            for key in [\RunningAppInfo.bundleID, \RunningAppInfo.localizedName, \RunningAppInfo.executableName] {
                let matches = running.filter { $0[keyPath: key]?.lowercased() == query }
                if !matches.isEmpty { return uniqueURL(matches.compactMap(\.bundleURL)) }
            }
            for key in [\AppBundleEntry.identityNames, \AppBundleEntry.localizedNames] {
                let matches = catalog.filter { entry in
                    entry[keyPath: key].contains { $0.lowercased() == query }
                }
                if !matches.isEmpty { return uniqueURL(matches.map(\.url)) }
            }
        }
        return nil
    }

    static func loadBundleEntry(at url: URL) -> AppBundleEntry? {
        guard let bundle = Bundle(url: url) else { return nil }
        func names(_ info: [String: Any]) -> [String] {
            ["CFBundleDisplayName", "CFBundleName"].compactMap { key in
                guard let value = info[key] as? String, !value.isEmpty else { return nil }
                return value.lowercased()
            }
        }
        var identity = Set(names(bundle.infoDictionary ?? [:]))
        identity.insert(url.deletingPathExtension().lastPathComponent.lowercased())
        if let id = bundle.bundleIdentifier { identity.insert(id.lowercased()) }
        var localized = Set<String>()
        if let root = bundle.resourceURL,
           let folders = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            for folder in folders where folder.pathExtension == "lproj" {
                let file = folder.appendingPathComponent("InfoPlist.strings")
                guard let data = try? Data(contentsOf: file),
                      let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
                else { continue }
                localized.formUnion(names(info))
            }
        }
        return AppBundleEntry(url: url, bundleID: bundle.bundleIdentifier,
                              identityNames: identity, localizedNames: localized)
    }

    private static let lock = NSLock()
    private static var cache: (expires: TimeInterval, entries: [AppBundleEntry], names: [String])?

    private static func installed() -> (expires: TimeInterval, entries: [AppBundleEntry], names: [String]) {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        if let cache, now < cache.expires { return cache }
        let manager = FileManager.default
        var urls = [URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")]
        for path in ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                     NSHomeDirectory() + "/Applications"] {
            let root = URL(fileURLWithPath: path)
            if let files = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                urls.append(contentsOf: files.filter { $0.pathExtension.lowercased() == "app" })
            }
        }
        let entries = urls.compactMap(loadBundleEntry(at:))
        var names = Set<String>()
        for entry in entries {
            names.formUnion(entry.identityNames)
            names.formUnion(entry.localizedNames)
        }
        let result = (now + 60, entries, names.sorted())
        cache = result
        return result
    }

    static func knownDisplayNames() -> [String] {
        installed().names
    }

    static func resolveInstalled(_ rawQuery: String) -> URL? {
        let running = NSWorkspace.shared.runningApplications.map {
            RunningAppInfo(bundleID: $0.bundleIdentifier, localizedName: $0.localizedName,
                           executableName: $0.executableURL?.lastPathComponent, bundleURL: $0.bundleURL)
        }
        return resolve(rawQuery, running: running, catalog: installed().entries)
    }
}
