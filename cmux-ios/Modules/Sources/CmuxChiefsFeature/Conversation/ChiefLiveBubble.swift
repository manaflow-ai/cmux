import CmuxDesignSystem
import CmuxDomain
import SwiftUI
import UIKit

/// Chief's turn while it runs, at the end of the transcript just above the composer. It draws
/// the port's ``ChiefActivity`` only (``ChiefConversationModel/shownActivity``):
/// - the reply text so far, in an incoming bubble;
/// - one status line with the typing dots: what the turn is doing, else "Thinking…". It shows
///   from the committed send until the turn ends, so it is the typing indicator before the
///   first word and while the reply streams;
/// - tapping the line expands the turn's details (thoughts, tool and note steps); tapping again
///   collapses them. Collapsed is the default.
/// Drawn by the Chief screen over the transcript: the library's store has no ephemeral row.
struct ChiefLiveBubble: View {
    let model: ChiefConversationModel
    /// Where the status line and details are, for the screen's hit test.
    var hitArea: ChiefLiveHitArea?
    @State private var expanded = false

    var body: some View {
        let activity = model.shownActivity
        VStack(alignment: .leading, spacing: 6) {
            if let activity {
                if let text = Self.replyText(activity) {
                    ChiefLiveReplyText(text: text)
                        .transition(.opacity)
                        .accessibilityIdentifier("chief.live.reply")
                }
                VStack(alignment: .leading, spacing: 6) {
                    ChiefLiveStatusLine(activity: activity, expanded: expanded, canExpand: !activity.steps.isEmpty) {
                        expanded.toggle()
                    }
                    if expanded, !activity.steps.isEmpty {
                        ChiefLiveDetails(steps: activity.steps)
                            .transition(.opacity)
                    }
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { hitArea?.rect = $0 }
                .onDisappear { hitArea?.rect = .null }
            }
        }
        .frame(maxWidth: 328, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 16)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .animation(.easeOut(duration: 0.2).unlessReduceMotion, value: activity?.replyID)
        .animation(.easeOut(duration: 0.2).unlessReduceMotion, value: expanded)
        // A new turn starts collapsed.
        .onChange(of: activity?.id) { expanded = false }
        .accessibilityIdentifier("chief.live.bubble")
    }

    static func replyText(_ activity: ChiefActivity) -> String? {
        let text = liveTail(of: activity.reply).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return activity.isReplyTruncated && !text.hasPrefix("…") ? "…" + text : text
    }

    /// The part of a streaming reply that the bubble can lay out cheaply. Keeping the newest
    /// lines means the visible text keeps changing as words arrive instead of pinning the view
    /// to the beginning of a long reply.
    static func liveTail(of text: String, lines: Int = 8, characters: Int = 480) -> String {
        let window = text.suffix(characters * 2)
        let parts = window.split(separator: "\n", omittingEmptySubsequences: true)
        let kept = parts.suffix(lines)
        var tail = kept.joined(separator: "\n")
        var cut = parts.count > kept.count || window.startIndex != text.startIndex
        if tail.count > characters {
            let end = tail.suffix(characters)
            tail = String(end.firstIndex(where: \.isWhitespace).map { end[$0...].drop(while: \.isWhitespace) } ?? end)
            cut = true
        }
        return cut ? "…" + tail : tail
    }

    /// The status line's text: what the turn is doing, or "Thinking…".
    static func statusText(_ activity: ChiefActivity) -> String {
        if let line = activity.status?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty { return line }
        return "Thinking…"
    }

    /// "Editing src/app.ts in sb-3 · 12s".
    static func activityLine(_ line: String, since: Date?, now: Date) -> String {
        guard let since else { return line }
        let seconds = max(0, Int(now.timeIntervalSince(since)))
        let elapsed = seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s"
        return "\(line) · \(elapsed)"
    }
}

/// Lays out only the bounded tail, then shows its bottom eight lines. SwiftUI's multiline head
/// truncation can keep the first wrapped lines instead of the newest words.
struct ChiefLiveReplyText: View {
    let text: String

    var body: some View {
        ChiefLiveReplyViewport {
            Text(ChiefMarkdownBold.attributed(text))
                .font(Typeface.body)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            // Measures the real eight-line height in this environment.
            Text(verbatim: "Ag\nAg\nAg\nAg\nAg\nAg\nAg\nAg")
                .font(Typeface.body)
                .fixedSize(horizontal: false, vertical: true)
                .hidden()
                .accessibilityHidden(true)
        }
        .clipped()
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Palette.chatIncomingBubble, in: .rect(cornerRadius: 18, style: .continuous))
        .frame(maxWidth: 300, alignment: .leading)
    }
}

/// A short reply keeps its natural bubble size. A long reply lays out at the available width
/// with unlimited height, then shows its bottom edge through a bounded viewport.
private struct ChiefLiveReplyViewport: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2, let text = subviews.first else { return .zero }
        let width = min(276, max(0, proposal.width ?? 276))
        let textProposal = ProposedViewSize(width: width, height: nil)
        let size = text.sizeThatFits(textProposal)
        let maxHeight = subviews[1].sizeThatFits(textProposal).height
        return CGSize(width: min(width, size.width), height: min(maxHeight, size.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: CGPoint(x: bounds.minX, y: bounds.maxY),
            anchor: .bottomLeading,
            proposal: ProposedViewSize(width: bounds.width, height: nil)
        )
    }
}

/// The one-line status: typing dots, the shimmering step text with its elapsed time, and a
/// chevron when there are details to expand.
struct ChiefLiveStatusLine: View {
    let activity: ChiefActivity
    let expanded: Bool
    let canExpand: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 8) {
                ChiefLiveTypingDots()
                // One TimelineView either way: the shimmer keeps its sweep when a time starts.
                TimelineView(ChiefStatusSchedule(ticks: Self.redrawSchedule(since: activity.since, now: .now))) { context in
                    ChiefShimmerText(text: ChiefLiveBubble.activityLine(ChiefLiveBubble.statusText(activity), since: activity.since, now: context.date))
                }
                if canExpand {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(Typeface.chatDisclosure)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 4)
            .contentShape(.rect)
        }
        .buttonStyle(.pressFill)
        .disabled(!canExpand)
        .accessibilityLabel(Text(verbatim: ChiefLiveBubble.statusText(activity)))
        .accessibilityHint(canExpand ? Text(expanded ? "Hides the details" : "Shows the details") : Text(verbatim: ""))
        .accessibilityIdentifier("chief.live.status")
    }

    /// When the line redraws for its elapsed time: once a second from `now` while it has one,
    /// never without.
    static func redrawSchedule(since: Date?, now: Date) -> PeriodicTimelineSchedule? {
        since == nil ? nil : .periodic(from: now, by: 1)
    }
}

/// The status line's schedule: `ticks`' entries, or with none only the moment it appears.
struct ChiefStatusSchedule: TimelineSchedule {
    let ticks: PeriodicTimelineSchedule?

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnySequence<Date> {
        guard let ticks else { return AnySequence(CollectionOfOne(startDate)) }
        return AnySequence(ticks.entries(from: startDate, mode: mode))
    }
}

/// The turn's thoughts and steps, oldest first, in a short scrolling list.
struct ChiefLiveDetails: View {
    let steps: [ChiefActivity.Step]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(steps) { step in
                    ChiefLiveDetailRow(step: step)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .frame(maxHeight: 220)
        .fixedSize(horizontal: false, vertical: true)
        .background(Palette.card, in: .rect(cornerRadius: 12, style: .continuous))
        .accessibilityIdentifier("chief.live.details")
    }
}

/// One detail: a thought's text, or a tool or note step.
struct ChiefLiveDetailRow: View {
    let step: ChiefActivity.Step

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol)
                .font(Typeface.chatStatus)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(Typeface.chatStepTitle)
                    .foregroundStyle(.secondary)
                if !step.text.isEmpty {
                    Text(verbatim: step.text)
                        .font(Typeface.chatStatus)
                        .foregroundStyle(.secondary)
                        .contextMenu {
                            Button("Copy", systemImage: "doc.on.doc") {
                                UIPasteboard.general.string = step.text
                                Haptics.copy()
                            }
                        }
                }
            }
            if step.isRunning {
                Spinner(.mini)
            }
        }
    }

    private var symbol: String {
        switch step.kind {
        case .thought: "brain"
        case .tool: "wrench.and.screwdriver"
        case .note: "info.circle"
        }
    }

    private var title: String {
        switch step.kind {
        case .thought: "Thought"
        case .tool: step.title.isEmpty ? "Tool" : step.title
        case .note: "Note"
        }
    }
}

/// Text with a light band sweeping across it (no sweep with Reduce Motion).
struct ChiefShimmerText: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let label = Text(verbatim: text)
            .font(Typeface.chatStatus)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        if reduceMotion {
            label
        } else {
            label.overlay {
                // A band half the text wide whose middle runs from -0.25 to 1.25 of the width:
                // it enters and leaves fully off the text. Only the band updates per frame.
                GeometryReader { proxy in
                    let width = proxy.size.width
                    LinearGradient(colors: [.clear, .white.opacity(0.7), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: width * 0.5)
                        .keyframeAnimator(initialValue: 0.0, repeating: true) { band, phase in
                            band.offset(x: -width * 0.5 + width * 1.5 * phase)
                        } keyframes: { _ in
                            LinearKeyframe(1.0, duration: Motion.shimmerPeriod)
                        }
                }
                .mask(label)
                .blendMode(.plusLighter)
            }
        }
    }
}

/// The three-dot typing indicator of the status line: a wave through the dots (each one's
/// opacity follows `sin(4t)`, a beat later than the one before), from a repeating keyframe
/// clock that starts over whenever the line appears. Still with Reduce Motion.
struct ChiefLiveTypingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// One period of `sin(4t)`.
    static let period = Double.pi / 2

    var body: some View {
        Group {
            if reduceMotion {
                ChiefLiveTypingDotsRow(t: nil)
            } else {
                ChiefLiveTypingDotsRow(t: 0).keyframeAnimator(initialValue: 0.0, repeating: true) { _, t in
                    ChiefLiveTypingDotsRow(t: t)
                } keyframes: { _ in
                    LinearKeyframe(Self.period, duration: Self.period)
                }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(Palette.chatIncomingBubble, in: .capsule)
        .accessibilityHidden(true)
        .accessibilityIdentifier("chief.live.typing")
    }
}

/// The three dots at clock `t` (nil: still, Reduce Motion).
struct ChiefLiveTypingDotsRow: View {
    let t: Double?

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<3) { index in
                Circle()
                    .fill(.secondary)
                    .frame(width: 6, height: 6)
                    .opacity(t.map { 0.35 + 0.65 * max(0, sin($0 * 4 - Double(index) * 0.8)) } ?? 0.7)
            }
        }
    }
}

/// The window frame of the live status line and its details (the only part of the overlay that
/// takes touches).
@MainActor
final class ChiefLiveHitArea {
    var rect: CGRect = .null
}

/// Holds the live overlay: touches inside ``ChiefLiveHitArea`` reach it, all others fall
/// through to the transcript under it.
final class ChiefLivePassthroughView: UIView {
    let hitArea: ChiefLiveHitArea

    init(hitArea: ChiefLiveHitArea) {
        self.hitArea = hitArea
        super.init(frame: .zero)
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard !hitArea.rect.isNull else { return false }
        return hitArea.rect.insetBy(dx: -4, dy: -6).contains(convert(point, to: nil))
    }
}
