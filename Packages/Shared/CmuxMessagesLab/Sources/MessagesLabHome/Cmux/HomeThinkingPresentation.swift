import Foundation

/// How Chief's live thinking states, tool calls, and completed turn receipts
/// are presented across Home and the Chief Thinking & Burst Lab.
///
/// Five structurally different places for the same information: under the person's
/// own bubbles, in a glass orb on Chief's side, in the left margin, inside Chief's
/// bubble, and in a dock above the composer.
public enum HomeThinkingPresentationStyle: Int, CaseIterable, Sendable, Identifiable {
    /// One quiet caption under the person's last bubble (where Messages puts "Delivered");
    /// settles into a micro-receipt under Chief's reply; a click opens the glass trace panel.
    case liveCaption = 1
    /// A small Liquid Glass capsule on Chief's side whose width follows a one-line step ticker;
    /// a click grows it into a vertical trace card in place.
    case glassOrb = 2
    /// A 2pt timeline in the left margin beside Chief's turn; its nodes open input and output.
    case marginRail = 3
    /// A shelf joined to the top of Chief's reply bubble; streams step names while Chief works
    /// and folds into the bubble's hairline header once the answer arrives.
    case bubbleShelf = 4
    /// A glass dock above the composer shows what Chief reads and runs, in peripheral vision
    /// while you keep typing; each reply keeps an "Inspect N calls" link.
    case composerDock = 5

    public var id: Int { rawValue }

    public var shortTitle: String {
        switch self {
        case .liveCaption: "1 · Live Caption"
        case .glassOrb: "2 · Glass Orb"
        case .marginRail: "3 · Margin Rail"
        case .bubbleShelf: "4 · Bubble Shelf"
        case .composerDock: "5 · Composer Dock"
        }
    }

    public var title: String {
        switch self {
        case .liveCaption: "1 · iMessage Live Caption + Glass Trace"
        case .glassOrb: "2 · Morphing Liquid Glass Orb + Step Ribbon"
        case .marginRail: "3 · Margin Rail Timeline"
        case .bubbleShelf: "4 · Attached Bubble Header Strip"
        case .composerDock: "5 · Composer-Anchored Live Dock"
        }
    }

    public var subtitle: String {
        switch self {
        case .liveCaption:
            "One caption under your last bubble while Chief works; a micro-receipt under the reply after. Click either for the glass trace panel."
        case .glassOrb:
            "A glass capsule on Chief’s side follows each step in one line and grows into a trace card when clicked."
        case .marginRail:
            "Chief’s bubbles stay untouched; a 2pt timeline in the left margin carries the steps. Hover or click a node for input and output."
        case .bubbleShelf:
            "Steps stream into a shelf joined to Chief’s bubble, then fold into the bubble’s hairline header when the answer lands."
        case .composerDock:
            "What Chief reads and runs sits in a glass dock above the composer, in view while you keep typing."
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
        self.selectedStyle = persisted ?? .liveCaption
    }
}
