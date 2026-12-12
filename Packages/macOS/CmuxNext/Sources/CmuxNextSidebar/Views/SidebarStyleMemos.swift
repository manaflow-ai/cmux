import CmuxNextDesign
import CoreGraphics

/// The sidebar's row tokens every row reads many times a layout, each kept until an input changes (`TokenMemo`: a miss
/// derives inside Observation tracking, and the first change to anything it read, the density, the text size, a look's
/// metrics, a Debug Settings override, drops it; a read still registers the dependency, so a layout that read one runs
/// again when it changes). They are held with the design module's memos (`Metrics.memo(named:)`).
@MainActor
enum SidebarStyleMemos {
    /// ``SidebarStyle/columns(rowWidth:depth:leadingOffset:)`` at no width, depth or offset.
    static var columns: TokenMemo<SidebarColumns> { Metrics.memo(named: "sidebar.columns") }
    /// ``SidebarStyle/rowSymbolSide``.
    static var rowSymbolSide: TokenMemo<CGFloat> { Metrics.memo(named: "sidebar.rowSymbolSide") }
}
