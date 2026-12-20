// DEBUG and Demo builds only: the Metal transcript's fixture screen and bench (CmuxMetalTranscript).
#if DEBUG && os(iOS)
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import SwiftUI
import UIKit

/// `CMUX_METAL_TRANSCRIPT_FIXTURE=<set>` opens the Metal transcript full screen on a fixture
/// (`MetalTranscriptDebugViewController`); `CMUX_METAL_TRANSCRIPT_BENCH=<set>,<set>,...` runs the bench on those
/// fixtures and writes `Documents/metal-bench.json`. Either replaces the shell at launch, as the chat gallery does.
/// Launch arguments work too (`-CMUX_METAL_TRANSCRIPT_BENCH mixed-1k`), for launchers that pass no environment.
///
/// `CMUX_METAL_TRANSCRIPT_FIXTURE_SIZE=N` sizes `markdown-huge` (bytes), `diff-huge` and `code-huge` (lines), on the
/// fixture screen and in the bench. `CMUX_METAL_TRANSCRIPT_APPEARANCE=light|dark` pins the appearance.
/// `CMUX_METAL_TRANSCRIPT_COMPARE=<set>,...` measures the chat view as the UIKit baseline was (`MetalTranscriptCompareController`).
public struct MetalTranscriptDebugRoot: View {
    public static var isRequested: Bool { fixture != nil || bench != nil || compare != nil }

    static func value(_ key: String) -> String? {
        if let value = ProcessInfo.processInfo.environment[key], !value.isEmpty { return value }
        if let value = UserDefaults.standard.string(forKey: key), !value.isEmpty { return value }
        return nil
    }

    static var fixture: String? { value("CMUX_METAL_TRANSCRIPT_FIXTURE") }
    static var bench: [String]? { value("CMUX_METAL_TRANSCRIPT_BENCH").map { $0.split(separator: ",").map(String.init) } }
    static var compare: [String]? { value("CMUX_METAL_TRANSCRIPT_COMPARE").map { $0.split(separator: ",").map(String.init) } }
    static var size: Int? { value("CMUX_METAL_TRANSCRIPT_FIXTURE_SIZE").flatMap { Int($0) } }
    static var scheme: ColorScheme? {
        switch value("CMUX_METAL_TRANSCRIPT_APPEARANCE") {
        case "dark": .dark
        case "light": .light
        default: nil
        }
    }

    public init() {}

    public var body: some View {
        MetalTranscriptDebugRepresentable()
            .ignoresSafeArea(edges: .bottom)
            .preferredColorScheme(Self.scheme)
    }
}

private struct MetalTranscriptDebugRepresentable: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        if let compare = MetalTranscriptDebugRoot.compare {
            return MetalTranscriptCompareController(fixtures: compare)
        }
        if let bench = MetalTranscriptDebugRoot.bench {
            return MetalTranscriptBenchController(fixtures: bench, size: MetalTranscriptDebugRoot.size)
        }
        return MetalTranscriptFixtureController(fixture: MetalTranscriptDebugRoot.fixture ?? "mixed-1k",
                                                size: MetalTranscriptDebugRoot.size)
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}
}

/// The Metal transcript on one fixture, in the phone's chat look. The package's
/// `MetalTranscriptDebugViewController` reads its size from the environment only; this one also takes launch
/// arguments and the phone's presenter.
final class MetalTranscriptFixtureController: UIViewController {
    private let fixture: String
    private let size: Int?
    private var transcript: MetalTranscriptUIView?

    init(fixture: String, size: Int?) {
        self.fixture = fixture
        self.size = size
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        guard let transcript = MetalChatLook.makeView() else { return }
        self.transcript = transcript
        transcript.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(transcript)
        NSLayoutConstraint.activate([
            transcript.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            transcript.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            transcript.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            transcript.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard let transcript, transcript.surface.document.blockCount == 0,
              let set = TranscriptFixtures.Set(name: fixture, size: size) else { return }
        transcript.setItems(TranscriptFixtures.items(set))
    }
}

/// The bench on the phone: one fixture at a time, `METALBENCH {json}` lines to the unified log (NSLog, so a device
/// console and `log stream` see them) and `Documents/metal-bench.json` rewritten after each fixture, so a run the
/// system ends for memory still leaves the fixtures before it.
final class MetalTranscriptBenchController: UIViewController {
    private let fixtures: [String]
    private let size: Int?
    private var transcript: MetalTranscriptUIView?
    private var started = false

    init(fixtures: [String], size: Int?) {
        self.fixtures = fixtures
        self.size = size
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    static var outputURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("metal-bench.json")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        guard let transcript = MetalChatLook.makeView() else {
            NSLog("%@", "METALBENCH error no Metal device")
            return
        }
        self.transcript = transcript
        transcript.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(transcript)
        NSLayoutConstraint.activate([
            transcript.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            transcript.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            transcript.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            transcript.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard let transcript, !started else { return }
        started = true
        var options = MetalTranscriptBench.Options()
        if let size { options.markdownHugeBytes = size }
        let bench = MetalTranscriptBench(host: transcript, options: options)
        bench.log = { NSLog("%@", $0) }
        let out = Self.outputURL
        let fixtures = fixtures
        let screen = UIScreen.main
        NSLog("%@", "METALBENCH start \(fixtures.joined(separator: ",")) maxFPS=\(screen.maximumFramesPerSecond) "
            + "device=\(UIDevice.current.model) system=\(UIDevice.current.systemVersion) markdownHugeBytes=\(options.markdownHugeBytes)")
        try? FileManager.default.removeItem(at: out)
        Task { @MainActor in
            for fixture in fixtures {
                NSLog("%@", "METALBENCH fixture \(fixture)")
                _ = await bench.run(fixtures: [fixture])
                MetalTranscriptBench.write(bench.results, to: out)
            }
            NSLog("%@", "METALBENCH wrote \(out.path)")
        }
    }
}
#endif
