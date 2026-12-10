#if os(iOS)
import AVFoundation
import CmuxMobileDesign
import SwiftUI
import UIKit

/// A Mac phone tab's simulator, streamed like a browser tab (the same model,
/// media lane and visibility handling): its frames shown whole, every finger
/// on them a touch on the simulator at 0...1 of its screen (taps, drags,
/// scrolls and long presses all are), the keyboard typing into it, and Home,
/// the App Switcher, Lock and the keyboard in an accessory bar. While the
/// keyboard is up the screen shrinks, with the keyboard's own motion, into the
/// space between the top and the accessory bar riding on the keyboard.
public struct StreamedSimulatorPage: View {
    let model: StreamedBrowserModel
    var insets: EdgeInsets
    /// The software keyboard's height from the screen's bottom (0 when hidden).
    var keyboard: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public static let unavailableText = String(localized: "Simulators aren't available from this Mac.")

    public init(model: StreamedBrowserModel, insets: EdgeInsets, keyboard: CGFloat = 0) {
        self.model = model
        self.insets = insets
        self.keyboard = keyboard
    }

    /// The page's bottom inset: the toolbar's, or with the keyboard up the keyboard and the accessory bar on it.
    nonisolated static func bottomInset(rest: CGFloat, keyboard: CGFloat) -> CGFloat {
        keyboard > 0 ? keyboard + StreamedSimulatorAccessory.height : rest
    }

    public var body: some View {
        ZStack {
            SimulatorSurface(model: model)
                .accessibilityIdentifier("simulator.stream")
            if model.phase == .unavailable {
                retryStatus(Self.unavailableText)
            } else if case let .waiting(reason) = model.phase {
                if model.canReopen {
                    VStack(spacing: 10) {
                        Text(reason).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        RetryButton(action: retry).accessibilityIdentifier("simulator.retry")
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .glassEffect(.regular, in: .rect(cornerRadius: 18))
                } else {
                    retryStatus(reason)
                }
            } else if model.phase == .connecting {
                status(String(localized: "Opening the simulator on your Mac…"))
            }
            if StreamedBrowserOverlay.enabled {
                // Top left: the accessory bar (Home, Lock, keyboard) sits at the bottom.
                StreamedBrowserOverlay(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .allowsHitTesting(false)
            }
        }
        .padding(.top, insets.top)
        .padding(.bottom, Self.bottomInset(rest: insets.bottom, keyboard: keyboard))
        // The keyboard's value changes inside its own animation; this keeps the shrink smooth
        // when it does not (a hardware keyboard detached, a size class change).
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: keyboard)
        // Between the screen's side insets (iPhone Duo's vertical bar); the black runs under it.
        .padding(.leading, insets.leading)
        .padding(.trailing, insets.trailing)
        .background(Color.black)
        // The simulator page is black in both appearances: its status and Retry draw dark.
        .environment(\.colorScheme, .dark)
        .onAppear {
            model.setVisible(true)
            model.reconnect()
        }
        .onDisappear { model.setVisible(false) }
    }

    func retry() async { model.reopen() }

    private func retryStatus(_ text: String) -> some View {
        VStack {
            Text(text).font(.footnote).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            RetryButton(action: retry).accessibilityIdentifier("simulator.retry")
        }
        .padding(.horizontal, 16)
    }

    private func status(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The row above the toolbar on a simulator tab: Home, the App Switcher, Lock and the keyboard.
public struct StreamedSimulatorAccessory: View {
    let model: StreamedBrowserModel
    /// The row's height: a 44 pt button and 6 pt above and below.
    nonisolated public static let height: CGFloat = 56

    public init(model: StreamedBrowserModel) { self.model = model }

    public var body: some View {
        HStack(spacing: 12) {
            button("Home", "circle", "home") { model.pressButton("home") }
            // The recent apps' cards (iOS has no button for it: the Mac presses Home twice).
            button("App Switcher", "square.stack", "appSwitcher") { model.pressButton("app-switch") }
            button("Lock", "lock", "lock") { model.pressButton("lock") }
            button(model.wantsKeyboard ? "Hide Keyboard" : "Keyboard",
                   model.wantsKeyboard ? "keyboard.chevron.compact.down" : "keyboard", "keyboard") {
                model.wantsKeyboard.toggle()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        // Nothing to press until the simulator streams: the buttons dim while it connects or failed.
        .disabled(model.phase != .live)
    }

    private func button(_ title: String, _ symbol: String, _ id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.cmuxPressGlass)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(title)
        .accessibilityIdentifier("simulator.\(id)")
    }
}

struct SimulatorSurface: UIViewRepresentable {
    let model: StreamedBrowserModel

    func makeUIView(context: Context) -> SimulatorStreamView { SimulatorStreamView(model: model) }

    func updateUIView(_ view: SimulatorStreamView, context: Context) {
        if model.wantsKeyboard, !view.isFirstResponder {
            view.becomeFirstResponder()
        } else if !model.wantsKeyboard, view.isFirstResponder {
            view.resignFirstResponder()
        }
    }
}

/// Shows the decoder's layer (aspect fit) and sends each finger on the
/// picture as a simulator touch. Raw touches, not gesture recognizers: the
/// simulator itself tells a tap from a drag, a scroll or a long press.
final class SimulatorStreamView: UIView, UIKeyInput {
    let model: StreamedBrowserModel
    private let video: AVSampleBufferDisplayLayer
    /// The one finger being sent (the simulator takes one touch at a time from here).
    private var finger: UITouch?
    /// Where a finger the back swipe is deciding about went down, not sent yet.
    private var heldDown: CGPoint?

    init(model: StreamedBrowserModel) {
        self.model = model
        video = model.decoder.layer
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = false
        video.removeFromSuperlayer()
        layer.addSublayer(video)
        isAccessibilityElement = true
        accessibilityTraits = .allowsDirectInteraction
        accessibilityIdentifier = "simulator.screen"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Inside a UIKit animation (the keyboard's), the picture resizes with it; otherwise at once.
        let duration = UIView.inheritedAnimationDuration
        CATransaction.begin()
        if duration > 0 {
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        video.frame = bounds
        CATransaction.commit()
        model.layout(points: bounds.size, screenScale: Double(window?.screen.scale ?? traitCollection.displayScale))
    }

    /// A point in this view as 0...1 of the simulator's screen (the picture is aspect fit), clamped.
    func normalized(_ point: CGPoint) -> CGPoint {
        StreamedBrowserModel.normalized(point, in: bounds.size,
                                        picture: CGSize(width: Int(model.meter.width), height: Int(model.meter.height)))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard finger == nil, let touch = touches.first else { return }
        finger = touch
        // A finger at the leading edge may be the workspace's back swipe: the simulator gets
        // nothing of it until the swipe lets it go (`EdgeBackSwipe`).
        let down = touch.location(in: self)
        if EdgeBackSwipe.phase(of: touch, down: down, from: self) != .untracked {
            heldDown = down
            return
        }
        sendDown(at: down)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let finger, touches.contains(finger) else { return }
        guard sendHeldDown(finger) else { return }
        model.touch("move", at: normalized(finger.location(in: self)))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let finger, touches.contains(finger), let down = heldDown {
            heldDown = nil
            // The back swipe took the finger: the simulator never saw it, nothing to lift.
            guard EdgeBackSwipe.phase(of: finger, down: down, from: self) != .took else {
                self.finger = nil
                return
            }
            // A tap at the edge: the swipe let it go, so the simulator gets the whole tap.
            sendDown(at: down)
        }
        lift(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        // The back swipe took a finger the simulator never saw: nothing to lift.
        if let finger, touches.contains(finger), heldDown != nil {
            heldDown = nil
            self.finger = nil
            return
        }
        lift(touches)
    }

    /// Whether the finger is the simulator's now: a held finger is sent from where it went down
    /// once the back swipe let it go (it failed); while it decides, or after it took the finger,
    /// nothing is sent.
    private func sendHeldDown(_ finger: UITouch) -> Bool {
        guard let down = heldDown else { return true }
        guard EdgeBackSwipe.phase(of: finger, down: down, from: self) == .untracked else { return false }
        heldDown = nil
        sendDown(at: down)
        return true
    }

    private func sendDown(at point: CGPoint) {
        #if DEBUG
        EdgeSwipeProbe.count("simDown")
        #endif
        model.touch("down", at: Self.edgeSnapped(normalized(point)))
    }

    /// A finger that goes down in the screen's bottom band (the home indicator's strip, where nothing
    /// else takes a touch) goes down on its very edge, where iOS starts its swipe up: home, unlock, the
    /// App Switcher when held. A finger rarely lands on the picture's last row by itself.
    nonisolated static func edgeSnapped(_ point: CGPoint) -> CGPoint {
        point.y >= 0.97 ? CGPoint(x: point.x, y: 1) : point
    }

    private func lift(_ touches: Set<UITouch>) {
        guard let finger, touches.contains(finger) else { return }
        self.finger = nil
        model.touch("up", at: normalized(finger.location(in: self)))
    }

    // MARK: Keyboard

    override var canBecomeFirstResponder: Bool { true }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned, model.wantsKeyboard { model.wantsKeyboard = false }
        return resigned
    }

    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }

    func insertText(_ text: String) {
        switch text {
        case "\n": key("Enter", key: "Enter", text: "\r")
        case "\t": key("Tab", key: "Tab", text: "\t")
        default: model.input(model.wire.commit(text))
        }
    }

    func deleteBackward() { key("Backspace", key: "Backspace") }

    private func key(_ code: String, key: String, text: String = "") {
        model.input(model.wire.key(code, key: key, text: text, down: true))
        model.input(model.wire.key(code, key: key, text: text, down: false))
    }
}
#endif
