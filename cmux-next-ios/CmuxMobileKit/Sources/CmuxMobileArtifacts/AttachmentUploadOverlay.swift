#if os(iOS)
import CmuxMobileDesign
import CmuxMobileTransport
import SwiftUI

/// Draws a composer attachment's upload over its thumbnail, as ChatGPT's composer does:
/// dimmed and softly blurred while it uploads, with a ring filling from the link's real
/// progress (a tap stops it); a failed or cancelled upload keeps the dim with a Retry glyph
/// (a tap sends it again); a finished one fills the ring, shows a check, and clears.
///
/// On a file's icon (`blursContent` false) the ring takes the icon's place instead, drawn in the
/// chip's own ink: a glyph under a ring and a stop square read as two icons in one small tile.
/// The icon fades back when the upload lands.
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

    /// The ring's and glyphs' colour: white on a dimmed photo, the chip's text colour where the
    /// ring replaces a file's icon.
    private var ink: Color { blursContent ? .white : .primary }

    public func body(content: Content) -> some View {
        content
            .blur(radius: covered && blursContent && !reduceMotion ? 3 : 0, opaque: true)
            // A file's icon gives its place to the ring, and comes back when the upload lands.
            .opacity(covered && !blursContent ? 0 : 1)
            .scaleEffect(covered && !blursContent && !reduceMotion ? 0.6 : 1)
            .overlay {
                if covered {
                    ZStack {
                        if blursContent { Rectangle().fill(.black.opacity(0.38)) }
                        control
                    }
                    .clipShape(.rect(cornerRadius: cornerRadius, style: .continuous))
                    .transition(reduceMotion || blursContent ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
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
                    UploadRing(fraction: phase?.fraction.map { _ in shownFraction }, spins: !reduceMotion, ink: ink)
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(ink)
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
                    .foregroundStyle(phase == .cancelled ? ink : .white)
                    .frame(width: 28, height: 28)
                    .background(phase == .cancelled ? ink.opacity(blursContent ? 0.22 : 0.12) : Color.red.opacity(0.85), in: .circle)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .transition(.opacity)
        case .done?:
            ZStack {
                UploadRing(fraction: 1, spins: false, ink: ink)
                if settle == .checked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(ink)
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
        case .waiting?: String(localized: "Waiting to upload", bundle: .module)
        case .uploading?: String(localized: "Uploading, \(Int(((phase?.fraction ?? 0) * 100).rounded())) percent", bundle: .module)
        case .failed(let message)?: String(format: String(localized: "mobile.artifacts.uploadFailedReason", defaultValue: "Upload failed: %@", bundle: .module), message)
        case .cancelled?: String(localized: "Upload cancelled", bundle: .module)
        case .done?, nil: ""
        }
    }
}

/// The ring: a faint track and, with a fraction, an arc from 12 o'clock filling clockwise;
/// without one a short arc that turns (still under Reduce Motion).
struct UploadRing: View {
    var fraction: Double?
    var spins: Bool
    var ink: Color = .white
    var diameter: CGFloat = 26
    var lineWidth: CGFloat = 2.5

    var body: some View {
        ZStack {
            Circle().stroke(ink.opacity(0.25), lineWidth: lineWidth)
            if let fraction {
                Circle()
                    .trim(from: 0, to: max(0.02, fraction))
                    .stroke(ink, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            } else {
                TimelineView(.animation(paused: !spins)) { context in
                    let turn = spins ? context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) : 0
                    Circle()
                        .trim(from: 0, to: 0.25)
                        .stroke(ink, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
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
                    Button(String(localized: "Cancel upload", bundle: .module), action: cancel)
                }
                if phase == .cancelled || AttachmentUploadModifier.failureMessage(phase) != nil {
                    // retry-prompt-ok: shown only for an upload the person cancelled (sending it again is
                    // their call) or one still failing past the quiet bound, which retries by itself anyway.
                    Button(String(localized: "Retry upload", bundle: .module), action: retry)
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
            return String(format: String(localized: "mobile.artifacts.bytesOf", defaultValue: "%1$@ of %2$@", bundle: .module), Int64(sent).formatted(style), Int64(total).formatted(style))
        case .waiting?:
            return byteCount.map { String(format: String(localized: "mobile.artifacts.waitingBytes", defaultValue: "Waiting… %@", bundle: .module), Int64($0).formatted(style)) } ?? String(localized: "Waiting…", bundle: .module)
        case .failed?:
            return String(localized: "Upload failed", bundle: .module)
        case .cancelled?:
            return String(localized: "Cancelled", bundle: .module)
        case .done?, nil:
            return byteCount.map { Int64($0).formatted(style) }
        }
    }
}
#endif
