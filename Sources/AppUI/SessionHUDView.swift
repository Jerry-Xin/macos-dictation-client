import DictationContracts
import SwiftUI

// Elapsed time only drives the waiting animation. Only a result can fill the capsule.
struct ThinkingSweep {
    static let finishDuration: TimeInterval = 0.18
    let start: TimeInterval
    var finish: TimeInterval?

    func fraction(at now: TimeInterval) -> Double {
        let elapsed = max(0, min(now, finish ?? now) - start)
        let waiting = 0.94 * elapsed / (elapsed + 1.1)
        guard let finish else { return waiting }
        let t = min(1, max(0, (now - finish) / Self.finishDuration))
        return waiting + (1 - waiting) * t * (2 - t)
    }
}

@MainActor
public final class SessionHUDModel: ObservableObject {
    @Published public private(set) var phase: SessionPhase = .idle
    @Published public private(set) var isOffline = false
    @Published public var isPureOfflineLocked = false
    @Published public var isWhispering = false
    @Published public var streamingCaption: String?
    @Published private(set) var sweep: ThinkingSweep?
    private var completion: Task<Void, Never>?
    @Published public var countdown: Int?
    @Published public var level: Double = 0

    public init() {}

    // Only defer the visual transition. Delivery and new recordings never wait for the HUD.
    public func transition(to snapshot: SessionSnapshot, reduceMotion: Bool, present: @escaping () -> Void) {
        completion?.cancel()
        completion = nil
        isOffline = snapshot.isOffline
        isPureOfflineLocked = snapshot.isPureOfflineLocked
        isWhispering = snapshot.isWhispering
        streamingCaption = snapshot.streamingCaption
        let now = ProcessInfo.processInfo.systemUptime
        let next = snapshot.phase
        if next == .processing || next == .delivering {
            if sweep == nil || sweep?.finish != nil { sweep = ThinkingSweep(start: now) }
        } else if !reduceMotion, sweep != nil, snapshot.result != nil, next == .idle || next == .preview {
            sweep?.finish = now
            completion = Task { [weak self] in
                // Keep the last frame visible briefly before replacing or hiding the panel.
                do { try await Task.sleep(for: .seconds(ThinkingSweep.finishDuration + 0.04)) }
                catch { return }
                guard let self else { return }
                self.sweep = nil
                self.phase = next
                present()
            }
            return
        } else {
            sweep = nil
        }
        phase = next
        present()
    }
}

@MainActor
public struct SessionHUDView: View {
    public static let size = CGSize(width: 144, height: 40)

    public static func preferredSize(for model: SessionHUDModel) -> CGSize {
        if let caption = model.streamingCaption, !caption.isEmpty {
            return CGSize(width: 344, height: 60)
        }
        if model.phase == .recording && (model.isPureOfflineLocked || model.isWhispering) {
            return CGSize(width: model.isPureOfflineLocked && model.isWhispering ? 268 : 216, height: 40)
        }
        if (model.phase == .processing || model.phase == .delivering) && model.isPureOfflineLocked {
            return CGSize(width: 156, height: 40)
        }
        return size
    }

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
        let currentSize = Self.preferredSize(for: model)
        Group {
            switch model.phase {
            case .recording:
                VStack(spacing: 4) {
                    if let caption = model.streamingCaption, !caption.isEmpty {
                        Text(caption)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(HUDStyle.primaryText)
                            .lineLimit(1)
                            .truncationMode(.head)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                    }
                    recordingControls
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .modifier(HUDSurface())
            case .processing, .delivering:
                VStack(spacing: 4) {
                    if let caption = model.streamingCaption, !caption.isEmpty {
                        Text(caption)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(HUDStyle.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.head)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .modifier(HUDSurface())
                    }
                    thinkingStatus
                }
            case .idle, .preview, .failed:
                Color.clear.accessibilityHidden(true)
            }
        }
        .frame(width: currentSize.width, height: currentSize.height)
    }

    private var recordingControls: some View {
        HStack(spacing: 6) {
            HUDIconButton(icon: "xmark", title: language.text("取消录音", "Cancel recording"), action: onCancel)
            if model.isPureOfflineLocked {
                HStack(spacing: 3) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 10, weight: .semibold))
                    Text(language.text("单机离线", "Offline"))
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(HUDStyle.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(HUDStyle.accent.opacity(0.15), in: Capsule())
                .accessibilityLabel(language.text("单机纯离线隐私锁已开启", "Pure offline lock active"))
            }
            if model.isWhispering {
                HStack(spacing: 3) {
                    Image(systemName: "ear.and.waveform")
                        .font(.system(size: 10, weight: .semibold))
                    Text(language.text("耳语增强", "Whisper"))
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(HUDStyle.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Color.white.opacity(0.10), in: Capsule())
                .accessibilityLabel(language.text("耳语增强已激活", "Whisper boost active"))
            }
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
        HStack(spacing: 5) {
            if model.isPureOfflineLocked {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HUDStyle.accent)
                Text(language.text("单机离线", "Offline"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HUDStyle.accent)
            } else if model.isOffline {
                Image(systemName: "icloud.slash")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HUDStyle.accent)
            }
            Text("Thinking")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(HUDStyle.primaryText)
        }
        .frame(width: model.isPureOfflineLocked ? 148 : (model.isOffline ? 116 : 96), height: 34)
        .background {
            if !reduceMotion, let sweep = model.sweep {
                TimelineView(.animation(minimumInterval: 1.0 / 60)) { _ in
                    let fraction = sweep.fraction(at: ProcessInfo.processInfo.systemUptime)
                    HUDStyle.accent.opacity(0.24)
                        .scaleEffect(x: fraction, y: 1, anchor: .leading)
                }
            }
        }
        .background(Color(red: 0.10, green: 0.12, blue: 0.15))
        .clipShape(Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.20), lineWidth: 1) }
        .accessibilityLabel(model.isOffline ? language.text("本机离线处理中", "Offline processing") : language.text("处理中", "Thinking"))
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

    private let terms: [String]
    private let language: InterfaceLanguage
    private let onUndo: () -> Void
    private let onDismiss: () -> Void

    public init(
        term: String, language: InterfaceLanguage = .chinese,
        onUndo: @escaping () -> Void, onDismiss: @escaping () -> Void
    ) {
        self.init(terms: [term], language: language, onUndo: onUndo, onDismiss: onDismiss)
    }

    /// One notice (and one undo) for every term learned from the same submission.
    public init(
        terms: [String], language: InterfaceLanguage = .chinese,
        onUndo: @escaping () -> Void, onDismiss: @escaping () -> Void
    ) {
        self.terms = terms
        self.language = language
        self.onUndo = onUndo
        self.onDismiss = onDismiss
    }

    private var label: String { terms.joined(separator: language.text("、", ", ")) }

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(HUDStyle.accent)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(terms.count > 1
                     ? language.text("已加入词典 \(terms.count) 个词", "Added \(terms.count) terms to dictionary")
                     : language.text("已加入词典", "Added to dictionary"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(HUDStyle.secondaryText)
                    .lineLimit(1)
                Text(label)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HUDStyle.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .accessibilityElement(children: .combine)
            .help(label)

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
