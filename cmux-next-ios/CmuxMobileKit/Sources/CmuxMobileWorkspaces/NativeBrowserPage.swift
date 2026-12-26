#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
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
    /// False when there was nothing to mirror (no link to the Mac now).
    var mirror: @MainActor () -> Bool
    /// The tab on screen: only it shows the sign-in alert and says its sign-in line (a page built
    /// beside it waits to ask until the person turns to it).
    var isActive = true
    /// The workspace toast, for the page's one sign-in line (`BrowserTabModel.signInNotice`).
    var announce: @MainActor (String) -> Void = { _ in }
    /// A Mac file read that lasts past the skeleton delay shows its loading card (a fast one never flashes).
    @State private var showsReading = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            BrowserPage(model: model, insets: insets, isZoomGestureActive: isZoomGestureActive, reportScroll: reportScroll)
                .browserPageSideInsets(insets)
                .accessibilityIdentifier("browser.native")
            HeldBrowserFrame(model: model, insets: insets)
            if let problem = model.problem {
                card(NativeBrowserProblemCopy(problem, macName: macName, canMirror: canMirror))
            } else if let file = model.readingMacFile, showsReading {
                card(.loading(file: file, macName: macName, canMirror: canMirror), isLoading: true)
            } else if canMirror {
                // Where the mirrored page has its keyboard button.
                Button(action: { _ = mirror() }) {
                    Image(systemName: "macbook")
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.cmuxPressGlass)
                .cmuxMobileGlassEffect(.regular.interactive(), in: .circle)
                .padding(12)
                .padding(.bottom, insets.bottom)
                .padding(.trailing, insets.trailing)
                .accessibilityLabel(Text("Mirror from \(macName)"))
                .accessibilityHint(Text("This page is open on this \(CmuxMobileDevice.name). Shows \(macName)'s page instead."))
                .accessibilityIdentifier("browser.mirror")
            }
        }
        // A Mac file the phone couldn't read is read again by itself while the card shows, backing off:
        // it opens when the file is back, the Mac wakes or cmux may read it (no Try Again to tap).
        .task(id: model.problem.map { "\($0.url.absoluteString)#\(model.macFileFailures)" }) {
            guard let problem = model.problem, problem.macFile != nil else { return }
            do { try await Task.sleep(for: Self.autoRetryDelay(after: model.macFileFailures)) } catch { return }
            guard model.problem == problem else { return }
            model.retryMacFile()
        }
        .task(id: model.readingMacFile) {
            showsReading = false
            guard model.readingMacFile != nil else { return }
            do { try await Task.sleep(for: CmuxMobileTheme.standard.motion.skeletonDelay) } catch { return }
            showsReading = true
        }
        // Another tab or the workspace list: the page's sound and video stop.
        .onDisappear { model.webView.pauseAllMediaPlayback() }
        // "Use your sign-in from <Mac>?": the page waits for the answer (`MacSignIns`).
        .alert(Self.signInTitle(macName: macName), isPresented: Binding(
            get: { isActive && model.signInPrompt != nil },
            set: { _ in }
        ), presenting: model.signInPrompt) { _ in
            // In the system's order for a permission (Allow Once, Allow While Using App, Don't Allow):
            // the most likely first, Don't Allow as the cancel at the bottom. No default button:
            // the person reads it (HIG Alerts).
            Button("Allow") { model.answerSignInPrompt(.allow) }
                .accessibilityIdentifier("browser.signIn.allow")
            Button("Always Allow") { model.answerSignInPrompt(.alwaysAllow) }
                .accessibilityIdentifier("browser.signIn.always")
            Button("Don't Allow", role: .cancel) { model.answerSignInPrompt(.dontAllow) }
                .accessibilityIdentifier("browser.signIn.dontAllow")
        } message: { prompt in
            Text(Self.signInMessage(site: prompt.site))
        }
        .task(id: isActive && model.signInNotice != nil) {
            guard isActive, let notice = model.signInNotice else { return }
            model.signInNotice = nil
            announce(notice)
        }
    }

    /// The wait before a Mac file's card reads the file again: 2 s, doubling to a minute, ±20%.
    static func autoRetryDelay(after failures: Int) -> Duration {
        let base = min(60, 2 * pow(2, Double(min(30, max(0, failures - 1)))))
        return .milliseconds(Int(base * Double.random(in: 0.8...1.2) * 1000))
    }

    /// The card over the page: why it is empty, or that the Mac's file is on its way.
    private func card(_ copy: NativeBrowserProblemCopy, isLoading: Bool = false) -> some View {
        NativeBrowserProblem(copy: copy, isLoading: isLoading, mirrorFailed: model.mirrorFailed,
                             retry: { model.mirrorFailed = false; model.reloadOrStop() },
                             mirror: { model.mirrorFailed = !mirror() })
            .padding(.top, insets.top)
            .padding(.bottom, insets.bottom)
            .padding(.leading, insets.leading)
            .padding(.trailing, insets.trailing)
            .background(Color(uiColor: .systemBackground))
    }

    /// The alert's title: a question naming the Mac (sentence case, HIG Alerts).
    static func signInTitle(macName: String) -> String {
        String(localized: "Use your sign-in from “\(macName)”?")
    }

    /// The alert's message: the site, what comes over and for how long, and that the remembered
    /// answers cover the whole Mac (Aziz, 2026-12-04: per machine).
    static func signInMessage(site: String) -> String {
        String(localized: "\(site) opens signed in with that Mac's cookies and site data for it, kept on this \(CmuxMobileDevice.name) until they expire, as on the Mac. Always Allow and Don't Allow apply to every page from that Mac.")
    }

    static func title(_ problem: BrowserTabModel.Problem, label: String, macName: String) -> String {
        if problem.macRefused { return String(localized: "Server Not Running") }
        if problem.isMacOnly { return String(localized: "\(label) is on \(macName)") }
        if problem.isInsecure { return String(localized: "This \(CmuxMobileDevice.name) can't open \(label)") }
        return String(localized: "This \(CmuxMobileDevice.name) can't reach \(label)")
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

/// Why the phone's page is empty, or that it is still reading the Mac's file: the app's empty
/// state (SPEC 7.2) with the state's symbol on a raised tile, a `headline` title that says what
/// happened, one `subheadline` sentence that says where and what to do (the Mac named once), then
/// the solid neutral capsule for the action that helps most and a text button for the other.
/// Follows Dynamic Type and light or dark; scrolls only when it does not fit.
struct NativeBrowserProblem: View {
    let copy: NativeBrowserProblemCopy
    var isLoading = false
    var mirrorFailed = false
    var retry: @MainActor () -> Void
    var mirror: @MainActor () -> Void

    private let theme = CmuxMobileTheme.standard

    var body: some View {
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content.padding(.vertical, 24) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(isLoading ? "browser.native.loading" : "browser.native.problem")
    }

    private var content: some View {
        VStack(spacing: 0) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(theme.colors.surfaceRaised.color)
                if isLoading {
                    CmuxSpinner(role: .page)
                } else {
                    Image(systemName: copy.symbol)
                        .font(.system(size: 28, weight: .regular))
                        .foregroundStyle(theme.colors.label)
                }
            }
            .frame(width: 64, height: 64)
            .accessibilityHidden(true)
            Text(verbatim: copy.title)
                .font(theme.type.emptyTitle)
                .foregroundStyle(theme.colors.label)
                .multilineTextAlignment(.center)
                .padding(.top, 16)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("browser.native.problem.title")
            Text(verbatim: copy.message)
                .font(theme.type.rowSubtitle)
                .foregroundStyle(theme.colors.label2)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
                .accessibilityIdentifier("browser.native.problem.message")
            if let primary = copy.primary {
                PrimaryCapsule(primary.title, size: .inline, action: run(primary))
                    .accessibilityIdentifier(primary.identifier)
                    .padding(.top, 20)
            }
            if let secondary = copy.secondary {
                TextCTA(secondary.title, action: run(secondary))
                    .accessibilityIdentifier(secondary.identifier)
                    .padding(.top, copy.primary == nil ? 20 : 8)
            }
            if mirrorFailed {
                Text("Couldn't mirror this tab right now.")
                    .font(theme.type.meta)
                    .foregroundStyle(theme.colors.dangerText)
                    .multilineTextAlignment(.center)
                    .padding(.top, 8)
                    .accessibilityIdentifier("browser.native.mirrorFailed")
            }
        }
        .frame(maxWidth: 300)
        .padding(.horizontal, theme.metrics.sideMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func run(_ action: NativeBrowserProblemCopy.Action) -> () -> Void {
        switch action {
        case .retry: { retry() }
        case .mirror: { mirror() }
        }
    }
}
#endif
