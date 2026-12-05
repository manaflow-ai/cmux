#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Settings → Browser: where a browser page opened while linked to a Mac shows
/// (`BrowserOpenDefault`). A checkmarked list of the three choices, as iOS Settings
/// lists one choice of a few (Mail → Preview, Safari → Open Links), and under
/// Automatic what it decides for each kind of page.
struct BrowserSettingsPage: View {
    let settings: SettingsStore
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        @Bindable var settings = settings
        List {
            Section {
                ForEach(BrowserOpenDefault.allCases) { choice in
                    SettingsChoiceRow(choice.title, detail: Self.detail(choice), symbol: Self.symbol(choice),
                                      selected: settings.browserOpenDefault == choice) {
                        settings.browserOpenDefault = choice
                    }
                    .accessibilityIdentifier("settings.browser.openDefault.\(choice.rawValue)")
                }
            } header: {
                Text("Open New Pages")
            } footer: {
                Text("For browser tabs opened from now on, here or on the Mac. A tab's menu still switches it with Open on iPhone or Mirror from Mac.")
            }
            if settings.browserOpenDefault == .automatic {
                Section {
                    ForEach(Self.automaticRules, id: \.title) { rule in
                        HStack(spacing: CmuxMobileListColumn.groupedGap) {
                            // The icon column every settings row uses: where the page opens, iPhone or Mac.
                            if !typeSize.isAccessibilitySize {
                                SettingsIcon(rule.onPhone ? "iphone" : "play.display")
                                    .foregroundStyle(theme.colors.label2)
                                    .accessibilityHidden(true)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                UnbrokenText(rule.title).foregroundStyle(theme.colors.label)
                                Text(verbatim: rule.example).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                                // At accessibility sizes the pill goes under the example, out of the title's way.
                                if typeSize.isAccessibilitySize { placePill(rule.onPhone).padding(.top, 4) }
                            }
                            if !typeSize.isAccessibilitySize {
                                Spacer(minLength: 8)
                                placePill(rule.onPhone)
                            }
                        }
                        .padding(.vertical, 2)
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("How Automatic Decides")
                } footer: {
                    Text("Pages only the Mac can open (its files other than web pages, an older Mac's localhost) always stream.")
                }
            } else if settings.browserOpenDefault == .phone {
                Section {
                    CmuxMobileGutterRow {
                        SettingsIcon("info.circle").foregroundStyle(theme.colors.label2).accessibilityHidden(true)
                    } content: {
                        Text("Sign-ins on the Mac don't carry over to this iPhone. Pages only the Mac can open, such as an older Mac's localhost, still stream.")
                            .font(theme.type.meta)
                            .foregroundStyle(theme.colors.label2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .settingsPage("Browser")
    }

    static func detail(_ choice: BrowserOpenDefault) -> String {
        switch choice {
        case .automatic: String(localized: "Public pages and HTML files open on this iPhone; signed-in sites and private hosts stream from the Mac.")
        case .phone: String(localized: "Every page this iPhone can load opens in its own browser.")
        case .stream: String(localized: "Every page shows the Mac's browser, streamed.")
        }
    }

    /// Where a kind of page opens: "iPhone" or "Stream", in a pill.
    private func placePill(_ onPhone: Bool) -> some View {
        Text(onPhone ? "iPhone" : "Stream")
            .font(theme.type.meta.weight(.medium))
            .foregroundStyle(theme.colors.label2)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(theme.colors.surfaceRaised.color, in: .capsule)
    }

    /// Each choice's icon, the same marks the rules below use (iPhone, Mac stream).
    static func symbol(_ choice: BrowserOpenDefault) -> String {
        switch choice {
        case .automatic: "wand.and.sparkles"
        case .phone: "iphone"
        case .stream: "play.display"
        }
    }

    struct Rule {
        var title: String
        var example: String
        var onPhone: Bool
    }

    /// Mirrors `BrowserPagePlacement.decide` for `.automatic` (CmuxMobileWorkspaces).
    static let automaticRules: [Rule] = [
        Rule(title: String(localized: "Public web pages"), example: "example.com", onPhone: true),
        Rule(title: String(localized: "HTML files on the Mac"), example: "report.html", onPhone: true),
        Rule(title: String(localized: "The Mac's localhost"), example: "localhost:3000", onPhone: true),
        Rule(title: String(localized: "Sites you're signed in to"), example: "github.com, linear.app, /login", onPhone: false),
        Rule(title: String(localized: "Private and tailnet hosts"), example: "mac.local, *.ts.net, 10.0.0.5", onPhone: false),
        Rule(title: String(localized: "New blank tabs"), example: String(localized: "No address yet"), onPhone: false),
    ]
}
#endif
