#if os(iOS)
import CmuxMobileDesign
import CmuxMobileTransport
import SwiftUI

/// Draws a composer attachment's upload over its thumbnail, as ChatGPT's composer does:
/// dimmed and softly blurred while it uploads, with a ring filling from the link's real
/// progress (a tap stops it); a failed or cancelled upload keeps the dim with a Retry glyph
/// (a tap sends it again); a finished one fills the ring, shows a check, and clears.
///
/// It only overlays and blurs: the thumbnail's frame never changes, so the strip does not move
/// between phases. With Reduce Motion on, phases cross-fade and the waiting ring stands still.
public struct AttachmentUploadModifier: ViewModifier {
    public var phase: AttachmentUploadPhase?
    public var cornerRadius: CGFloat
    /// Blurs the content under the dim (a photo); a file's icon stays sharp.
    public var blursContent: Bool
    public var cancel: () -> Void
    public var retry: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The settle after `.done`: the ring fills, the check shows, then the overlay clears.
    @State private var settle: Settle = .none
    /// The ring's fill as drawn: follows the phase's fraction on a short spring, so a jump of
    /// several percent eases instead of snapping.
    @State private var shownFraction: Double = 0

    enum Settle { case none, filling, checked, cleared }

    public init(phase: AttachmentUploadPhase?, cornerRadius: CGFloat = 12, blursContent: Bool = true,
                cancel: @escaping () -> Void, retry: @escaping () -> Void) {
        self.phase = phase
        self.cornerRadius = cornerRadius
        self.blursContent = blursContent
        self.cancel = cancel
        self.retry = retry
    }

    /// Whether anything is drawn over the content.
    private var covered: Bool {
        guard let phase else { return false }
        switch phase {
        case .done: return settle == .filling || settle == .checked
        default: return true
        }
    }

    public func body(content: Content) -> some View {
        content
            .blur(radius: covered && blursContent && !reduceMotion ? 3 : 0, opaque: true)
            .overlay {
                if covered {
                    ZStack {
                        Rectangle().fill(.black.opacity(0.38))
                        control
                    }
                    .clipShape(.rect(cornerRadius: cornerRadius, style: .continuous))
                    .transition(.opacity)
                    // The chip is one element for VoiceOver: it says the phase and offers Cancel
                    // and Retry as actions (``attachmentUploadAccessibility``), so this drawn
                    // control stays out of the tree.
                    .accessibilityHidden(true)
                }
            }
            .animation(reduceMotion ? .linear(duration: 0.15) : .cmuxMobileSnappy, value: covered)
            .onChange(of: phase, initial: true) { old, new in phaseChanged(from: old, to: new) }
    }

    @ViewBuilder private var control: some View {
        switch phase {
        case .waiting?, .uploading?:
            Button(action: cancel) {
                ZStack {
                    UploadRing(fraction: phase?.fraction.map { _ in shownFraction }, spins: !reduceMotion)
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(.white)
                        .frame(width: 8, height: 8)
                }
                .frame(width: 44, height: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

        case .failed?, .cancelled?:
            Button(action: retry) {
                Image(systemName: phase == .cancelled ? "arrow.clockwise" : "exclamationmark.arrow.circlepath")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(phase == .cancelled ? Color.white.opacity(0.22) : Color.red.opacity(0.85), in: .circle)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .transition(.opacity)
        case .done?:
            ZStack {
                UploadRing(fraction: 1, spins: false)
                if settle == .checked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.4).combined(with: .opacity))
                }
            }
            .accessibilityHidden(true)
        case nil:
            EmptyView()
        }
    }

    private func phaseChanged(from old: AttachmentUploadPhase?, to new: AttachmentUploadPhase?) {
        switch new {
        case .uploading?:
            let target = new?.fraction ?? 0
            if reduceMotion { shownFraction = target } else {
                withAnimation(.linear(duration: 0.2)) { shownFraction = target }
            }
            settle = .none
        case .waiting?:
            shownFraction = 0
            settle = .none
        case .done?:
            // Only an upload seen running settles; an attachment that was ready at once (an image
            // that goes inside the message, a draft restored) shows nothing.
            guard old?.isActive == true else {
                settle = .cleared
                return
            }
            settle = .filling
            let fill = reduceMotion ? Animation.linear(duration: 0.12) : .easeOut(duration: 0.22)
            withAnimation(fill) { shownFraction = 1 } completion: {
                withAnimation(reduceMotion ? .linear(duration: 0.12) : .spring(duration: 0.3, bounce: 0.4)) {
                    settle = .checked
                } completion: {
                    withAnimation(.easeOut(duration: reduceMotion ? 0.15 : 0.25).delay(reduceMotion ? 0 : 0.35)) {
                        settle = .cleared
                    }
                }
            }
        default:
            settle = .none
        }
    }

    static func failureMessage(_ phase: AttachmentUploadPhase?) -> String? {
        guard case .failed(let message)? = phase else { return nil }
        return message
    }

    /// The chip's accessibility value: its upload's phase (UI tests read it too).
    static func accessibilityValueString(_ phase: AttachmentUploadPhase?) -> String {
        switch phase {
        case .waiting?: String(localized: "Waiting to upload")
        case .uploading?: String(localized: "Uploading, \(Int(((phase?.fraction ?? 0) * 100).rounded())) percent")
        case .failed(let message)?: String(localized: "Upload failed: \(message)")
        case .cancelled?: String(localized: "Upload cancelled")
        case .done?, nil: ""
        }
    }
}

/// The ring: a faint track and, with a fraction, an arc from 12 o'clock filling clockwise;
/// without one a short arc that turns (still under Reduce Motion).
struct UploadRing: View {
    var fraction: Double?
    var spins: Bool
    var diameter: CGFloat = 26
    var lineWidth: CGFloat = 2.5

    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.3), lineWidth: lineWidth)
            if let fraction {
                Circle()
                    .trim(from: 0, to: max(0.02, fraction))
                    .stroke(.white, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            } else {
                TimelineView(.animation(paused: !spins)) { context in
                    let turn = spins ? context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) : 0
                    Circle()
                        .trim(from: 0, to: 0.25)
                        .stroke(.white, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                        .rotationEffect(.degrees(-90 + turn * 360))
                }
            }
        }
        .frame(width: diameter, height: diameter)
    }
}

extension View {
    /// A composer attachment chip's upload for VoiceOver and UI tests, set on the chip's one
    /// accessibility element: its value says the phase, and Cancel upload or Retry upload are its
    /// actions while they apply.
    public func attachmentUploadAccessibility(_ phase: AttachmentUploadPhase?, cancel: @escaping () -> Void,
                                              retry: @escaping () -> Void) -> some View {
        accessibilityValue(Text(AttachmentUploadModifier.accessibilityValueString(phase)))
            .accessibilityActions {
                if phase?.isActive == true {
                    Button(String(localized: "Cancel upload"), action: cancel)
                }
                if phase == .cancelled || AttachmentUploadModifier.failureMessage(phase) != nil {
                    // retry-prompt-ok: shown only for an upload the person cancelled (sending it again is
                    // their call) or one still failing past the quiet bound, which retries by itself anyway.
                    Button(String(localized: "Retry upload"), action: retry)
                }
            }
    }

    /// ``AttachmentUploadModifier`` over this thumbnail.
    public func attachmentUpload(_ phase: AttachmentUploadPhase?, cornerRadius: CGFloat = 12, blursContent: Bool = true,
                                 cancel: @escaping () -> Void, retry: @escaping () -> Void) -> some View {
        modifier(AttachmentUploadModifier(phase: phase, cornerRadius: cornerRadius, blursContent: blursContent,
                                          cancel: cancel, retry: retry))
    }
}

/// "1.2 of 4.5 MB" for an upload on its way, the size alone otherwise: one line of the same
/// height in every phase, so a file chip's label never moves.
public enum AttachmentUploadText {
    public static func detail(_ phase: AttachmentUploadPhase?, byteCount: Int?) -> String? {
        let style = ByteCountFormatStyle(style: .file)
        switch phase {
        case .uploading(let sent, let total)?:
            return String(localized: "\(Int64(sent).formatted(style)) of \(Int64(total).formatted(style))")
        case .waiting?:
            return byteCount.map { String(localized: "Waiting… \(Int64($0).formatted(style))") } ?? String(localized: "Waiting…")
        case .failed?:
            return String(localized: "Upload failed")
        case .cancelled?:
            return String(localized: "Cancelled")
        case .done?, nil:
            return byteCount.map { Int64($0).formatted(style) }
        }
    }
}
#endif
