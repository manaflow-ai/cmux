import Foundation

/// How Chief's live thinking states, tool calls, and completed turn receipts
/// are presented across Home and the Chief Thinking & Burst Lab.
public enum HomeThinkingPresentationStyle: Int, CaseIterable, Sendable, Identifiable {
    /// Calm Liquid Glass capsule that morphs status text live and settles into a 1-line receipt.
    case whisperGlassPill = 1
    /// Optical hairline trail streaming 12pt step rows live, collapsing to a 1-line disclosure.
    case inlineCollapsibleTrail = 2
    /// Pure iMessage stream; live thinking & active tool step move into the top Chief header lens.
    case headerDynamicLens = 3
    /// Live iMessage-native thought bubble + clickable tool category chips.
    case liveThoughtChips = 4
    /// Zero-pause instant acknowledgement + compact single-line activity bar with Inspect capsule.
    case instantAckCompactBar = 5

    public var id: Int { rawValue }

    public var shortTitle: String {
        switch self {
        case .whisperGlassPill: "1 · Whisper Pill"
        case .inlineCollapsibleTrail: "2 · Inline Trail"
        case .headerDynamicLens: "3 · Header Lens"
        case .liveThoughtChips: "4 · Thought + Chips"
        case .instantAckCompactBar: "5 · Instant-Ack"
        }
    }

    public var title: String {
        switch self {
        case .whisperGlassPill: "1 · Whisper Glass Pill"
        case .inlineCollapsibleTrail: "2 · Inline Collapsible Trail"
        case .headerDynamicLens: "3 · Header Dynamic Lens"
        case .liveThoughtChips: "4 · Live Thought Bubble + Tool Chips"
        case .instantAckCompactBar: "5 · Instant-Ack Compact Bar + Floating Trace"
        }
    }

    public var subtitle: String {
        switch self {
        case .whisperGlassPill:
            "Calm native Liquid Glass capsule that morphs live and settles into a permanent 1-line receipt above Chief’s reply."
        case .inlineCollapsibleTrail:
            "Optical hairline vertical thread streaming compact 12pt rows live, collapsing to a quiet 1-line disclosure on reply."
        case .headerDynamicLens:
            "Pure iMessage stream; live thinking and active tool step move into an expanded Liquid Glass lens at the Chief header."
        case .liveThoughtChips:
            "Replaces static typing dots with Chief’s real thought bubble plus clickable native capsule chips per tool call."
        case .instantAckCompactBar:
            "Zero-pause acknowledgement on Enter with a whisper-quiet step bar and floating Liquid Glass inspector."
        }
    }
}

/// Process-wide coordinator linking the Chief Thinking & Burst Lab selection to Chief's
/// live Home transcript (`HomeLiveLine`), so switching styles in the lab updates live turns too.
@MainActor
public final class HomeThinkingPresentationPreferences {
    public static let shared = HomeThinkingPresentationPreferences()

    public static let didChangeNotification = Notification.Name("cmux.home.thinkingPresentationDidChange")

    private static let styleDefaultsKey = "cmux.home.thinkingPresentationStyle"

    /// Explicit style override for Home's live transcript (`nil` keeps default `HomeTurnProgress` behavior
    /// until the user selects a style in the Chief Thinking & Burst Lab).
    public var liveTranscriptStyleOverride: HomeThinkingPresentationStyle? {
        didSet {
            guard liveTranscriptStyleOverride != oldValue else { return }
            if let liveTranscriptStyleOverride {
                UserDefaults.standard.set(liveTranscriptStyleOverride.rawValue, forKey: Self.styleDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.styleDefaultsKey)
            }
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    public var selectedStyle: HomeThinkingPresentationStyle {
        didSet {
            guard selectedStyle != oldValue else { return }
            liveTranscriptStyleOverride = selectedStyle
        }
    }

    /// Applies `style` as the active live-transcript presentation even if `selectedStyle` already equals it.
    public func selectForLiveTranscript(_ style: HomeThinkingPresentationStyle) {
        selectedStyle = style
        liveTranscriptStyleOverride = style
    }

    /// When true, completed turns keep their steps as a calm clickable receipt instead of discarding them.
    public var preserveCompletedSteps: Bool = true {
        didSet {
            guard preserveCompletedSteps != oldValue else { return }
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    private init() {
        let saved = UserDefaults.standard.integer(forKey: Self.styleDefaultsKey)
        let persisted = HomeThinkingPresentationStyle(rawValue: saved)
        self.liveTranscriptStyleOverride = persisted
        self.selectedStyle = persisted ?? .whisperGlassPill
    }
}
