#if os(iOS)
import Foundation
import UIKit

/// Where a terminal page puts its rows, as the last page laid out put them (keyboard down):
/// what a frame drawn without a page is composed by, so it is the frame the page would keep.
public struct TerminalPageGeometry: Equatable, Sendable {
    /// The page's bounds.
    public var bounds: CGRect
    /// The rows' area in the page: below the top inset, above the composer.
    public var rows: CGRect
    /// The terminal surface's left edge and width in the page.
    public var surfaceMinX: CGFloat
    public var surfaceWidth: CGFloat

    public init(bounds: CGRect, rows: CGRect, surfaceMinX: CGFloat, surfaceWidth: CGFloat) {
        self.bounds = bounds
        self.rows = rows
        self.surfaceMinX = surfaceMinX
        self.surfaceWidth = surfaceWidth
    }

    /// The last page's, in this launch; nil until a terminal page took a still.
    @MainActor public static var last: TerminalPageGeometry?

    var isUsable: Bool { rows.width > 0 && rows.height > 0 && surfaceWidth > 0 && bounds.width > 0 && bounds.height > 0 }
}

/// One terminal's page drawn without opening it (`TerminalPreviewSweep`): a bare terminal
/// surface, with no page controller, keyboard or first responder, in a window under the app's
/// own that takes no touches. It is as wide and as tall as a page's rows area, at the phone's
/// font size and in the Mac's theme, so the Mac's screen is drawn as the page would draw it.
///
/// The session is attached with no size and is never given one: nothing here calls
/// `TerminalSession.resize`, and a session made for a preview refuses to claim
/// (`DaemonTerminalSession.makePreviewOnly`). The surface's replies to the program (cursor and
/// device reports) go nowhere either: a preview sends the Mac nothing but its attach.
///
/// The Mac's rows are parsed at the phone's columns. Lines the terminal wrapped itself wrap
/// again at the phone's width, as on the opened page. What a program laid out for the Mac's
/// width (a full-screen program, text an agent CLI wrapped itself) is not laid out again until
/// the page is opened and claims its size: the frame shows it as the Mac has it, wrapped.
@MainActor
public final class TerminalPreviewCapture {
    /// What one capture cost (the pair measurements read it).
    public struct Cost: Equatable, Sendable {
        /// Main-thread time in this type's own code: the window and surface, each event, the copy.
        public var mainMs: Double = 0
        public var wallMs: Double = 0
        /// Bytes of terminal output the attach brought (as decoded, before the link's compression).
        public var bytes = 0
        public var drew = false
    }

    private var window: UIWindow?
    private var surface: TerminalSurfaceView?
    private var session: (any TerminalSession)?
    private var done: (@MainActor (UIImage?, Cost) -> Void)?
    private var geometry: TerminalPageGeometry?
    private var background: UIColor = .black
    private var cost = Cost()
    private var began = 0.0
    private var capTask: Task<Void, Never>?
    private var quietTask: Task<Void, Never>?
    private var fed = 0
    private var parsed = 0
    private var presentsAtFirst = 0
    private var awaitsFrame = false
    private var hostColumns: Int?
    private var rendering = false

    /// After the last batch was parsed and drawn, how long the screen must stay quiet.
    static var quiet: Duration { .milliseconds(150) }

    public init() {}

    public var isRunning: Bool { done != nil }

    /// Draws `session`'s terminal and hands back its frame, or nil (nothing came within `cap`,
    /// no scene, cancelled). `session` must not be started; it is stopped before `done`.
    public func start(session: any TerminalSession, macID: String?, geometry: TerminalPageGeometry, cap: Double,
                      done: @escaping @MainActor (UIImage?, Cost) -> Void) {
        precondition(self.done == nil, "one capture at a time")
        began = CACurrentMediaTime()
        cost = Cost()
        fed = 0
        parsed = 0
        rendering = false
        awaitsFrame = false
        hostColumns = nil
        self.done = done
        var scene: UIWindowScene?
        for case let candidate as UIWindowScene in UIApplication.shared.connectedScenes where candidate.activationState == .foregroundActive {
            scene = candidate
            break
        }
        guard let scene, geometry.isUsable else { return finish(nil) }
        self.geometry = geometry
        background = TerminalModel.pageBackground(macID: macID)
        let size = CGSize(width: geometry.surfaceWidth, height: geometry.rows.height)
        // Under the app's own window, which covers it: it is in a window, so the surface draws,
        // and nobody sees or touches it. Never key, no first responder.
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue - 1)
        window.isUserInteractionEnabled = false
        window.accessibilityElementsHidden = true
        window.rootViewController = UIViewController()
        window.rootViewController?.view.backgroundColor = background
        window.isHidden = false
        let surface = TerminalSurfaceView(frame: CGRect(origin: .zero, size: size))
        surface.isUserInteractionEnabled = false
        surface.isAccessibilityElement = false
        surface.themeMacID = macID
        window.rootViewController?.view.addSubview(surface)
        surface.onPresent = { [weak self] in self?.presented() }
        self.window = window
        self.surface = surface
        self.session = session
        // No size, ever: said before the attach, and nothing below resizes.
        session.setClaimsSize(false)
        session.start { [weak self] event in self?.took(event) }
        capTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(cap * 1000)))
            guard !Task.isCancelled, let self else { return }
            // What is on the surface by now is the frame, if anything was drawn.
            self.snapshot()
        }
        cost.mainMs += (CACurrentMediaTime() - began) * 1000
    }

    /// Gives the capture up at once (the person opened a tab): everything is torn down and
    /// `done` hears nil.
    public func cancel() {
        guard done != nil else { return }
        finish(nil)
    }

    private func took(_ event: TerminalSessionEvent) {
        if case .hostGrid(let columns, _) = event { hostColumns = columns }
        guard !rendering, let surface, case .output(let data) = event else { return }
        let start = CACurrentMediaTime()
        cost.bytes += data.count
        if fed == 0 { presentsAtFirst = surface.presents }
        fed += 1
        quietTask?.cancel()
        quietTask = nil
        awaitsFrame = false
        surface.feed(data, completion: { [weak self] in self?.batchParsed() })
        cost.mainMs += (CACurrentMediaTime() - start) * 1000
    }

    /// Ghostty parsed a batch. Once every batch is parsed the screen has `quiet` to say more;
    /// then the frame on the surface is the tab's, or the next one when none was drawn yet.
    private func batchParsed() {
        parsed += 1
        guard !rendering, parsed == fed, quietTask == nil else { return }
        quietTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.quiet)
            guard !Task.isCancelled, let self, let surface = self.surface else { return }
            self.quietTask = nil
            guard self.parsed == self.fed else { return }
            if surface.presents > self.presentsAtFirst { self.snapshot() } else { self.awaitsFrame = true }
        }
    }

    private func presented() {
        guard awaitsFrame, !rendering, parsed == fed else { return }
        awaitsFrame = false
        snapshot()
    }

    private func snapshot() {
        guard !rendering else { return }
        guard let surface, let geometry, fed > 0, parsed > 0 else { return finish(nil) }
        let start = CACurrentMediaTime()
        rendering = true
        let origin = CGPoint(x: geometry.surfaceMinX, y: geometry.rows.minY)
        // The page's own still: its bounds, its rows' clip, the surface's frame where the page has it.
        // The Mac's terminal is wider or narrower than this surface: its cursor was placed for
        // the Mac's rows and stands somewhere else in these, so the frame has none.
        let strayCursor = hostColumns.map { $0 != surface.grid.columns } ?? false
        let cursor = strayCursor ? surface.visibleCursorCell?.offsetBy(dx: origin.x, dy: origin.y) : nil
        var capture = TerminalPageCapture(bounds: geometry.bounds, scale: TerminalViewController.snapshotScale, surface: nil,
                                          fallback: nil, surfaceClip: geometry.rows, surfaceFrame: .null, cursor: cursor,
                                          background: background)
        if let copy = surface.presentedCopy(clip: surface.bounds) {
            capture.surface = copy
            capture.surfaceFrame = copy.frame.offsetBy(dx: origin.x, dy: origin.y)
        } else if let presented = surface.presentedImage(clip: surface.bounds) {
            capture.fallback = presented.image
            capture.surfaceFrame = presented.frame.offsetBy(dx: origin.x, dy: origin.y)
        } else {
            return finish(nil)
        }
        // The surface and the session go now; the image is composed off the main thread.
        teardown()
        cost.mainMs += (CACurrentMediaTime() - start) * 1000
        let still = capture
        Task.detached(priority: .utility) { [weak self] in
            // An empty page is no frame (`TerminalFrameKeep`).
            let image = TerminalFrameKeep.kept(still.render(), drewLiveOutput: true)
            await self?.finish(image)
        }
    }

    private func teardown() {
        capTask?.cancel()
        capTask = nil
        quietTask?.cancel()
        quietTask = nil
        session?.stop()
        session = nil
        surface?.onPresent = nil
        surface?.removeFromSuperview()
        surface = nil
        window?.isHidden = true
        window = nil
    }

    private func finish(_ image: UIImage?) {
        guard let done else { return }
        self.done = nil
        let start = CACurrentMediaTime()
        teardown()
        rendering = false
        geometry = nil
        cost.mainMs += (CACurrentMediaTime() - start) * 1000
        cost.wallMs = (CACurrentMediaTime() - began) * 1000
        cost.drew = image != nil
        done(image, cost)
    }
}
#endif
