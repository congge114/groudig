import AppKit
import Foundation

enum UpdateCheck {
    struct Version: Comparable, Equatable, Sendable, CustomStringConvertible {
        let major: Int
        let minor: Int
        let patch: Int

        init(major: Int, minor: Int, patch: Int) {
            self.major = major
            self.minor = minor
            self.patch = patch
        }

        init?(_ raw: String) {
            var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.first == "v" || trimmed.first == "V" {
                trimmed.removeFirst()
            }
            let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3 else { return nil }

            var values: [Int] = []
            values.reserveCapacity(3)
            for part in parts {
                guard !part.isEmpty,
                      part.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }),
                      let number = Int(part),
                      number >= 0 else {
                    return nil
                }
                values.append(number)
            }
            self.major = values[0]
            self.minor = values[1]
            self.patch = values[2]
        }

        var description: String {
            "\(major).\(minor).\(patch)"
        }

        static func < (lhs: Version, rhs: Version) -> Bool {
            (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
        }
    }

    struct ReleaseInfo: Equatable, Sendable {
        let version: Version
        let tagName: String
        let title: String
        let notes: String
        let releaseURL: URL
        let publishedAt: String?
    }

    static let repoAPIURL = URL(string: "https://api.github.com/repos/congge114/groudig/releases/latest")!
    static let allowedReleasePrefix = "https://github.com/congge114/groudig/releases/"
    static let maxNotesLength = 1000

    private struct GitHubReleasePayload: Decodable {
        let tagName: String?
        let name: String?
        let body: String?
        let htmlURL: String?
        let draft: Bool?
        let prerelease: Bool?
        let publishedAt: String?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case body
            case htmlURL = "html_url"
            case draft
            case prerelease
            case publishedAt = "published_at"
        }
    }

    static func isTrustedReleaseURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com",
              url.user == nil,
              url.password == nil,
              !url.pathComponents.contains(".."),
              url.absoluteString.hasPrefix(allowedReleasePrefix) else {
            return false
        }
        return true
    }

    static func parseGitHubReleaseJSON(_ data: Data) -> ReleaseInfo? {
        guard let payload = try? JSONDecoder().decode(GitHubReleasePayload.self, from: data) else {
            return nil
        }
        if payload.draft == true || payload.prerelease == true {
            return nil
        }
        guard let rawTag = payload.tagName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawTag.isEmpty,
              let version = Version(rawTag),
              let rawURL = payload.htmlURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              let releaseURL = URL(string: rawURL),
              isTrustedReleaseURL(releaseURL) else {
            return nil
        }

        let rawTitle = payload.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = rawTitle.isEmpty ? rawTag : rawTitle
        let notes = truncateNotes(payload.body ?? "", limit: maxNotesLength)
        let rawPublished = payload.publishedAt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let publishedAt = (rawPublished?.isEmpty == false) ? rawPublished : nil

        return ReleaseInfo(
            version: version,
            tagName: rawTag,
            title: title,
            notes: notes,
            releaseURL: releaseURL,
            publishedAt: publishedAt
        )
    }

    static func isUpdateAvailable(current: Version, latest: Version) -> Bool {
        latest > current
    }

    static func shouldThrottle(
        lastCheckedAt: Date?,
        now: Date = Date(),
        interval: TimeInterval = 86_400
    ) -> Bool {
        guard let lastCheckedAt else { return false }
        if lastCheckedAt > now { return true }
        return now.timeIntervalSince(lastCheckedAt) < interval
    }

    private static func truncateNotes(_ raw: String, limit: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        guard limit > 1 else { return String(trimmed.prefix(max(0, limit))) }
        let body = String(trimmed.prefix(limit - 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        return body + "…"
    }
}

@MainActor
final class UpdateController: ObservableObject {
    static let shared = UpdateController()
    static let lastCheckedKey = "GroudigUpdateLastCheckedAt"

    @Published private(set) var availableUpdate: UpdateCheck.ReleaseInfo? = nil
    @Published private(set) var checking = false
    @Published private(set) var statusSummary: String = ""

    private let defaults: UserDefaults
    private let session: URLSession
    private var activeTask: Task<Void, Never>?
    private var activeUserInitiated = false

    init(defaults: UserDefaults = .standard, session: URLSession = .shared) {
        self.defaults = defaults
        self.session = session
    }

    var currentVersion: UpdateCheck.Version {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           let parsed = UpdateCheck.Version(raw) {
            return parsed
        }
        return UpdateCheck.Version(major: 1, minor: 0, patch: 0)
    }

    private var lastCheckedAt: Date? {
        get {
            if let date = defaults.object(forKey: Self.lastCheckedKey) as? Date {
                return date
            }
            if let interval = defaults.object(forKey: Self.lastCheckedKey) as? Double {
                return Date(timeIntervalSince1970: interval)
            }
            return nil
        }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Self.lastCheckedKey)
            } else {
                defaults.removeObject(forKey: Self.lastCheckedKey)
            }
        }
    }

    func checkOnLaunchIfNeeded() {
        guard !checking else { return }
        guard !UpdateCheck.shouldThrottle(lastCheckedAt: lastCheckedAt) else { return }
        checkNow(userInitiated: false)
    }

    func checkNow(userInitiated: Bool = true) {
        if checking {
            guard userInitiated, !activeUserInitiated else { return }
            activeTask?.cancel()
        }

        checking = true
        activeUserInitiated = userInitiated

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.checking = false
                self.activeUserInitiated = false
                self.activeTask = nil
            }

            var request = URLRequest(
                url: UpdateCheck.repoAPIURL,
                cachePolicy: .reloadIgnoringLocalCacheData,
                timeoutInterval: 8
            )
            request.httpMethod = "GET"
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("Groudig", forHTTPHeaderField: "User-Agent")

            let current = self.currentVersion

            do {
                let (data, response) = try await self.session.data(for: request)
                guard !Task.isCancelled else { return }
                self.lastCheckedAt = Date()

                guard let http = response as? HTTPURLResponse else {
                    if userInitiated {
                        self.statusSummary = "检查更新失败"
                        self.presentFailureAlert("未收到有效的服务器响应。")
                    }
                    return
                }

                if http.statusCode == 404 {
                    self.availableUpdate = nil
                    self.statusSummary = "当前已是最新版本 v\(current)"
                    if userInitiated {
                        self.presentUpToDateAlert(current: current)
                    }
                    return
                }

                if http.statusCode == 403 || http.statusCode == 429 {
                    if userInitiated {
                        self.statusSummary = "检查更新受限"
                        self.presentFailureAlert("GitHub 接口访问受限（HTTP \(http.statusCode)），请稍后再试。")
                    }
                    return
                }

                guard (200...299).contains(http.statusCode) else {
                    if userInitiated {
                        self.statusSummary = "检查更新失败"
                        self.presentFailureAlert("服务器返回异常状态码（HTTP \(http.statusCode)）。")
                    }
                    return
                }

                guard let info = UpdateCheck.parseGitHubReleaseJSON(data) else {
                    self.availableUpdate = nil
                    if userInitiated {
                        self.statusSummary = "检查更新失败"
                        self.presentFailureAlert("暂时无法解析最新的正式发布信息。")
                    }
                    return
                }

                if UpdateCheck.isUpdateAvailable(current: current, latest: info.version) {
                    self.availableUpdate = info
                    self.statusSummary = "发现新版本 v\(info.version)"
                    if userInitiated {
                        self.presentUpdateAvailableAlert(current: current, info: info)
                    }
                } else {
                    self.availableUpdate = nil
                    self.statusSummary = "当前已是最新版本 v\(current)"
                    if userInitiated {
                        self.presentUpToDateAlert(current: current)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.lastCheckedAt = Date()
                if userInitiated {
                    self.statusSummary = "检查更新失败"
                    self.presentFailureAlert(Self.friendlyNetworkError(error))
                }
            }
        }
    }

    func openDownloadPage() {
        guard let url = availableUpdate?.releaseURL,
              UpdateCheck.isTrustedReleaseURL(url) else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    private func presentUpdateAvailableAlert(current: UpdateCheck.Version, info: UpdateCheck.ReleaseInfo) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "发现新版本 v\(info.version)"
        if info.notes.isEmpty {
            alert.informativeText = "当前版本：v\(current)\n最新版本：v\(info.version)"
        } else {
            alert.informativeText = "当前版本：v\(current) → 最新版本：v\(info.version)\n\n\(info.notes)"
        }
        alert.addButton(withTitle: "前往 GitHub 下载")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            openDownloadPage()
        }
    }

    private func presentUpToDateAlert(current: UpdateCheck.Version) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "当前已是最新版本 v\(current)"
        alert.informativeText = "你正在使用的 Groudig v\(current) 已是最新正式版本。"
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private func presentFailureAlert(_ reason: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "检查更新失败"
        alert.informativeText = reason
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private static func friendlyNetworkError(_ error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                return "当前无法连接到网络，请检查网络连接后重试。"
            case NSURLErrorTimedOut:
                return "连接 GitHub 超时，请稍后重试。"
            case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost:
                return "无法连接到 GitHub 服务器，请检查网络或代理设置。"
            default:
                break
            }
        }
        return error.localizedDescription
    }
}
