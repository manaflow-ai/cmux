#if os(iOS)
import CmuxMobileDesign
import SwiftUI

/// A Mac's browser tab opened on this iPhone: the phone's own web view, a small
/// button back to the Mac's mirrored page (it also tells the person the page is
/// not the Mac's), and why the page is empty when the phone can't show it.
struct NativeBrowserPage: View {
    let model: BrowserTabModel
    let macName: String
    var insets: EdgeInsets
    var isZoomGestureActive: Bool
    var reportScroll: @MainActor (CGFloat) -> Void
    /// Linked to the Mac: the page can go back to its mirror.
    var canMirror: Bool
    var mirror: @MainActor () -> Void

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            BrowserPage(model: model, insets: insets, isZoomGestureActive: isZoomGestureActive, reportScroll: reportScroll)
                .browserPageSideInsets(insets)
                .accessibilityIdentifier("browser.native")
            if let problem = model.problem {
                NativeBrowserProblem(problem: problem, macName: macName, canMirror: canMirror,
                                     retry: { model.reloadOrStop() }, mirror: mirror)
                    .padding(.top, insets.top)
                    .padding(.bottom, insets.bottom)
                    .padding(.leading, insets.leading)
                    .padding(.trailing, insets.trailing)
                    .background(Color(uiColor: .systemBackground))
            } else if canMirror {
                // Where the mirrored page has its keyboard button.
                Button(action: mirror) {
                    Image(systemName: "macbook")
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.cmuxPressGlass)
                .glassEffect(.regular.interactive(), in: .circle)
                .padding(12)
                .padding(.bottom, insets.bottom)
                .padding(.trailing, insets.trailing)
                .accessibilityLabel(Text("Mirror from \(macName)"))
                .accessibilityHint(Text("This page is open on this iPhone. Shows \(macName)'s page instead."))
                .accessibilityIdentifier("browser.mirror")
            }
        }
        // Another tab or the workspace list: the page's sound and video stop.
        .onDisappear { model.webView.pauseAllMediaPlayback() }
    }

    static func title(_ problem: BrowserTabModel.Problem, label: String, macName: String) -> String {
        if problem.macRefused { return String(localized: "Server Not Running") }
        if problem.isMacOnly { return String(localized: "\(label) is on \(macName)") }
        if problem.isInsecure { return String(localized: "This iPhone can't open \(label)") }
        return String(localized: "This iPhone can't reach \(label)")
    }

    static func detail(_ problem: BrowserTabModel.Problem, macName: String) -> String {
        // The Mac's own words ("Nothing is listening on port 3000 on this Mac."), named.
        if let detail = problem.detail {
            let named = detail.replacingOccurrences(of: "this Mac", with: macName).replacingOccurrences(of: "the Mac", with: macName)
            // Its dev server is down: what to do about it.
            return problem.macRefused ? String(localized: "\(named) Start the server on \(macName), then try again.") : named
        }
        if problem.isInsecure {
            return String(localized: "It isn't a secure (https) page, and iOS opens only secure pages in cmux. \(macName)'s mirrored page can show it.")
        }
        if problem.isMacOnly {
            return String(localized: "It runs on \(macName) itself, so only the mirrored page can show it.")
        }
        if problem.isPrivateNetwork {
            return String(localized: "It may only be reachable from \(macName)'s network, such as its local network or tailnet.")
        }
        return problem.message
    }

    /// The page's symbol: the Mac's server, the Mac, a lock, or the network.
    static func symbol(_ problem: BrowserTabModel.Problem) -> String {
        if problem.macRefused { return "server.rack" }
        if problem.isMacOnly { return "macbook" }
        if problem.isInsecure { return "lock.slash" }
        return "wifi.exclamationmark"
    }
}

/// Why the phone's page is empty: the system's empty state (its symbol, title and
/// secondary text, which follow Dynamic Type and light or dark), with the page's
/// actions as regular bordered buttons. Never a banner or a full-width slab: the app's
/// tint is the label color (white in dark mode), which a prominent button fills with.
struct NativeBrowserProblem: View {
    let problem: BrowserTabModel.Problem
    let macName: String
    var canMirror: Bool
    var retry: @MainActor () -> Void
    var mirror: @MainActor () -> Void

    var body: some View {
        // Scrolls only when it does not fit (the largest accessibility sizes).
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser.native.problem")
    }

    private var content: some View {
        ContentUnavailableView {
            Label(NativeBrowserPage.title(problem, label: WorkspaceTabsSource.addressLabel(problem.url), macName: macName),
                  systemImage: NativeBrowserPage.symbol(problem))
        } description: {
            Text(NativeBrowserPage.detail(problem, macName: macName))
        } actions: {
            if canRetry || canMirror {
                // Side by side while they fit, else one above the other.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { buttons }
                    VStack(spacing: 10) { buttons }
                }
            }
        }
    }

    /// Not for a page only the Mac opens, nor one iOS refuses (plain http).
    private var canRetry: Bool { !problem.isMacOnly && !problem.isInsecure }

    @ViewBuilder private var buttons: some View {
        Group {
            if canRetry {
                // retry-prompt-ok: loads the page again (the person started its server, or the network is back)
                Button("Try Again", action: retry)
                    .accessibilityIdentifier("browser.native.retry")
            }
            if canMirror {
                Button("Mirror from Mac", action: mirror)
                    .accessibilityLabel(Text("Mirror from \(macName)"))
                    .accessibilityHint(Text("Shows \(macName)'s page instead of this iPhone's."))
                    .accessibilityIdentifier("browser.native.mirror")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
    }
}
#endif
