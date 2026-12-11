import DictationContracts
import SwiftUI

@MainActor
public final class SessionHUDModel: ObservableObject {
    @Published public var phase: SessionPhase = .idle
    @Published public var level: Double = 0

    public init() {}
}

@MainActor
public struct SessionHUDView: View {
    @ObservedObject private var model: SessionHUDModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let language: InterfaceLanguage
    private let onStop: () -> Void
    private let onCancel: () -> Void
    private let accent = Color(red: 0.59, green: 0.88, blue: 0.81)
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
        .frame(width: 144, height: 40)
    }

    private var activeHUD: some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        return Group {
            if model.phase == .recording {
                recordingControls
            } else {
                thinkingStatus
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            shape.fill(Color(red: 0.10, green: 0.12, blue: 0.15))
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(colors: [.white.opacity(0.23), .white.opacity(0.08)],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 1
                    )
                }
        }
    }

    private var recordingControls: some View {
        HStack(spacing: 6) {
            control("xmark", title: language.text("取消录音", "Cancel recording"), tint: .white.opacity(0.75), action: onCancel)
            meter
            control("checkmark", title: language.text("完成录音", "Finish recording"), tint: accent, action: onStop)
        }
    }

    private var meter: some View {
        let level = clampedLevel
        return HStack(spacing: 3) {
            ForEach(meterWeights.indices, id: \.self) { index in
                Capsule()
                    .fill(accent.opacity(0.42 + 0.58 * level))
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
                        .strokeBorder(accent.opacity(0.20 + pulse * 0.25), lineWidth: 1)
                        .frame(width: 11, height: 11)
                    Circle()
                        .fill(accent.opacity(0.62 + pulse * 0.38))
                        .frame(width: 5, height: 5)
                }
            }
            .frame(width: 12, height: 12)
            .accessibilityHidden(true)

            Text("Thinking")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .accessibilityLabel(language.text("处理中", "Thinking"))
        }
    }

    private func control(_ icon: String, title: String, tint: Color, action: @escaping () -> Void) -> some View {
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

private struct HUDButtonStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(.white.opacity(configuration.isPressed ? 0.19 : hovering ? 0.09 : 0))
            }
            .onHover { hovering = $0 }
    }
}
