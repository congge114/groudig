import AppKit
import SwiftUI

enum HistoryTone: String, Codable, Equatable, Sendable {
    case normal
    case prompt
    case alert
}

struct ReplyHistoryItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let text: String
    let tone: HistoryTone
    let timestamp: Date
    let elapsedMs: Int?
    let appName: String?
    let modeLabel: String?

    init(
        id: UUID = UUID(),
        text: String,
        tone: HistoryTone = .normal,
        timestamp: Date = Date(),
        elapsedMs: Int? = nil,
        appName: String? = nil,
        modeLabel: String? = nil
    ) {
        self.id = id
        self.text = text
        self.tone = tone
        self.timestamp = timestamp
        self.elapsedMs = elapsedMs
        self.appName = appName
        self.modeLabel = modeLabel
    }
}

@MainActor
final class ReplyHistoryStore: ObservableObject {
    static let shared = ReplyHistoryStore()

    let maxItems: Int
    @Published private(set) var items: [ReplyHistoryItem] = []

    init(maxItems: Int = 10) {
        self.maxItems = max(1, maxItems)
    }

    func record(
        text: String,
        tone: HistoryTone = .normal,
        elapsedMs: Int? = nil,
        appName: String? = nil,
        modeLabel: String? = nil,
        at date: Date = Date()
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let cleanedApp = appName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedApp = (cleanedApp?.isEmpty == false) ? cleanedApp : nil

        let cleanedMode = modeLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedMode = (cleanedMode?.isEmpty == false) ? cleanedMode : nil

        if let top = items.first,
           top.text == trimmed,
           top.tone == tone,
           top.appName == normalizedApp,
           top.modeLabel == normalizedMode {
            return
        }

        let item = ReplyHistoryItem(
            text: trimmed,
            tone: tone,
            timestamp: date,
            elapsedMs: elapsedMs,
            appName: normalizedApp,
            modeLabel: normalizedMode
        )

        items.insert(item, at: 0)
        if items.count > maxItems {
            items.removeLast(items.count - maxItems)
        }
    }

    func clear() {
        guard !items.isEmpty else { return }
        items.removeAll()
    }
}

@MainActor
final class HistoryDrawer: NSPanel {
    static let defaultSize = CGSize(width: 392, height: 440)

    private let store: ReplyHistoryStore

    var isShowing: Bool { isVisible }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    convenience init() {
        self.init(store: .shared)
    }

    init(store: ReplyHistoryStore) {
        self.store = store
        super.init(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        title = "最近记录"
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .utilityWindow

        let host = NSHostingView(
            rootView: HistoryDrawerContentView(
                store: store,
                onClose: { [weak self] in self?.hide() }
            )
        )
        host.sizingOptions = []
        contentView = host
    }

    func toggle(near anchor: CGRect) {
        if isShowing {
            hide()
        } else {
            show(near: anchor)
        }
    }

    func show(near anchor: CGRect) {
        let size = Self.defaultSize
        let screen = targetScreen(for: anchor)
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin: CGFloat = 12
        let gap: CGFloat = 10

        let origin: CGPoint
        if anchor.isEmpty || (anchor.width == 0 && anchor.height == 0) {
            let x = round(visible.midX - size.width / 2)
            let y = round(visible.maxY - size.height - 64)
            origin = CGPoint(
                x: min(max(x, visible.minX + margin), visible.maxX - size.width - margin),
                y: min(max(y, visible.minY + margin), visible.maxY - size.height - margin)
            )
        } else {
            let preferredX = round(anchor.midX - size.width / 2)
            let clampedX = min(max(preferredX, visible.minX + margin), visible.maxX - size.width - margin)

            let belowY = round(anchor.minY - size.height - gap)
            let aboveY = round(anchor.maxY + gap)
            let chosenY: CGFloat
            if belowY >= visible.minY + margin {
                chosenY = belowY
            } else if aboveY + size.height <= visible.maxY - margin {
                chosenY = aboveY
            } else {
                chosenY = min(max(belowY, visible.minY + margin), visible.maxY - size.height - margin)
            }
            origin = CGPoint(x: clampedX, y: chosenY)
        }

        setFrame(NSRect(origin: origin, size: size), display: true)
        makeKeyAndOrderFront(nil)
        invalidateShadow()
    }

    func hide() {
        orderOut(nil)
    }

    override func cancelOperation(_ sender: Any?) {
        hide()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            hide()
            return
        }
        super.keyDown(with: event)
    }

    private func targetScreen(for anchor: CGRect) -> NSScreen? {
        if !anchor.isEmpty,
           let matched = NSScreen.screens.first(where: { $0.frame.intersects(anchor) }) {
            return matched
        }
        if !anchor.isEmpty,
           let containing = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: anchor.midX, y: anchor.midY)) }) {
            return containing
        }
        return NSScreen.main ?? NSScreen.screens.first
    }
}

private struct HistoryGlassBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = .hudWindow
        view.appearance = NSAppearance(named: .darkAqua)
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = 18
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

@MainActor
private enum HistoryTimeFormat {
    static let formatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "HH:mm:ss"
        return fmt
    }()

    static func string(from date: Date) -> String {
        formatter.string(from: date)
    }
}

private struct HistoryDrawerContentView: View {
    @ObservedObject var store: ReplyHistoryStore
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header

            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 0.75)

            if store.items.isEmpty {
                emptyState
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 10) {
                        ForEach(store.items) { item in
                            HistoryCardView(item: item)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
            }
        }
        .frame(width: HistoryDrawer.defaultSize.width, height: HistoryDrawer.defaultSize.height)
        .background(
            ZStack {
                HistoryGlassBackdrop()
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.08, green: 0.10, blue: 0.14).opacity(0.68),
                                Color(red: 0.05, green: 0.06, blue: 0.09).opacity(0.76)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.28),
                            Color.white.opacity(0.09),
                            Color.white.opacity(0.04)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.85
                )
                .allowsHitTesting(false)
        )
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.cyan.opacity(0.9))
                Text("最近记录（最多 \(store.maxItems) 条）")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))
            }

            Spacer(minLength: 8)

            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    store.clear()
                }
            } label: {
                Text("清空")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(store.items.isEmpty ? Color.white.opacity(0.28) : Color.white.opacity(0.76))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(Color.white.opacity(store.items.isEmpty ? 0.04 : 0.09))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(store.items.isEmpty ? 0.05 : 0.12), lineWidth: 0.6)
                    )
            }
            .buttonStyle(.plain)
            .disabled(store.items.isEmpty)
            .help("清空全部记录")

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.78))
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color.white.opacity(0.09)))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.6))
            }
            .buttonStyle(.plain)
            .help("关闭（Esc）")
            .accessibilityLabel("关闭最近记录")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.white.opacity(0.06))
                    .frame(width: 52, height: 52)
                Circle()
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
                    .frame(width: 52, height: 52)
                Image(systemName: "text.bubble")
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.42))
            }

            Text("暂无回答或操作记录")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.56))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

@MainActor
private final class HistoryCardState: ObservableObject {
    @Published var expanded = false
    @Published var copied = false
    private var copyResetTask: Task<Void, Never>?

    func toggleExpanded() {
        expanded.toggle()
    }

    func copy(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)

        copyResetTask?.cancel()
        copied = true
        copyResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            guard !Task.isCancelled else { return }
            self?.copied = false
        }
    }

    func cancelTasks() {
        copyResetTask?.cancel()
        copyResetTask = nil
    }
}

private struct HistoryCardView: View {
    let item: ReplyHistoryItem

    @StateObject private var cardState = HistoryCardState()

    private var isCodeStyled: Bool {
        item.text.contains("```")
    }

    private var looksLong: Bool {
        item.text.count > 160 || item.text.components(separatedBy: "\n").count > 5
    }

    private var toneColor: Color {
        switch item.tone {
        case .normal:
            return Color.white.opacity(0.90)
        case .prompt:
            return Color.cyan
        case .alert:
            return Color(red: 1.0, green: 0.72, blue: 0.24)
        }
    }

    private var cardBorderColor: Color {
        switch item.tone {
        case .alert:
            return Color(red: 1.0, green: 0.72, blue: 0.24).opacity(0.24)
        case .prompt:
            return Color.cyan.opacity(0.20)
        case .normal:
            return Color.white.opacity(0.09)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            cardHeaderRow
            cardBodyText
            if looksLong {
                expandToggleRow
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.055))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(cardBorderColor, lineWidth: 0.75)
                .allowsHitTesting(false)
        )
        .onDisappear {
            cardState.cancelTasks()
        }
    }

    private var cardHeaderRow: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(toneColor)
                .frame(width: 7, height: 7)
                .shadow(color: toneColor.opacity(0.55), radius: 3)

            Text(HistoryTimeFormat.string(from: item.timestamp))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.56))

            if let appName = item.appName, !appName.isEmpty {
                metaPill(text: appName, tint: Color.white.opacity(0.80), bg: Color.white.opacity(0.08))
            }

            if let modeLabel = item.modeLabel, !modeLabel.isEmpty {
                metaPill(text: modeLabel, tint: Color.cyan.opacity(0.90), bg: Color.cyan.opacity(0.12))
            }

            if let elapsedMs = item.elapsedMs {
                metaPill(text: "\(elapsedMs) ms", tint: Color.white.opacity(0.70), bg: Color.white.opacity(0.07), monospaced: true)
            }

            Spacer(minLength: 4)

            copyButton
        }
    }

    private var copyButton: some View {
        let isCopied = cardState.copied
        let fg: Color = isCopied ? Color.mint : Color.white.opacity(0.80)
        let bg: Color = isCopied ? Color.mint.opacity(0.16) : Color.white.opacity(0.08)
        let stroke: Color = isCopied ? Color.mint.opacity(0.35) : Color.white.opacity(0.11)

        return Button {
            withAnimation(.easeOut(duration: 0.14)) {
                cardState.copy(item.text)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10, weight: .semibold))
                Text(isCopied ? "已复制" : "复制")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(fg)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Capsule().fill(bg))
            .overlay(Capsule().strokeBorder(stroke, lineWidth: 0.6))
        }
        .buttonStyle(.plain)
        .help("复制此条内容")
    }

    private var cardBodyText: some View {
        Text(item.text)
            .font(
                isCodeStyled
                    ? .system(size: 11.5, weight: .regular, design: .monospaced)
                    : .system(size: 12.5, weight: .regular)
            )
            .foregroundStyle(Color.white.opacity(0.92))
            .lineSpacing(2.5)
            .lineLimit(cardState.expanded ? nil : 6)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.16)) {
                    cardState.toggleExpanded()
                }
            }
    }

    private var expandToggleRow: some View {
        HStack {
            Spacer()
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    cardState.toggleExpanded()
                }
            } label: {
                Text(cardState.expanded ? "收起" : "展开全文")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.cyan.opacity(0.85))
            }
            .buttonStyle(.plain)
        }
    }

    private func metaPill(text: String, tint: Color, bg: Color, monospaced: Bool = false) -> some View {
        Text(text)
            .font(
                monospaced
                    ? .system(size: 10, weight: .medium, design: .monospaced)
                    : .system(size: 10, weight: .medium)
            )
            .foregroundStyle(tint)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(bg))
    }
}
