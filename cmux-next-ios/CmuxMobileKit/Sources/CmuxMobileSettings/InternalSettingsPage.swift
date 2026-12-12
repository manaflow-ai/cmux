#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Settings > Internal: only in cmux INTERNAL, the team's own TestFlight build
/// (`InternalSettings.isAvailable`). Root Settings shows one row (``InternalSettingsRow``) that opens
/// this page, so the team's choices never sit inline among everyone's settings.
///
/// The page: a header card that says what the page is, then one section per choice, each a
/// checkmarked list with a line under every option (as Settings > Connection and Browser list
/// theirs), and a footer that says when the choice applies.
struct InternalSettingsPage: View {
    @AppStorage(InternalSettings.workspacesIndicatorKey) private var indicator = InternalSettings.workspacesIndicatorDefault
    @AppStorage(InternalSettings.chatIndicatorKey) private var chatIndicator = InternalSettings.chatIndicatorDefault

    /// The list is built for one indicator a launch: a change waits for the next one.
    private var waitsForRelaunch: Bool {
        indicator != (InternalSettings.launchWorkspacesIndicator ?? InternalSettings.workspacesIndicatorDefault)
    }

    var body: some View {
        List {
            Section {
                InternalHeaderCard()
            }
            Section {
                ForEach(InternalSettings.workspacesIndicators, id: \.value) { choice in
                    SettingsChoiceRow(Self.title(choice.value, fallback: choice.title),
                                      detail: Self.detail(choice.value),
                                      symbol: Self.symbol(choice.value),
                                      selected: indicator == choice.value) {
                        indicator = choice.value
                    }
                    .accessibilityIdentifier("settings.internal.workspacesIndicator.\(choice.value)")
                }
            } header: {
                Text(String(localized: "mobile.internal.workspacesIndicator.header",
                            defaultValue: "Workspaces Scroll Indicator", bundle: .module))
            } footer: {
                footer
            }
            // The agent chat's indicator. Read as each chat opens: no relaunch, the next chat opened has it.
            // The team's words, not translated (as the choices' titles in `InternalSettings`).
            Section {
                ForEach(InternalSettings.chatIndicators, id: \.value) { choice in
                    SettingsChoiceRow(choice.title, selected: chatIndicator == choice.value) {
                        chatIndicator = choice.value
                    }
                    .accessibilityIdentifier("settings.internal.chatIndicator.\(choice.value)")
                }
            } header: {
                Text(verbatim: "Chat Scroll Indicator")
            } footer: {
                Text(verbatim: "Applies to the next chat you open.")
                    .foregroundStyle(theme.colors.label2)
                    .accessibilityIdentifier("settings.internal.chatIndicator.footer")
            }
        }
        .settingsPage(LocalizedStringKey(Self.title))
    }

    /// When the choice applies; once it was changed, that it waits for the next launch, in the
    /// primary label color so it reads as news rather than small print.
    private var footer: some View {
        Text(waitsForRelaunch
             ? String(localized: "mobile.internal.footer.relaunch",
                      defaultValue: "Changed. Close and reopen cmux to apply.", bundle: .module)
             : String(localized: "mobile.internal.footer.applies",
                      defaultValue: "How the Workspaces list shows where you are among all your workspaces. A change applies the next time cmux opens.",
                      bundle: .module))
            .foregroundStyle(waitsForRelaunch ? theme.colors.label : theme.colors.label2)
            .accessibilityIdentifier("settings.internal.footer")
    }

    /// The page's title and its root Settings row's.
    static var title: String {
        String(localized: "mobile.internal.title", defaultValue: "Internal", bundle: .module)
    }

    static func title(_ value: String, fallback: String) -> String {
        switch value {
        case "app": String(localized: "mobile.internal.workspacesIndicator.app", defaultValue: "Drawn by cmux", bundle: .module)
        case "length": String(localized: "mobile.internal.workspacesIndicator.length",
                              defaultValue: "System, on the Full-Length List", bundle: .module)
        default: fallback
        }
    }

    static func detail(_ value: String) -> String? {
        switch value {
        case "app": String(localized: "mobile.internal.workspacesIndicator.app.detail",
                           defaultValue: "cmux draws the indicator at your place in the whole list. Every other build uses this.",
                           bundle: .module)
        case "length": String(localized: "mobile.internal.workspacesIndicator.length.detail",
                              defaultValue: "The system's own indicator, on a list as long as all its workspaces.", bundle: .module)
        default: nil
        }
    }

    static func symbol(_ value: String) -> String? {
        switch value {
        case "app": "paintbrush.pointed"
        case "length": "arrow.up.and.down.text.horizontal"
        default: nil
        }
    }
}

/// The Internal page's header: what the page is and who sees it, centered with no row background
/// (as the Account page's header card).
private struct InternalHeaderCard: View {
    @ScaledMetric(relativeTo: .title2) private var tile: CGFloat = 56

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "testtube.2")
                .font(.system(size: min(tile, 96) * 0.5, weight: .medium))
                .foregroundStyle(theme.colors.label)
                .frame(width: min(tile, 96), height: min(tile, 96))
                .background(theme.colors.surface.color, in: .rect(cornerRadius: min(tile, 96) * 0.25, style: .continuous))
                .padding(.bottom, 4)
                .accessibilityHidden(true)
            Text(verbatim: "cmux INTERNAL")
                .font(.title3.weight(.semibold))
                .foregroundStyle(theme.colors.label)
                .multilineTextAlignment(.center)
            Text(String(localized: "mobile.internal.header.detail",
                        defaultValue: "Choices the team tries on real phones before everyone gets them. App Store and Beta builds don't have this page and use the defaults.",
                        bundle: .module))
                .font(.subheadline)
                .foregroundStyle(theme.colors.label2)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.internal.header")
    }
}

/// Root Settings' one Internal row, in the Advanced section; the page is ``InternalSettingsPage``.
struct InternalSettingsRow: View {
    var body: some View {
        NavigationLink(value: SettingsRoute.internalSettings) {
            SettingsLabel(verbatim: InternalSettingsPage.title, symbol: "testtube.2")
        }
        .accessibilityIdentifier("settings.internal")
    }
}
#endif
