import Foundation

struct EarlyAppPrewarmMatch: Equatable, Sendable {
    let appName: String
    let hasTrailingGoal: Bool
}

enum EarlyAppPrewarmPolicy {
    private static let aliasNames = Array(ApplicationNames.aliases.keys) + ApplicationNames.aliases.values.flatMap { $0 }

    @MainActor
    static func extractAppCandidate(free: String, fast: String, knownNames: [String],
                                    snr: Double, speechTime: Double, audibleTime: Double) -> EarlyAppPrewarmMatch? {
        guard !free.contains("[unk]"), snr.isFinite, snr >= 4.2, speechTime.isFinite, speechTime >= 0.20,
              audibleTime.isFinite, audibleTime >= max(0.14, speechTime * 0.28),
              !free.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }),
              !fast.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }),
              !Target.blocked(free), !Target.blocked(fast),
              !Session.hasCorrection(free), !Session.hasCorrection(fast),
              SafetyGuard.riskReason(action: "open", detail: free) == nil else { return nil }

        let text = free.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = #"^(?:(?:嗯|请|麻烦你?|帮我|给我|你|能不能|可以|现在|小助手|groudig|先)\s*)*(?:打开|启动|切到|切换到|回到|进入|open\s+)\s*"#
        guard let verb = text.range(of: prefix, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let remainder = String(text[verb.upperBound...])
        let folded = remainder.lowercased()
        // Only app names participate, so a folder alone cannot trigger a launch.
        let matches = (knownNames + aliasNames).filter { !$0.isEmpty && folded.hasPrefix($0.lowercased()) }
        guard let name = matches.sorted(by: { $0.count > $1.count }).first else { return nil }
        let tail = remainder.dropFirst(name.count)
        if let first = tail.first, first.isLetter || first.isNumber {
            guard "帮给请找看查搜打切进回到用在把并再然去的里中上来下我想让点写新发读播做输选和啊吧呀".contains(first) else { return nil }
        }
        return EarlyAppPrewarmMatch(appName: String(remainder.prefix(name.count)),
                                    hasTrailingGoal: !tail.isEmpty)
    }
}
