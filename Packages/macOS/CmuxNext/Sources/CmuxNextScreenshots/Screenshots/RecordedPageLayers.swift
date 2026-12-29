package import CmuxNextCompat
package import AppKit

/// A window recording's newest Chromium page images (CmuxNextApp's `DebugWindowRecord`, Debug and bench builds).
/// Without the Screen Recording grant (the CI Macs) the window server leaves out what Chromium's GPU process
/// draws, so a recorded frame showed a shown agent chat as a blank pane after a relaunch. Chromium's own image
/// is asynchronous (DevTools `Page.captureScreenshot`), so a recording paints the newest one over each frame:
/// one capture in flight at a time, at most every ``interval``, so it does not load the launch it measures.
/// A page that gives no image keeps the window server's pixels, not stripes, so the brightness series stays
/// the window's own; ``missing`` counts them.
@MainActor
package final class RecordedPageLayers {
    /// The least time between two captures.
    package static let interval: CFTimeInterval = 0.1

    /// The pages' layers and how many pages gave no image, from the app (`AppWindowImage.pageLayers`).
    package typealias Capture = @MainActor () async -> (layers: [WindowImageLayer], failed: Int)

    private let capture: Capture
    private var layers: [WindowImageLayer] = []
    private var started: CFTimeInterval?
    private var failed = 0
    private var capturing = false
    /// Per recorded frame: how old its page images were (ms since their capture began, nil before the first).
    package private(set) var ages: [Double?] = []
    /// Per recorded frame: how many shown pages gave no image.
    package private(set) var missing: [Int] = []

    package init(capture: @escaping Capture) {
        self.capture = capture
    }

    /// Starts a capture when none is running and the newest is ``interval`` old.
    package func refresh(at now: CFTimeInterval) {
        guard !capturing, started.map({ now - $0 >= Self.interval }) ?? true else { return }
        capturing = true
        let begun = CACurrentMediaTime()
        // main-hop-allow: Debug and bench recordings only; the hop's main work is listing the shown pages, then it
        // awaits Chromium's screenshots, one capture at a time, at most every 100 ms.
        Task { @MainActor [weak self, capture] in
            let result = await capture()
            guard let self else { return }
            capturing = false
            layers = result.layers.filter { if case .notCaptured = $0 { false } else { true } }
            failed = result.failed
            started = begun
        }
    }

    /// The layers to paint over the frame captured at `now`, recording their age.
    package func frame(at now: CFTimeInterval) -> [WindowImageLayer] {
        ages.append(started.map { ((now - $0) * 1000).rounded() })
        missing.append(failed)
        return layers
    }

    /// `frames.json`'s `pageAgeMs` (null before the first image) and `pagesMissing`, on any thread.
    package nonisolated static func json(ages: [Double?], missing: [Int]) -> [String: Any] {
        ["pageAgeMs": ages.map { $0.map { $0 as Any } ?? NSNull() }, "pagesMissing": missing]
    }
}
