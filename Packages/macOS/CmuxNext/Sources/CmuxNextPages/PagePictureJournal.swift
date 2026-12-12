import CmuxNextBrowserCore

/// Lines about pages' pictures in the app's input journal, in bench and Debug builds; a Release build writes none.
///
/// A long turn of the main thread is named by the picture that caused it, and a released page that came back without
/// its picture by what became of that picture (``PageWebView/snapshot()``'s captures; the kept pictures of
/// `AgentPaneLaunchImages`).
///
/// ```swift
/// PagePictureJournal.note("kept-picture found")
/// ```
public struct PagePictureJournal {
    public init() {}
    /// Writes `line` under the journal's `page-picture` name. The line is not built in a Release build.
    public static func note(_ line: @autoclosure () -> String) {
        #if DEBUG || CMUX_BENCH_HOOKS
        BrowserLifecycleTrace.shared.record(BrowserTabID(rawValue: "page-picture"), line())
        #endif
    }
}
