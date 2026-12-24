#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

extension JoystickDirection {
    var heading: JoystickHeading {
        switch self {
        case .up: .up
        case .down: .down
        case .left: .left
        case .right: .right
        }
    }
}

/// What a joystick look draws from: the engine's state, or a pinned pose for captures.
struct JoystickPose: Equatable {
    var touching = false
    var gear = 0
    var heading: JoystickHeading?
    /// The thumb is drawn above the key row (`JoystickThumbOverlay`), so the face hides its own.
    var thumbFloats = false
}

/// The joystick's fills that are not `.primary`, as light-or-dark colors (`JoystickInk`). The dark
/// values are the ones the knob always drew on the dark row; the light ones are for a light terminal
/// theme, where the row's glass is light (`TerminalViewController.applyDockInterfaceStyle`) and a
/// white thumb was white on white (Aziz, 2026-12-22).
enum JoystickInk {
    /// The dot or cap under the finger: the key labels' ink, white on dark glass, near black on light.
    static let thumb = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.9) : UIColor(white: 0, alpha: 0.78) }
    /// A mark drawn on the thumb (the dragged thumb's arrow, the dial's notch): the thumb's opposite.
    static let onThumb = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0, alpha: 0.6) : UIColor(white: 1, alpha: 0.9) }
    /// The thumb's hairline edge.
    static let thumbEdge = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0, alpha: 0.16) : UIColor(white: 1, alpha: 0.3) }
    /// The wash over the circle while it drives the cursor.
    static let driveWash = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.15) : UIColor(white: 0, alpha: 0.08) }
}

/// The marks inside the joystick's 28 pt glass circle, one look per `JoystickLook`. Ink is
/// `.primary` like the key caps' labels, so the marks follow the row's light or dark glass; thumbs
/// are `JoystickInk.thumb`, the same ink as a filled dot.
struct JoystickFace: View {
    let look: JoystickLook
    let pose: JoystickPose

    private static let size = JoystickGeometry.circle
    private var spring: Animation? { Animation.spring(response: 0.28, dampingFraction: 0.7).unlessReduceMotion }

    var body: some View {
        ZStack {
            switch look {
            case .dot: dotFace
            case .chevrons: chevronsFace
            case .dial: dialFace
            case .knurl: knurlFace
            case .dpad: dpadFace
            case .stick: stickFace
            case .bloom: bloomFace
            }
        }
        .frame(width: Self.size, height: Self.size)
        // Today's dot hides at once when its thumb lifts off, as it always has.
        .animation(look == .dot ? nil : spring, value: pose)
    }

    // MARK: Looks

    private var dotFace: some View {
        JoystickThumb(diameter: 12, edge: false)
            .hiddenWhileFloating(pose.thumbFloats)
    }

    private var chevronsFace: some View {
        ZStack {
            ForEach(JoystickHeading.allCases, id: \.self) { heading in
                let lit = JoystickLook.emphasis(angle: heading.angle, direction: pose.heading)
                Chevron()
                    .stroke(Color.primary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    .frame(width: 3.2, height: 5.8)
                    .opacity(pose.heading == nil ? (pose.touching ? 0.85 : 0.6) : 0.22 + 0.78 * lit)
                    .placed(angle: heading.angle, radius: 10 + lit * 1.2)
            }
            JoystickThumb(diameter: 9).hiddenWhileFloating(pose.thumbFloats)
        }
    }

    private var dialFace: some View {
        let ticks = 12
        let reach = [0.0, 0.99, 0.66, 0.33][min(pose.gear, 3)]
        return ZStack {
            // visible-only: 12 fixed tick marks on a 28 pt dial, not a list.
            ForEach(0..<ticks, id: \.self) { index in
                let angle = Double(index) / Double(ticks) * 2 * .pi
                let cardinal = index % 3 == 0
                let lit = pose.gear > 0 && JoystickLook.emphasis(angle: angle, direction: pose.heading) >= reach
                Capsule()
                    .fill(Color.primary)
                    .frame(width: cardinal ? 3.2 : 2.2, height: cardinal ? 1.3 : 1)
                    .opacity(lit ? 1 : (cardinal ? 0.5 : 0.28))
                    .placed(angle: angle, radius: 12.3)
            }
            ZStack {
                JoystickThumb(diameter: 17)
                Capsule()
                    .fill(Color(uiColor: JoystickInk.onThumb))
                    .frame(width: 1.6, height: 5)
                    .offset(y: -4.6)
            }
            .rotationEffect(.radians(Self.notchTurn(pose.heading)))
            .scaleEffect(pose.touching && pose.gear == 0 ? 0.92 : 1)
        }
    }

    private var knurlFace: some View {
        let ridges = 24
        return ZStack {
            // visible-only: 24 fixed ridges on a 28 pt ring, not a list.
            ForEach(0..<ridges, id: \.self) { index in
                let angle = Double(index) / Double(ridges) * 2 * .pi
                let lit = JoystickLook.emphasis(angle: angle, direction: pose.heading)
                Capsule()
                    .fill(Color.primary)
                    .frame(width: 3.4, height: 1)
                    .opacity((pose.touching ? 0.45 : 0.32) + 0.6 * lit)
                    .placed(angle: angle, radius: 11.4)
            }
            JoystickThumb(diameter: 9).hiddenWhileFloating(pose.thumbFloats)
        }
    }

    private var dpadFace: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 2, style: .continuous).fill(Color.primary.opacity(0.16)).frame(width: 7, height: 21)
            RoundedRectangle(cornerRadius: 2, style: .continuous).fill(Color.primary.opacity(0.16)).frame(width: 21, height: 7)
            if let heading = pose.heading {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Color.primary.opacity(0.28))
                    .frame(width: 10.5, height: 7)
                    .placed(angle: heading.angle, radius: 5.25)
            }
            ForEach(JoystickHeading.allCases, id: \.self) { heading in
                let lit = JoystickLook.emphasis(angle: heading.angle, direction: pose.heading)
                Arrowhead()
                    .fill(Color.primary)
                    .frame(width: 2.8, height: 4)
                    .opacity(pose.heading == nil ? 0.7 : 0.35 + 0.65 * lit)
                    .placed(angle: heading.angle, radius: 7.6)
            }
            JoystickThumb(diameter: 5, edge: false).hiddenWhileFloating(pose.thumbFloats)
        }
    }

    private var stickFace: some View {
        ZStack {
            // The well the stick sits in.
            Circle()
                .fill(Color.primary.opacity(pose.touching ? 0.2 : 0.13))
                .frame(width: 23, height: 23)
            StickCap()
                .scaleEffect(pose.touching ? 0.94 : 1)
                .hiddenWhileFloating(pose.thumbFloats)
        }
    }

    private var bloomFace: some View {
        ZStack {
            ForEach(JoystickHeading.allCases, id: \.self) { heading in
                let lit = JoystickLook.emphasis(angle: heading.angle, direction: pose.heading)
                ZStack {
                    Circle()
                        .fill(Color.primary)
                        .frame(width: 2, height: 2)
                        .opacity(pose.touching ? 0 : 0.5)
                    Chevron()
                        .stroke(Color.primary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .frame(width: 3.2, height: 5.8)
                        .scaleEffect(pose.touching ? 1 : 0.2)
                        .opacity(pose.touching ? (pose.heading == nil ? 0.9 : 0.3 + 0.7 * lit) : 0)
                }
                .placed(angle: heading.angle, radius: pose.touching ? 10.5 + lit : 11.6)
            }
            JoystickThumb(diameter: 12, edge: false).hiddenWhileFloating(pose.thumbFloats)
        }
    }

    /// The dial's notch, up at rest, turned to the drag.
    static func notchTurn(_ heading: JoystickHeading?) -> Double {
        guard let heading else { return 0 }
        // Right a quarter turn, down a half, left a quarter back: never the long way round.
        let turn = heading.angle + .pi / 2
        return turn > .pi + 0.01 ? turn - 2 * .pi : turn
    }
}

/// The dot or cap that rides under the finger: white on the dark row, dark on the light one.
struct JoystickThumb: View {
    let diameter: CGFloat
    /// A hairline edge around the thumb.
    var edge = true

    var body: some View {
        Circle()
            .fill(Color(uiColor: JoystickInk.thumb))
            .overlay(Circle().strokeBorder(Color(uiColor: JoystickInk.thumbEdge).opacity(edge ? 1 : 0), lineWidth: 0.5))
            .frame(width: diameter, height: diameter)
    }
}

/// The thumbstick's domed, dished cap.
struct StickCap: View {
    var body: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [.white, Color(white: 0.8)], center: UnitPoint(x: 0.38, y: 0.32),
                                     startRadius: 0, endRadius: 11))
            Circle()
                .strokeBorder(Color.black.opacity(0.18), lineWidth: 0.5)
            // The dish a thumb rests in.
            Circle()
                .fill(LinearGradient(colors: [Color.black.opacity(0.12), .clear], startPoint: .top, endPoint: .bottom))
                .overlay(Circle().strokeBorder(Color.black.opacity(0.1), lineWidth: 0.6))
                .frame(width: 11, height: 11)
        }
        .frame(width: 18, height: 18)
        .shadow(color: .black.opacity(0.3), radius: 1.5, y: 1)
    }
}

/// A chevron pointing right in its rect.
struct Chevron: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        return path
    }
}

/// A filled arrowhead pointing right in its rect.
struct Arrowhead: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

private extension View {
    /// Hides the face's thumb while `JoystickThumbOverlay` draws it, swapped at once: faded with
    /// the face's spring, the circle sat empty for a moment after the floating thumb went (a
    /// blink), and showed two thumbs on touch (Aziz, 2026-12-18).
    func hiddenWhileFloating(_ floats: Bool) -> some View {
        opacity(floats ? 0 : 1).animation(nil, value: floats)
    }

    /// Turns a mark drawn pointing right to `angle` and moves it `radius` out from the center.
    func placed(angle: Double, radius: CGFloat) -> some View {
        rotationEffect(.radians(angle))
            .offset(x: cos(angle) * radius, y: sin(angle) * radius)
    }
}
#endif
