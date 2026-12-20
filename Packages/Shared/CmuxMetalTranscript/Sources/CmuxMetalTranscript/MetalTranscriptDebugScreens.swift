import CmuxMetalTranscriptCore
import Foundation

/// The debug switch's environment, read by both apps' DEBUG builds.
///
/// - `CMUX_METAL_TRANSCRIPT=1`: agent chats show the Metal transcript (beside the React pane on the Mac, in place
///   of the UIKit list on the phone).
/// - `CMUX_METAL_TRANSCRIPT_FIXTURE=mixed-10k`: open the Metal transcript debug screen on a fixture at launch.
/// - `CMUX_METAL_TRANSCRIPT_BENCH=mixed-1k,...`: run the bench on those fixtures, then write
///   `CMUX_METAL_TRANSCRIPT_BENCH_OUT` (the phone: `Documents/metal-bench.json`).
/// - `CMUX_METAL_TRANSCRIPT_SCREEN=LG HDR 4K`: the Mac screen the debug window opens on (by name).
/// - `CMUX_METAL_TRANSCRIPT_APPEARANCE=light|dark`.
public enum MetalTranscriptDebug {
    public static var environment: [String: String] { ProcessInfo.processInfo.environment }
    /// Read once: every agent pane layout and transport delivery asks (a fresh environment copy each time skewed
    /// the bench builds' numbers).
    public static let isEnabled: Bool = ProcessInfo.processInfo.environment["CMUX_METAL_TRANSCRIPT"] == "1"
    public static var fixture: String? { environment["CMUX_METAL_TRANSCRIPT_FIXTURE"] }
    public static var benchFixtures: [String]? {
        environment["CMUX_METAL_TRANSCRIPT_BENCH"].map { $0.split(separator: ",").map(String.init) }
    }
    public static var appearance: String? { environment["CMUX_METAL_TRANSCRIPT_APPEARANCE"] }

    static func fixtureItems(_ name: String) -> [TranscriptItem] {
        let size = Int(environment["CMUX_METAL_TRANSCRIPT_FIXTURE_SIZE"] ?? "")
        guard let set = TranscriptFixtures.Set(name: name, size: size) else { return [] }
        return TranscriptFixtures.items(set)
    }
}

#if os(macOS)
import AppKit

/// A window showing the Metal transcript on a fixture or running the bench. Ordered front without activating the
/// app or taking key focus, on the screen `CMUX_METAL_TRANSCRIPT_SCREEN` names.
@MainActor
public final class MetalTranscriptDebugWindow: NSObject, NSWindowDelegate {
    public let window: NSWindow
    public let view: MetalTranscriptNSView
    private var bench: MetalTranscriptBench?
    /// Runs when the window closes (its holder lets go of it).
    public var onClose: (() -> Void)?

    /// `presenter`: the look the window draws in (the Mac app passes the React pane's).
    public init?(size: CGSize = CGSize(width: 1440, height: 900),
                 presenter: TranscriptPresenter = DefaultTranscriptPresenter()) {
        guard let view = MetalTranscriptNSView(presenter: presenter) else { return nil }
        self.view = view
        let screen = Self.screen(named: MetalTranscriptDebug.environment["CMUX_METAL_TRANSCRIPT_SCREEN"])
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: size.width, height: size.height)
        let frame = NSRect(x: visible.minX + 40, y: visible.maxY - size.height - 40, width: size.width, height: size.height)
        window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = "Metal transcript (debug)"
        window.isReleasedWhenClosed = false
        window.contentView = view
        if let appearance = MetalTranscriptDebug.appearance {
            window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        }
        super.init()
        window.delegate = self
    }

    private static func screen(named name: String?) -> NSScreen? {
        guard let name, !name.isEmpty else { return NSScreen.main }
        return NSScreen.screens.first { $0.localizedName.localizedCaseInsensitiveContains(name) } ?? NSScreen.main
    }

    /// Opens on the environment's fixture or bench, if any, and returns the window for its caller to hold. Call once
    /// from the app's launch (DEBUG builds).
    @discardableResult
    public static func openFromEnvironment(presenter: @autoclosure () -> TranscriptPresenter = DefaultTranscriptPresenter())
        -> MetalTranscriptDebugWindow? {
        guard MetalTranscriptDebug.fixture != nil || MetalTranscriptDebug.benchFixtures != nil else { return nil }
        guard let screen = MetalTranscriptDebugWindow(presenter: presenter()) else { return nil }
        screen.show()
        if let fixtures = MetalTranscriptDebug.benchFixtures {
            screen.runBench(fixtures)
        } else if let fixture = MetalTranscriptDebug.fixture {
            screen.view.setItems(MetalTranscriptDebug.fixtureItems(fixture))
        }
        return screen
    }

    public func show() {
        // Never activate the app or take the key window from what the person is doing.
        window.orderFrontRegardless()
    }

    public func runBench(_ fixtures: [String]) {
        let bench = MetalTranscriptBench(host: view)
        self.bench = bench
        let out = MetalTranscriptDebug.environment["CMUX_METAL_TRANSCRIPT_BENCH_OUT"]
            .map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("metal-bench.json")
        Task { @MainActor in
            let results = await bench.run(fixtures: fixtures)
            MetalTranscriptBench.write(results, to: out)
            bench.log("METALBENCH wrote \(out.path)")
        }
    }

    /// The window is kept (`isReleasedWhenClosed` false) but its transcript stops: no tick (a stream fixture's
    /// appends) and, out of the window, no display link.
    public func windowWillClose(_ notification: Notification) {
        view.onTick = nil
        view.removeFromSuperview()
        onClose?()
    }
}
#endif

#if os(iOS)
import UIKit

/// The phone's debug screen: the Metal transcript full screen on a fixture, or running the bench.
public final class MetalTranscriptDebugViewController: UIViewController {
    public private(set) var transcript: MetalTranscriptUIView?
    private let fixture: String?
    private let benchFixtures: [String]?
    private var bench: MetalTranscriptBench?

    public init(fixture: String? = MetalTranscriptDebug.fixture, bench: [String]? = MetalTranscriptDebug.benchFixtures) {
        self.fixture = fixture
        benchFixtures = bench
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override public func viewDidLoad() {
        super.viewDidLoad()
        if let appearance = MetalTranscriptDebug.appearance {
            overrideUserInterfaceStyle = appearance == "dark" ? .dark : .light
        }
        guard let transcript = MetalTranscriptUIView() else { return }
        self.transcript = transcript
        transcript.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(transcript)
        NSLayoutConstraint.activate([
            transcript.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            transcript.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            transcript.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            transcript.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
        ])
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard let transcript, bench == nil else { return }
        if let benchFixtures {
            let bench = MetalTranscriptBench(host: transcript)
            self.bench = bench
            let out = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("metal-bench.json")
            Task { @MainActor in
                let results = await bench.run(fixtures: benchFixtures)
                MetalTranscriptBench.write(results, to: out)
                bench.log("METALBENCH wrote \(out.path)")
            }
        } else if let fixture, transcript.surface.document.blockCount == 0 {
            transcript.setItems(MetalTranscriptDebug.fixtureItems(fixture))
        }
    }
}
#endif
