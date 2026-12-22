import AVFoundation
import ApplicationServices
import CoreGraphics
import Foundation

/// Privacy-limited readiness status snapshot persisted to disk for diagnostics & onboarding.
/// Strictly excludes keys, URLs, paths, logs, history, app names, or screen content.
struct AppReadinessRecord: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    let version: Int
    let checkedAt: String
    let appVersion: String
    let accessibility: Bool
    let screenRecording: Bool
    let microphone: String
    let heReady: Bool
    let problems: [String]

    init(
        version: Int = AppReadinessRecord.currentSchemaVersion,
        checkedAt: String = AppReadinessRecord.isoTimestamp(),
        appVersion: String,
        accessibility: Bool,
        screenRecording: Bool,
        microphone: String,
        heReady: Bool,
        problems: [String]? = nil
    ) {
        self.version = version
        self.checkedAt = checkedAt
        self.appVersion = appVersion
        self.accessibility = accessibility
        self.screenRecording = screenRecording
        self.microphone = microphone
        self.heReady = heReady
        self.problems = problems ?? Self.computeProblems(
            accessibility: accessibility,
            screenRecording: screenRecording,
            microphone: microphone,
            heReady: heReady
        )
    }

    static func computeProblems(
        accessibility: Bool,
        screenRecording: Bool,
        microphone: String,
        heReady: Bool
    ) -> [String] {
        var list: [String] = []
        if !accessibility {
            list.append("accessibility")
        }
        if !screenRecording {
            list.append("screen-recording")
        }
        if microphone == "denied" || microphone == "restricted" {
            list.append("microphone")
        }
        if !heReady {
            list.append("he-disconnected")
        }
        return list
    }

    static func isoTimestamp(for date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func microphoneStatusString(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized:
            return "authorized"
        case .notDetermined:
            return "notDetermined"
        case .denied:
            return "denied"
        case .restricted:
            return "restricted"
        @unknown default:
            return "denied"
        }
    }

    static func statusURL(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        home.appendingPathComponent("Library/Application Support/Groudig/readiness.json", isDirectory: false)
    }

    static func write(_ record: AppReadinessRecord, to url: URL = statusURL()) {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        do {
            try fm.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(record)
            try data.write(to: url, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            // Non-fatal diagnostics snapshot; never block app startup or UI.
        }
    }

    static func load(from url: URL = statusURL()) -> AppReadinessRecord? {
        guard let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(Self.self, from: data),
              record.version == Self.currentSchemaVersion,
              !record.appVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              ISO8601DateFormatter().date(from: record.checkedAt) != nil,
              ["authorized", "notDetermined", "denied", "restricted"].contains(record.microphone) else { return nil }
        return record
    }

    var summaryLine: String {
        let ax = accessibility ? "✓" : "✗"
        let sr = screenRecording ? "✓" : "✗"
        let he = heReady ? "✓" : "✗"
        var effective = problems
        if effective.isEmpty {
            effective = Self.computeProblems(accessibility: accessibility, screenRecording: screenRecording,
                                             microphone: microphone, heReady: heReady)
            if microphone != "authorized", !effective.contains("microphone") { effective.append("microphone") }
        }
        let problemsText = effective.isEmpty ? "无异常" : "待处理: \(effective.joined(separator: ", "))"
        return "  [i] Groudig.app 权限快照（v\(appVersion) · \(checkedAt)）— 辅助功能:\(ax) 录屏:\(sr) 麦克风:\(microphone) He:\(he)（\(problemsText)）"
    }

    static func current(heReady: Bool, appVersion: String? = nil) -> AppReadinessRecord {
        let resolvedVersion: String = {
            if let explicit = appVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty {
                return explicit
            }
            if let bundleVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
               !bundleVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return bundleVersion
            }
            return "1.0.0"
        }()

        let accessibility = AXIsProcessTrusted()
        let screenRecording = CGPreflightScreenCaptureAccess()
        let microphone = microphoneStatusString(AVCaptureDevice.authorizationStatus(for: .audio))

        return AppReadinessRecord(
            version: 1,
            checkedAt: isoTimestamp(),
            appVersion: resolvedVersion,
            accessibility: accessibility,
            screenRecording: screenRecording,
            microphone: microphone,
            heReady: heReady
        )
    }
}

enum OnboardingStore {
    static let completedKey = "GroudigOnboardingCompleted"

    static func isCompleted(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: completedKey)
    }

    static func setCompleted(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: completedKey)
    }

    static func shouldAutoShow(
        readiness: AppReadinessRecord,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard !isCompleted(defaults: defaults) else { return false }
        return !readiness.accessibility
            || !readiness.screenRecording
            || readiness.microphone != "authorized"
    }
}
