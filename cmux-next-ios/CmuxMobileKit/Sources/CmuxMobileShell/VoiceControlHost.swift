#if os(iOS) && DEBUG
import CmuxMobileChief
import CmuxMobileModel
import CmuxMobileVoice
import SwiftUI
import UIKit

/// Voice control over the signed-in shell: what it drives, when it must not listen, and its bar. DEBUG and
/// Demo only, as every microphone use is (`VoiceBuild`), and behind its developer switch.
struct VoiceControlHost: ViewModifier {
    let shell: ShellModel
    let endOtherAudio: @MainActor () -> Void
    private let control = VoiceControl.shared
    @State private var bar = VoiceControlWindow()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(UnfinishedFeature.voiceControl.switchKey) private var stored = ""

    private var installed: Bool { UnfinishedFeature.voiceControl.isEnabled(stored: stored) && shell.auth.isSignedIn }

    func body(content: Content) -> some View {
        content
            .onChange(of: installed, initial: true) { _, on in install(on) }
            .onChange(of: scenePhase, initial: true) { (_, phase: ScenePhase) in control.set(.background, phase == .background) }
            .onChange(of: NotificationRouter.shared.appLocked, initial: true) { _, locked in control.set(.locked, locked) }
            .onChange(of: control.isOn, initial: true) { _, on in bar.show(on, control: control) }
            // A command may have put a sheet up, or away.
            .onChange(of: control.phase) { bar.makeRoom() }
            .onDisappear { leave() }
    }

    private func install(_ on: Bool) {
        guard on else {
            VoiceControlLauncher.shared.handler = nil
            control.install(nil, listener: nil)
            return
        }
        control.endOtherAudio = endOtherAudio
        control.openMicrophoneSettings = {
            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
            UIApplication.shared.open(url)
        }
        control.install(ShellVoiceNavigator(shell: shell), listener: { VoiceListeners.make() })
        // Last: a start asked for before the shell was up (the Action Button, Siri) runs as this is set.
        VoiceControlLauncher.shared.handler = { [control] in control.toggle() }
        if VoiceListeners.startsAtLaunch { control.start() }
    }

    private func leave() {
        install(false)
        ChiefPlaces.forget()
        bar.show(false, control: control)
    }
}

/// The bar's own window, over the app's sheets (voice opens some, and the bar is all it answers with) and
/// under its alerts and the app lock. It takes only the touches on the bar and never the keyboard.
@MainActor
final class VoiceControlWindow {
    private var window: UIWindow?

    func show(_ shown: Bool, control: VoiceControl) {
        guard shown else {
            (window?.rootViewController as? VoiceControlBarController)?.makeRoom(false)
            window?.isHidden = true
            window = nil
            return
        }
        guard window == nil, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState != .unattached }) else { return }
        let window = PassThroughWindow(windowScene: scene)
        window.windowLevel = .normal + 1
        window.backgroundColor = .clear
        window.rootViewController = VoiceControlBarController(control: control)
        window.isHidden = false
        self.window = window
    }

    func makeRoom() { (window?.rootViewController as? VoiceControlBarController)?.makeRoom(true) }

    private final class PassThroughWindow: UIWindow {
        override var canBecomeKey: Bool { false }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            let hit = super.hitTest(point, with: event)
            return hit === rootViewController?.view || hit === self ? nil : hit
        }
    }
}

/// The bar at the top of a clear page, as tall as its content.
final class VoiceControlBarController: UIViewController {
    private let bar: UIHostingController<VoiceControlBar>
    private let control: VoiceControl
    /// UIKit adds each page it presents to the app's window, a moment after the command that asked for it.
    private var pages: NSKeyValueObservation?
    private lazy var top = bar.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: gap)
    /// Just under the status bar, or clear of the screen's edge where there is none (an iPhone Duo).
    private var gap: CGFloat { max(2, 10 - view.safeAreaInsets.top) }

    init(control: VoiceControl) {
        self.control = control
        bar = UIHostingController(rootView: VoiceControlBar(control: control))
        bar.sizingOptions = .intrinsicContentSize
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The app under it decides the status bar and the rotation.
    private var under: UIViewController? {
        view.window?.windowScene?.windows.first { $0.windowLevel == .normal && $0 !== view.window }?.rootViewController
    }
    override var preferredStatusBarStyle: UIStatusBarStyle { under?.preferredStatusBarStyle ?? .default }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { under?.supportedInterfaceOrientations ?? .all }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        addChild(bar)
        bar.view.backgroundColor = .clear
        bar.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar.view)
        NSLayoutConstraint.activate([
            top,
            bar.view.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            bar.view.widthAnchor.constraint(equalTo: view.widthAnchor).withPriority(.defaultHigh),
            bar.view.widthAnchor.constraint(lessThanOrEqualToConstant: 544),
        ])
        bar.didMove(toParent: self)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in self.makeRoom(true) }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        makeRoom(true)
        pages = under?.view.window?.layer.observe(\.sublayers) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.pages != nil else { return }
                self.makeRoom(true)
            }
        }
    }

    /// Folding or turning the phone moves the status bar.
    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        top.constant = gap
        if view.window != nil { makeRoom(true) }
    }

    /// The app's own window may turn or fold after this one.
    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self, self.pages != nil else { return }
            self.makeRoom(true)
        }
    }

    /// Moves the app's own bars below this one, so Back and the page's title stay in reach.
    func makeRoom(_ made: Bool) {
        if !made { pages = nil }
        var room = VoiceControlBar.room(for: traitCollection)
        // A failure stays until it is answered, however many lines it takes.
        if case .failed = control.phase { room = max(room, bar.sizeThatFits(in: view.bounds.size).height + 4) }
        Self.keep(under, below: made ? view.safeAreaInsets.top + gap + room : nil) { [weak self] in
            guard let self, self.pages != nil else { return }
            self.makeRoom(true)
        }
    }

    /// Insets `root` and every page over it to start below `bottom`, or takes that back (nil), from a page another
    /// one covers too. `arrived` is called when a page on its way in is in place.
    static func keep(_ root: UIViewController?, below bottom: CGFloat?, arrived: @escaping @MainActor () -> Void) {
        var page = root
        while let shown = page {
            page = shown.presentedViewController
            // On its way in it is not where it will be.
            if shown.isBeingPresented, let move = shown.transitionCoordinator {
                move.animate(alongsideTransition: nil) { _ in arrived() }
            }
            guard let bottom else {
                if shown.additionalSafeAreaInsets.top != 0 { shown.additionalSafeAreaInsets.top = 0 }
                continue
            }
            // A question sits in the middle of the screen, and its layout is its own.
            guard !(shown is UIAlertController), let window = shown.viewIfLoaded?.window else { continue }
            // What reaches under this bar: the app itself, a page over all of it, a sheet at its full height.
            let own = shown.view.safeAreaInsets.top - shown.additionalSafeAreaInsets.top
            let top = max(0, bottom - shown.view.convert(shown.view.bounds, to: window).minY - own)
            guard abs(shown.additionalSafeAreaInsets.top - top) > 0.5 else { continue }
            UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.25) {
                shown.additionalSafeAreaInsets.top = top
                shown.view.layoutIfNeeded()
            }
        }
    }
}

private extension NSLayoutConstraint {
    func withPriority(_ priority: UILayoutPriority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}
#endif
