import Foundation
import Testing

/// The phone app and the shared packages draw no system spinner: `ProgressView()` (and
/// `ProgressView("…")`), `UIActivityIndicatorView` and `NSProgressIndicator` turn at the system's
/// own speed, not the shared spinner period (Leo 2026-11-07: "Let's have all our spinners go at that
/// speed."). They use `CmuxSpinner` / `CmuxSpinnerView`. A determinate bar (`ProgressView(value:)`,
/// a `.linear` style) is not a spinner. The Mac app's own sources (Packages/macOS/CmuxNext) have the
/// ast-grep rule no-ad-hoc-spinner instead.
///
/// A place where the person asked for the system's own spinner says so with
/// `system-spinner-ok: <who, when, their words>` on the line or one of the two lines above it, as
/// `placeholder-ok:` works for the loading-placeholder guard. The reason is required: a bare marker
/// still fails. The terminal composer's send button is one (Aziz 2026-12-04, #74353: "the send
/// button's loading state should also use a native spinner"); before the marker, that ask and this
/// guard turned the Swift packages job red on every iOS pull request.
///
/// The scan reads `roots`, so each is one of this package's EXTRA_INPUTS in scripts/ci/swift_linux_reach.py
/// (tests/test_swift_linux_reach.py holds them equal): a pull request that adds a spinner there runs it.
@Suite struct NoSystemSpinnerTests {
    /// The phone app's sources and the shared packages (not cmux-next-ios/scripts or verify: tools, not the app).
    /// scripts/ci/swift_linux_reach.py names each as one of this package's EXTRA_INPUTS.
    private static let roots = [
        "cmux-next-ios/App", "cmux-next-ios/CmuxMobileKit", "cmux-next-ios/NotificationContent",
        "cmux-next-ios/NotificationService", "Packages/Shared", "Packages/iOS",
    ]
    private static let skipped = ["/Tests/", "/UITests/", "/.build/", "/CmuxSpinner/"]
    private static var spinner: Regex<Substring> {
        #/ProgressView\(\s*\)|ProgressView\(\s*"|UIActivityIndicatorView\(|NSProgressIndicator\(/#
    }

    private static func repoRoot() -> URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url
    }

    /// `system-spinner-ok:` followed by a reason (a bare marker is not an allowance).
    private static var allowance: Regex<Substring> {
        #/system-spinner-ok\s*:\s*\S/#
    }

    /// Findings in one file's text, as "line: text"; comments are not code. A spinner with an
    /// allowance on its line or one of the two lines above is not a finding.
    static func findings(in text: String) -> [String] {
        // Every match holds one of these words; the regex is slow, so a file without them is not split into lines.
        guard ["ProgressView(", "UIActivityIndicatorView(", "NSProgressIndicator("].contains(where: text.contains) else { return [] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.enumerated().compactMap { index, raw in
            let line = raw.split(separator: "//", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            guard line.contains(spinner), !line.contains(".progressViewStyle(.linear") else { return nil }
            guard !lines[max(0, index - 2)...index].contains(where: { $0.contains(allowance) }) else { return nil }
            return "\(index + 1): \(raw.trimmingCharacters(in: .whitespaces))"
        }
    }

    @Test func noSystemSpinners() throws {
        let root = Self.repoRoot()
        var found: [String] = []
        for folder in Self.roots {
            let base = root.appendingPathComponent(folder)
            guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker {
                // Build output (.build, DerivedData) holds whole checkouts of dependencies: walking it took minutes.
                if [".build", "DerivedData", ".swiftpm"].contains(url.lastPathComponent) {
                    walker.skipDescendants()
                    continue
                }
                guard url.pathExtension == "swift" else { continue }
                let path = url.path
                guard !Self.skipped.contains(where: path.contains) else { continue }
                let text = try String(contentsOf: url, encoding: .utf8)
                let relative = String(path.dropFirst(root.path.count + 1))
                found += Self.findings(in: text).map { "\(relative):\($0)" }
            }
        }
        #expect(found.isEmpty, "use CmuxSpinner / CmuxSpinnerView: \(found.joined(separator: "\n"))")
    }

    @Test func catchesEveryKind() {
        #expect(Self.findings(in: "if busy { ProgressView() }").count == 1)
        #expect(Self.findings(in: #"ProgressView("Loading…")"#).count == 1)
        #expect(Self.findings(in: "let s = UIActivityIndicatorView(style: .medium)").count == 1)
        #expect(Self.findings(in: "let s = NSProgressIndicator(frame: .zero)").count == 1)
        #expect(Self.findings(in: "ProgressView(value: 0.4)").isEmpty)
        #expect(Self.findings(in: "ProgressView().progressViewStyle(.linear)").isEmpty)
        #expect(Self.findings(in: "// was ProgressView()").isEmpty)
    }

    /// test-category: guard why=an-asked-for-native-send-spinner-and-this-guard-reddened-every-ios-pr-2026-12-05
    @Test func anAllowanceNeedsAReasonAndSitsNextToItsSpinner() {
        // On the line above, or two above, with a reason: allowed.
        #expect(Self.findings(in: "// system-spinner-ok: Aziz asked for the native one\nProgressView()").isEmpty)
        #expect(Self.findings(in: "// system-spinner-ok: Aziz asked\n// placeholder-ok: a send\nProgressView()").isEmpty)
        #expect(Self.findings(in: "ProgressView() // system-spinner-ok: Aziz asked for it").isEmpty)
        // A bare marker is no allowance.
        #expect(Self.findings(in: "// system-spinner-ok:\nProgressView()").count == 1)
        #expect(Self.findings(in: "// system-spinner-ok\nProgressView()").count == 1)
        // Three lines up is another spinner's, not this one's.
        #expect(Self.findings(in: "// system-spinner-ok: one place\nlet a = 1\nlet b = 2\nProgressView()").count == 1)
        // One marker covers the spinner next to it, not a second one further down.
        #expect(Self.findings(in: "// system-spinner-ok: one place\nProgressView()\n\n\nProgressView()").count == 1)
    }
}
