import AppKit
import SwiftUI

nonisolated enum LabAppearanceMode: Int, CaseIterable, Identifiable, Sendable {
    case system = 0
    case light = 1
    case dark = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

/// The lab's motion: critically damped springs, so a send during a send retargets with no bounce.
nonisolated enum LabMotion {
    /// Bubbles, receipts and step changes.
    static let snap = Animation.spring(response: 0.26, dampingFraction: 1.0)
    /// A reply landing and the live area collapsing.
    static let settle = Animation.spring(response: 0.34, dampingFraction: 1.0)
    /// Hover and press.
    static let quick = Animation.easeOut(duration: 0.14)
}

nonisolated enum LabPalette {
    // theme-fixed: iMessage outgoing bubble blue (matches HomeThemePalette.messagesBlue)
    static let iMessageBlue = Color(red: 2.0 / 255.0, green: 132.0 / 255.0, blue: 254.0 / 255.0)

    static func incomingBubbleFill(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.065)
    }

    static func subtleSurface(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.045)
    }

    static func hairline(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.08)
    }

    static func canvas(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(nsColor: NSColor(srgbRed: 0.105, green: 0.108, blue: 0.116, alpha: 1))
                             : Color(nsColor: NSColor(srgbRed: 0.978, green: 0.980, blue: 0.986, alpha: 1))
    }

    static func chrome(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(nsColor: NSColor(srgbRed: 0.132, green: 0.136, blue: 0.146, alpha: 1))
                             : Color(nsColor: NSColor(srgbRed: 0.950, green: 0.953, blue: 0.962, alpha: 1))
    }

    /// An opaque chip that sits over a bubble's edge.
    static func chip(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(nsColor: NSColor(srgbRed: 0.185, green: 0.190, blue: 0.202, alpha: 1))
                             : Color.white
    }

    /// The primary button: the label color, with the canvas as its text.
    static func primaryButtonFill(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.92) : Color.black.opacity(0.86)
    }

    static func primaryButtonText(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.black.opacity(0.88) : Color.white
    }
}
