import DictationContracts
import SwiftUI

@MainActor
public final class SessionHUDModel: ObservableObject {
    @Published public var phase: SessionPhase = .idle
    @Published public var countdown: Int?
    @Published public var level: Double = 0

    public init() {}
}

@MainActor
public struct SessionHUDView: View {
    public static let size = CGSize(width: 144, height: 40)

    @ObservedObject private var model: SessionHUDModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let language: InterfaceLanguage
    private let onStop: () -> Void
    private let onCancel: () -> Void
    private let meterWeights: [Double] = [0.38, 0.74, 0.58, 1, 0.83, 0.53, 0.32]

    public init(
        model: SessionHUDModel,
        language: InterfaceLanguage,
        onStop: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.model = model
        self.language = language
        self.onStop = onStop
        self.onCancel = onCancel
    }

    public var body: some View {
        Group {
            switch model.phase {
            case .recording, .processing, .delivering:
                activeHUD
            case .idle, .preview, .failed:
                Color.clear.accessibilityHidden(true)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
    }

    private var activeHUD: some View {
        Group {
            if model.phase == .recording {
                recordingControls
            } else {
                thinkingStatus
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(HUDSurface())
    }

    private var recordingControls: some View {
        HStack(spacing: 6) {
            HUDIconButton(icon: "xmark", title: language.text("取消录音", "Cancel recording"), action: onCancel)
            if let seconds = model.countdown {
                Text(String(format: "0:%02d", seconds))
                    .font(.system(size: 14, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(HUDStyle.accent).frame(width: 48, height: 22)
                    .accessibilityLabel(language.text("还可录音 \(seconds) 秒", "\(seconds) seconds remaining"))
            } else {
                meter
            }
            HUDIconButton(
                icon: "checkmark", title: language.text("完成录音", "Finish recording"),
                tint: HUDStyle.accent, action: onStop
            )
        }
    }

    private var meter: some View {
        let level = clampedLevel
        return HStack(spacing: 3) {
            ForEach(meterWeights.indices, id: \.self) { index in
                Capsule()
                    .fill(HUDStyle.accent.opacity(0.42 + 0.58 * level))
                    .frame(width: 2, height: 3 + 16 * meterWeights[index] * pow(level, 0.75))
            }
        }
        .frame(width: 48, height: 22)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: level)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(language.text("麦克风音量", "Microphone level"))
        .accessibilityValue(accessibleLevel(level))
    }

    private var thinkingStatus: some View {
        HStack(spacing: 8) {
            TimelineView(.animation(minimumInterval: 1.0 / 24, paused: reduceMotion)) { context in
                let seconds = context.date.timeIntervalSinceReferenceDate
                let pulse = reduceMotion ? 0.5 : 0.5 + 0.5 * sin(seconds * 2 * .pi / 2.25)
                ZStack {
                    Circle()
                        .strokeBorder(HUDStyle.accent.opacity(0.20 + pulse * 0.25), lineWidth: 1)
                        .frame(width: 11, height: 11)
                    Circle()
                        .fill(HUDStyle.accent.opacity(0.62 + pulse * 0.38))
                        .frame(width: 5, height: 5)
                }
            }
            .frame(width: 12, height: 12)
            .accessibilityHidden(true)

            Text("Thinking")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(HUDStyle.primaryText)
                .accessibilityLabel(language.text("处理中", "Thinking"))
        }
    }

    private var clampedLevel: Double {
        guard model.level.isFinite else { return 0 }
        return min(max(model.level, 0), 1)
    }

    private func accessibleLevel(_ level: Double) -> String {
        switch level {
        case ..<0.08: language.text("安静", "Quiet")
        case ..<0.35: language.text("低", "Low")
        case ..<0.72: language.text("中", "Medium")
        default: language.text("高", "High")
        }
    }
}

@MainActor
public struct DictionaryLearnedHUD: View {
    public static let size = CGSize(width: 308, height: 40)

    private let term: String
    private let language: InterfaceLanguage
    private let onUndo: () -> Void
    private let onDismiss: () -> Void

    public init(
        term: String, language: InterfaceLanguage = .chinese,
        onUndo: @escaping () -> Void, onDismiss: @escaping () -> Void
    ) {
        self.term = term
        self.language = language
        self.onUndo = onUndo
        self.onDismiss = onDismiss
    }

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(HUDStyle.accent)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(language.text("已加入词典", "Added to dictionary"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(HUDStyle.secondaryText)
                    .lineLimit(1)
                Text(term)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HUDStyle.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .accessibilityElement(children: .combine)
            .help(term)

            Spacer(minLength: 0)
            HUDActionButton(language.text("撤销", "Undo"), emphasized: true, action: onUndo)
            HUDIconButton(icon: "xmark", title: language.text("关闭", "Close"), action: onDismiss)
        }
        .padding(.leading, 11)
        .padding(.trailing, 6)
        .frame(width: Self.size.width, height: Self.size.height)
        .modifier(HUDSurface())
    }
}

enum HUDStyle {
    static let accent = Color(red: 0.59, green: 0.88, blue: 0.81)
    static let warning = Color(red: 1, green: 0.71, blue: 0.55)
    static let primaryText = Color.white.opacity(0.92)
    static let secondaryText = Color.white.opacity(0.75)
}

struct HUDSurface: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        content
            .environment(\.colorScheme, .dark)
            .background {
                shape.fill(Color(red: 0.10, green: 0.12, blue: 0.15))
                    .overlay {
                        shape.strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.23), .white.opacity(0.08)],
                                startPoint: .top, endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                    }
            }
    }
}

struct HUDIconButton: View {
    let icon: String
    let title: String
    var tint: Color = HUDStyle.secondaryText
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(HUDButtonStyle())
        .help(title)
        .accessibilityLabel(title)
    }
}

struct HUDActionButton: View {
    let title: String
    let emphasized: Bool
    let action: () -> Void

    init(_ title: String, emphasized: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.emphasized = emphasized
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(emphasized ? HUDStyle.accent : HUDStyle.primaryText)
                .fixedSize()
                .padding(.horizontal, 8)
                .frame(minHeight: 25)
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(HUDButtonStyle(base: emphasized ? HUDStyle.accent.opacity(0.12) : .white.opacity(0.08)))
    }
}

private struct HUDButtonStyle: ButtonStyle {
    var base: Color = .clear
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(base)
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(.white.opacity(configuration.isPressed ? 0.19 : hovering ? 0.09 : 0))
                    }
            }
            .onHover { hovering = $0 }
    }
}
