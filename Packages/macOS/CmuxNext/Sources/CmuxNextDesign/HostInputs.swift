import AppKit

/// RFD 0216 adoption 11: the one density input and the one accessibility input the host owns, read
/// from one place by every surface. Pages get them as `data-cmux-density` and `data-cmux-a11y` on
/// `<html>` (``WebTheme``); native (AppKit) views from ``HostInputs/environment``, the one value
/// every view reads instead of asking `NSWorkspace` and `DesignSettings` itself (SwiftUI
/// `controlSize`'s model, VS Code's body classes; cmux-next is AppKit, so not a SwiftUI
/// `EnvironmentValues` entry). Per-component density enums become a function of ``density`` as each
/// family moves over.
///
/// Behind `experiments.hostInputs`, off by default: off, ``current(design:accessibility:)`` is nil, no
/// page gets either attribute and ``environment`` is ``off``, so nothing draws differently.
public struct HostInputs: Equatable, Sendable {
    /// The macOS display accessibility options the host reads.
    public struct Accessibility: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        /// Increase Contrast.
        public static let contrast = Accessibility(rawValue: 1 << 0)
        /// Reduce Transparency.
        public static let reduceTransparency = Accessibility(rawValue: 1 << 1)
        /// Differentiate Without Color.
        public static let differentiateWithoutColor = Accessibility(rawValue: 1 << 2)

        /// Each option's name in `data-cmux-a11y`, in this order.
        static let names: [(Accessibility, String)] = [
            (.contrast, "contrast"),
            (.reduceTransparency, "reduce-transparency"),
            (.differentiateWithoutColor, "differentiate-without-color"),
        ]

        /// The system's options now.
        @MainActor public static var system: Accessibility {
            let workspace = NSWorkspace.shared
            var options: Accessibility = []
            if workspace.accessibilityDisplayShouldIncreaseContrast { options.insert(.contrast) }
            if workspace.accessibilityDisplayShouldReduceTransparency { options.insert(.reduceTransparency) }
            if workspace.accessibilityDisplayShouldDifferentiateWithoutColor { options.insert(.differentiateWithoutColor) }
            return options
        }

        /// `data-cmux-a11y`: the names of the options that are on, space-separated (CSS reads one with
        /// `[data-cmux-a11y~="contrast"]`), or `none`.
        public var attribute: String {
            let on = Self.names.filter { contains($0.0) }.map(\.1)
            return on.isEmpty ? "none" : on.joined(separator: " ")
        }
    }

    /// The `experiments.*` switch this rides behind.
    public static let experiment = "hostInputs"

    /// `appearance.density`'s id (``DensityTokens/id``): `data-cmux-density`.
    public let density: String
    /// The display accessibility options that are on.
    public let accessibility: Accessibility

    public init(density: String, accessibility: Accessibility) {
        self.density = density
        self.accessibility = accessibility
    }

    /// What the environment holds while the switch is off: the default density, no options.
    public static let off = HostInputs(density: DensityTokens.compact.id, accessibility: [])

    /// The inputs to send now, or nil while `experiments.hostInputs` is off.
    @MainActor
    public static func current(design: DesignSettings = .shared, accessibility: Accessibility? = nil) -> HostInputs? {
        guard design.experiment(experiment) else { return nil }
        return HostInputs(density: design.densityTokens.id, accessibility: accessibility ?? .system)
    }

    /// What native views read: ``current(design:accessibility:)``, or ``off`` while the switch is off.
    @MainActor public static var environment: HostInputs { current() ?? .off }
}
