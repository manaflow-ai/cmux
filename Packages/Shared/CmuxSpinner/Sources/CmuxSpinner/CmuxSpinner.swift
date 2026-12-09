#if canImport(SwiftUI)
public import SwiftUI

/// The spinner in SwiftUI, in place of an indeterminate `ProgressView()`: ``CmuxSpinnerView`` at a
/// side from `size`, or else from the control size (mini 10, small 14, regular 20, large 28 pt; the
/// ``CmuxSpinnerScale`` inline, small and large sides), in `tint` (secondary label ink, the theme's
/// `label2`, unless set), in its role's style (``CmuxSpinnerRole``) unless `style` names one, moving
/// while shown. With a `label`, the label sits under it in secondary ink, as `ProgressView("…")` drew it.
public struct CmuxSpinner: View {
    private let size: CGFloat?
    private let tint: Color?
    private let label: Text?
    private let style: CmuxSpinnerStyle?
    private let role: CmuxSpinnerRole
    @Environment(\.controlSize) private var controlSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.cmuxSpinnerDrawsStill) private var still
    /// The DEV switches (`ui.spinner` and `ui.spinner.<role>`), read so a flip redraws every spinner
    /// on screen at once.
    @AppStorage(CmuxSpinnerStyle.switchKey) private var everywhere: String = CmuxSpinnerStyle.automatic
    @AppStorage private var roleValue: String

    /// - Parameters:
    ///   - size: The side in points; nil follows the environment's control size.
    ///   - tint: The ink; nil is secondary label ink. The `.tint(_:)` modifier is not read, so pass it here.
    ///   - label: Words under the spinner (what is loading), or none.
    ///   - role: What it waits for, which picks its style; nil is ``CmuxSpinnerRole/page`` with a
    ///     label and ``CmuxSpinnerRole/inline`` without one.
    ///   - style: A fixed style (the spinner lab); nil follows the role.
    public init(size: CGFloat? = nil, tint: Color? = nil, label: Text? = nil, role: CmuxSpinnerRole? = nil,
                style: CmuxSpinnerStyle? = nil) {
        self.size = size
        self.tint = tint
        self.label = label
        self.style = style
        let role = role ?? (label == nil ? .inline : .page)
        self.role = role
        _roleValue = AppStorage(wrappedValue: "", role.switchKey)
    }

    /// A spinner at one of the scale's sides.
    public init(_ scale: CmuxSpinnerScale, tint: Color? = nil, label: Text? = nil, role: CmuxSpinnerRole? = nil,
                style: CmuxSpinnerStyle? = nil) {
        self.init(size: CGFloat(scale.side), tint: tint, label: label, role: role, style: style)
    }

    /// The side a control size gives.
    public static func side(for controlSize: ControlSize) -> CGFloat {
        switch controlSize {
        case .mini: 10
        case .small: CGFloat(CmuxSpinnerScale.inline.side)
        case .large, .extraLarge: CGFloat(CmuxSpinnerScale.large.side)
        default: CGFloat(CmuxSpinnerScale.small.side)
        }
    }

    private var resolvedStyle: CmuxSpinnerStyle {
        style ?? CmuxSpinnerStyle.resolve(role: role, everywhere: everywhere, roleValue: roleValue)
    }

    public var body: some View {
        let side = size ?? Self.side(for: controlSize)
        if let label {
            VStack(spacing: 8) {
                spinner(side).frame(width: side, height: side).accessibilityHidden(true)
                label.foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        } else {
            spinner(side).frame(width: side, height: side)
        }
    }

    /// The moving spinner; in a still picture (`ImageRenderer`, which draws a UIKit or AppKit view
    /// as a yellow square with a red sign) the same style at rest, drawn in SwiftUI.
    @ViewBuilder private func spinner(_ side: CGFloat) -> some View {
        if still {
            CmuxSpinnerStill(style: resolvedStyle, side: side, ink: tint ?? Color.secondary)
        } else {
            Host(side: side, tint: tint, reduceMotion: reduceMotion, style: resolvedStyle)
        }
    }
}

extension EnvironmentValues {
    /// The view is drawn once into a still picture (`ImageRenderer`): a spinner draws its arc at
    /// rest in SwiftUI, not its UIKit or AppKit view, which the picture would show as the system's
    /// cannot-draw mark. Set with the rest of a still picture's environment (the iPhone app's
    /// `View.stillDrawing(containerWidth:)`).
    @Entry public var cmuxSpinnerDrawsStill = false
}

#if canImport(UIKit)
extension CmuxSpinner {
    private struct Host: UIViewRepresentable {
        let side: CGFloat
        let tint: Color?
        let reduceMotion: Bool
        let style: CmuxSpinnerStyle

        func makeUIView(context: Context) -> CmuxSpinnerView {
            let view = CmuxSpinnerView(side: side, style: style)
            view.startAnimating()
            return view
        }

        func updateUIView(_ view: CmuxSpinnerView, context: Context) {
            view.side = side
            view.style = style
            view.reducesMotion = reduceMotion
            view.tintColor = tint.map { UIColor($0) } ?? .secondaryLabel
        }
    }
}
#elseif canImport(AppKit)
extension CmuxSpinner {
    private struct Host: NSViewRepresentable {
        let side: CGFloat
        let tint: Color?
        let reduceMotion: Bool
        let style: CmuxSpinnerStyle

        func makeNSView(context: Context) -> CmuxSpinnerView {
            let view = CmuxSpinnerView(side: side, style: style)
            view.startAnimation()
            return view
        }

        func updateNSView(_ view: CmuxSpinnerView, context: Context) {
            view.side = side
            view.style = style
            view.reducesMotion = reduceMotion
            view.tint = tint.map { NSColor($0) } ?? .secondaryLabelColor
        }
    }
}
#endif
#endif
