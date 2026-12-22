import Foundation

enum ExecutionMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case background
    case dryRun
    case guide
    case drive

    var id: String { rawValue }

    var title: String {
        switch self {
        case .background: return "后台静默"
        case .dryRun: return "预演模式"
        case .guide: return "纯指路教学"
        case .drive: return "接管执行"
        }
    }

    var shortLabel: String {
        switch self {
        case .background: return "后台"
        case .dryRun: return "预演"
        case .guide: return "指路"
        case .drive: return "接管"
        }
    }

    var symbolName: String {
        switch self {
        case .background: return "bolt.shield"
        case .dryRun: return "eye.trianglebadge.exclamationmark"
        case .guide: return "hand.point.up.left"
        case .drive: return "cursorarrow.motionlines"
        }
    }

    var detail: String {
        switch self {
        case .background: return "默认：后台静默执行，不抢鼠标与前台窗口"
        case .dryRun: return "只飞光标并高亮目标控件，绝不真正点击或输入"
        case .guide: return "只在屏幕上圈出步骤并语音指引，由你自己操作"
        case .drive: return "允许前台键鼠接管；你一碰真鼠标或键盘立刻交还控制权"
        }
    }

    var allowsActuation: Bool {
        switch self {
        case .background, .drive: return true
        case .dryRun, .guide: return false
        }
    }

    var allowsDriveFallback: Bool {
        self == .drive
    }

    var isDryRun: Bool {
        self == .dryRun
    }

    var isGuideOnly: Bool {
        self == .guide
    }

    var promptHint: String? {
        switch self {
        case .background, .drive:
            return nil
        case .dryRun:
            return "当前处于预演模式：仅定位并高亮目标控件、说明即将执行的动作，绝不要真正点击、输入或改动任何内容。"
        case .guide:
            return "当前处于纯指路教学模式：不要代替用户点击或输入，请仅圈出关键位置并给出简洁的分步指引，由用户亲自操作。"
        }
    }
}

enum ExecutionModeStore {
    static let defaultsKey = "GroudigExecutionMode"

    static func load(defaults: UserDefaults = .standard) -> ExecutionMode {
        guard let raw = defaults.string(forKey: defaultsKey),
              let mode = ExecutionMode(rawValue: raw) else {
            return .background
        }
        return mode
    }

    static func save(_ mode: ExecutionMode, defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: defaultsKey)
    }
}
