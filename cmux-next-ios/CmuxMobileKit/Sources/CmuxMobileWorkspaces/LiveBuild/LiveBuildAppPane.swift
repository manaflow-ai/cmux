#if os(iOS)
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileSupport
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The app the agent builds: one of the workspace's tabs, drawn by the page that draws it as a
/// tab. A Mac `localhost` page loads in this phone's web view through the link
/// (`LocalhostForwarder`), its live update socket included; other pages and simulators stream.
struct LiveBuildAppPane: View {
    let model: LiveBuildModel

    var body: some View {
        VStack(spacing: 8) {
            if let tab = model.shownTab {
                HStack(spacing: 8) {
                    LiveBuildAppPicker(model: model)
                    Spacer(minLength: 0)
                    if tab.kind == .browser { LiveBuildReloadButton(model: model, tab: tab) }
                }
                .frame(minHeight: 44)
                .padding(.horizontal, 8)
                page(tab)
                    // Its own view per tab: a page takes its web view or video layer when it is made.
                    .id(tab.id)
                    // The Mac went away: the page stays as it was, plainly not live.
                    .saturation(model.isOffline ? 0 : 1)
                    .opacity(model.isOffline ? 0.5 : 1)
                    .allowsHitTesting(!model.isOffline)
                    .overlay {
                        if model.isOffline {
                            Label(LiveBuildText.offline(model.source.macName), systemImage: "wifi.slash")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .cmuxMobileGlassEffect(.regular, in: .capsule)
                                .accessibilityIdentifier("liveBuild.app.offline")
                        } else if tab.kind == .browser, let page = model.source.nativeBrowser(tab), page.isLoading, page.title.isEmpty, page.problem == nil {
                            // Its first load: nothing of the page to look at yet.
                            CmuxSpinner().accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(.rect(cornerRadius: 20, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(theme.colors.label.color.opacity(0.12))
                            .allowsHitTesting(false)
                    }
            } else {
                LiveBuildEmptyApp(model: model)
            }
        }
        .padding(8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("liveBuild.app")
    }

    @ViewBuilder
    private func page(_ tab: WorkspaceTab) -> some View {
        let source = model.source
        let insets = EdgeInsets()
        if tab.kind == .simulator {
            if let simulator = source.simulator(tab) {
                StreamedSimulatorPage(model: simulator, insets: insets)
            } else {
                theme.colors.bg.color
            }
        } else if let native = source.nativeBrowser(tab) {
            // The way back to the Mac's own page is offered only when this one can't show.
            NativeBrowserPage(model: native, macName: source.macName, insets: insets, isZoomGestureActive: false,
                              reportScroll: { _ in }, canMirror: native.problem != nil && source.canMirror(tab),
                              mirror: { source.mirrorFromMac(tab.id) })
        } else if let streamed = source.browser(tab) as? StreamedBrowserModel {
            StreamedBrowserPage(model: streamed, insets: insets, reportScroll: { _ in })
        } else {
            BrowserPage(model: source.localBrowser(tab), insets: insets, isZoomGestureActive: false, reportScroll: { _ in })
        }
    }
}

/// The app's name, and the menu of the workspace's other pages and simulators. It holds only the
/// kept model and takes its list through a snapshot: the screen re-runs with every change of the
/// workspace, which must not rebuild an open menu.
private struct LiveBuildAppPicker: View {
    let model: LiveBuildModel

    var body: some View {
        MenuSnapshotHost(read: { LiveBuildAppChoices(model) }) { listed, _ in
            LiveBuildAppMenu(listed: listed, model: model)
        }
    }
}

/// What the picker lists.
private struct LiveBuildAppChoices: Equatable {
    struct Choice: Equatable, Identifiable {
        var id: String
        var title: String
        var symbol: String
    }

    var choices: [Choice]
    var shown: String?

    @MainActor init(_ model: LiveBuildModel) {
        choices = model.tabs.map { tab in
            Choice(id: tab.id, title: tab.url.map { WorkspaceTabsSource.addressLabel($0) } ?? tab.title,
                   symbol: tab.kind == .simulator ? "iphone" : "globe")
        }
        shown = model.shownID
    }
}

private struct LiveBuildAppMenu: View {
    let listed: LiveBuildAppChoices
    let model: LiveBuildModel

    var body: some View {
        let choices = listed.choices, current = choices.first { $0.id == listed.shown }
        Menu {
            #if DEBUG
            let _ = MenuBuildProbe.built("liveBuild.picker")
            #endif
            ForEach(choices) { choice in
                Button { model.show(choice.id) } label: {
                    Label(choice.title, systemImage: choice.id == listed.shown ? "checkmark" : choice.symbol)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: current?.symbol ?? "globe").foregroundStyle(theme.colors.label2.color)
                Text(current?.title ?? "").lineLimit(1)
                if choices.count > 1 {
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(theme.colors.label2.color)
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(theme.colors.label.color)
            .padding(.horizontal, 8)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .disabled(choices.count < 2)
        .accessibilityIdentifier("liveBuild.app.picker")
    }
}

/// Reload, a spinner in its place while the page loads.
private struct LiveBuildReloadButton: View {
    let model: LiveBuildModel
    let tab: WorkspaceTab

    var body: some View {
        if model.source.browser(tab).isLoading {
            CmuxSpinner().controlSize(.small).frame(width: 44, height: 44)
                .accessibilityIdentifier("liveBuild.app.loading")
        } else {
            Button { model.reload() } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.cmuxPressFill)
            .disabled(model.isOffline)
            .accessibilityLabel(LiveBuildText.reload)
            .accessibilityIdentifier("liveBuild.app.reload")
        }
    }
}

/// Nothing runs yet: the agent opens the app, or the person names its port.
private struct LiveBuildEmptyApp: View {
    let model: LiveBuildModel
    @State private var address = ""

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "macwindow.and.cursorarrow")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(theme.colors.label2.color)
                .accessibilityHidden(true)
            Text(LiveBuildText.emptyTitle).font(.headline)
            Text(model.openFailure ?? LiveBuildText.emptyMessage)
                .font(.subheadline)
                .foregroundStyle(theme.colors.label2.color)
                .multilineTextAlignment(.center)
            HStack(spacing: 8) {
                TextField("localhost:3000", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit(open)
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .background(theme.colors.label.color.opacity(0.06), in: .capsule)
                    .accessibilityIdentifier("liveBuild.address")
                if model.isOpening {
                    CmuxSpinner().controlSize(.small).frame(width: 44, height: 44)
                } else {
                    Button(LiveBuildText.open, action: open)
                        .cmuxMobileGlassButtonStyle()
                        .disabled(LiveBuildPreview.address(address) == nil)
                }
            }
            .frame(maxWidth: 320)
            .padding(.top, 4)
            // Pages open already that do not look like the app (a hosted one): the person's to pick.
            ForEach(LiveBuildAppChoices(model).choices.prefix(3)) { choice in
                Button { model.show(choice.id) } label: { Label(choice.title, systemImage: choice.symbol).lineLimit(1) }
                    .cmuxMobileGlassButtonStyle()
                    .accessibilityIdentifier("liveBuild.open.\(choice.id)")
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func open() {
        Task { await model.open(address) }
    }
}
#endif
