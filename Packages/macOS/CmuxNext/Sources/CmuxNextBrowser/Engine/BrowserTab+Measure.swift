import Foundation

/// Measure on a tab (``BrowserMeasureScript``), inside design mode: its runtime in cmux's isolated
/// world, its messages arriving as `.designMode` intents with `type: "measure"`.
extension BrowserTab {
    /// Turns Measure on over design mode, whose own outlines, pins and dock stand aside until
    /// Measure ends (Escape, or ``stopMeasure()``).
    /// - Throws: ``BrowserTabError`` when the tab is closed or the page refused the script.
    public func startMeasure(_ script: BrowserMeasureScript = BrowserMeasureScript(), guides: [String] = []) async throws {
        _ = try await evaluate("globalThis.__cmuxDesignMode?.setMeasuring(true); true", world: .isolated, gesture: .cmux)
        let told = BrowserMeasureScript.State(on: true, zoom: state.zoom > 0 ? state.zoom : 1, guides: guides)
        do {
            // The runtime (80 KB) is read from the bundle off the main thread.
            let source = try await Task.detached(priority: .userInitiated) { try script.enableScript(told) }.value
            _ = try await evaluate(source, world: .isolated, gesture: .cmux)
        } catch {
            await stopMeasure()
            throw error
        }
    }

    /// Takes Measure off the page and gives design mode its outlines, pins and dock back.
    public func stopMeasure() async {
        _ = try? await evaluate(BrowserMeasureScript.offScript + " globalThis.__cmuxDesignMode?.setMeasuring(false); true",
                                world: .isolated, gesture: .cmux)
    }
}
