#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Settings → Browser: where a browser page opened while linked to a Mac shows
/// (`BrowserOpenDefault`, On iPhone by default), and whether each Mac's pages bring that Mac's
/// sign-in (`MacSignIns`). A checkmarked list of the three placement choices, as iOS Settings
/// lists one choice of a few (Mail → Preview, Safari → Open Links), under Automatic what it decides
/// for each kind of page, then one row per Mac with its own choice (Ask, Always Allow, Never Allow).
struct BrowserSettingsPage: View {
    let settings: SettingsStore
    let store: AppStore
    var signIns: MacSignIns = .shared
    @State private var confirmsRemoveAll = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var macs: [MacDevice] {
        MacRoster.acrossTeams(store.teams, activeTeamID: store.activeTeamID)
    }

    var body: some View {
        @Bindable var settings = settings
        List {
            Section {
                ForEach(BrowserOpenDefault.allCases) { choice in
                    let title = choice == .phone && CmuxMobileDevice.isPad ? String(localized: "Always on iPad", bundle: .module) : choice.title
                    SettingsChoiceRow(title, detail: Self.detail(choice), symbol: Self.symbol(choice),
                                      selected: settings.browserOpenDefault == choice) {
                        settings.browserOpenDefault = choice
                    }
                    .accessibilityIdentifier("settings.browser.openDefault.\(choice.rawValue)")
                }
            } header: {
                Text("Open New Pages", bundle: .module)
            } footer: {
                Text("For browser tabs opened from now on, here or on the Mac. A tab's menu still switches it with Open on \(CmuxMobileDevice.name) or Mirror from Mac.", bundle: .module)
            }
            if settings.browserOpenDefault == .automatic {
                Section {
                    ForEach(Self.automaticRules, id: \.title) { rule in
                        HStack(spacing: CmuxMobileListColumn.groupedGap) {
                            // The icon column every settings row uses: where the page opens, iPhone or Mac.
                            if !typeSize.isAccessibilitySize {
                                SettingsIcon(rule.onPhone ? CmuxMobileDevice.symbol : "play.display")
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
                    Text("How Automatic Decides", bundle: .module)
                } footer: {
                    Text("Pages only the Mac can open (its files other than web pages, an older Mac's localhost) always stream.", bundle: .module)
                }
            }
            macSignIns
            if !signIns.storedMacs.isEmpty {
                Section {
                    Button(String(localized: "Remove All Sign-ins from Macs", bundle: .module)) { confirmsRemoveAll = true }
                        .accessibilityIdentifier("settings.browser.signIns.removeAll")
                        // On the button: from iOS 26 the dialog is a popover that points at what opened it.
                        .confirmationDialog(String(localized: "mobile.settings.browser.removeAllSignIns", defaultValue: "Remove sign-ins from all your Macs on this \(CmuxMobileDevice.name)?", bundle: .module), isPresented: $confirmsRemoveAll,
                                            titleVisibility: .visible) {
                            Button(String(localized: "Remove All Sign-ins", bundle: .module), role: .destructive) {
                                Task {
                                    await signIns.removeAllData()
                                    theme.haptics.success()
                                }
                            }
                            .accessibilityIdentifier("settings.browser.signIns.removeAll.confirm")
                            Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
                        }
                } footer: {
                    Text("Removes the cookies and site data that pages from your Macs keep on this \(CmuxMobileDevice.name). Your Macs keep their own.", bundle: .module)
                }
            }
        }
        .settingsPage("Browser")
    }

    /// Sign-ins from Macs: one row per Mac, its choice as the value.
    @ViewBuilder private var macSignIns: some View {
        Section {
            // While the account's Macs are on their way the section stays empty (last-known state or
            // nothing, ios-placeholder-bounds): not "No Macs.", and no spinner.
            if macs.isEmpty, !store.awaitsAccountData {
                Text("No Macs.", bundle: .module)
                    .foregroundStyle(theme.colors.label2)
                    .accessibilityIdentifier("settings.browser.signIns.none")
            }
            ForEach(macs) { mac in
                NavigationLink(value: SettingsRoute.browserSignInsMac(mac.id)) {
                    SettingsLabel(verbatim: mac.name, value: signIns.choice(for: mac.id).title)
                }
                .accessibilityIdentifier("settings.browser.signIns.mac.\(mac.id)")
            }
        } header: {
            Text("Sign-ins from Macs", bundle: .module)
        } footer: {
            Text("A Mac's page that opens on this \(CmuxMobileDevice.name) can bring your sign-in for its site: the cookies and site data from the Mac's browser, kept here until they expire, as on the Mac. Each Mac keeps its own choice. On the Mac, Share Cookies and Site Data on iPhone must be on.", bundle: .module)
        }
    }

    static func detail(_ choice: BrowserOpenDefault) -> String {
        switch choice {
        case .automatic: String(localized: "Public pages and HTML files open on this \(CmuxMobileDevice.name); signed-in sites and private hosts stream from the Mac.", bundle: .module)
        case .phone: String(localized: "Every page this \(CmuxMobileDevice.name) can load opens in its own browser. Pages only the Mac can open still stream.", bundle: .module)
        case .stream: String(localized: "Every page shows the Mac's browser, streamed.", bundle: .module)
        }
    }

    /// Where a kind of page opens: "iPhone" or "Stream", in a pill.
    private func placePill(_ onPhone: Bool) -> some View {
        Text(onPhone ? CmuxMobileDevice.name : "Stream")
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
        case .phone: CmuxMobileDevice.symbol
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
        Rule(title: String(localized: "Public web pages", bundle: .module), example: "example.com", onPhone: true),
        Rule(title: String(localized: "HTML files on the Mac", bundle: .module), example: "report.html", onPhone: true),
        Rule(title: String(localized: "The Mac's localhost", bundle: .module), example: "localhost:3000", onPhone: true),
        Rule(title: String(localized: "Sites you're signed in to", bundle: .module), example: "github.com, linear.app, /login", onPhone: false),
        Rule(title: String(localized: "Private and tailnet hosts", bundle: .module), example: "mac.local, *.ts.net, 10.0.0.5", onPhone: false),
        Rule(title: String(localized: "New blank tabs", bundle: .module), example: String(localized: "No address yet", bundle: .module), onPhone: false),
    ]
}

/// Settings → Browser → one Mac: Ask, Always Allow or Never Allow for its pages' sign-ins, whether
/// the Mac shares them at all, and Remove Sign-ins for what its pages keep on this iPhone.
struct BrowserSignInsMacPage: View {
    let macID: String
    let store: AppStore
    var signIns: MacSignIns = .shared
    @State private var confirmsRemove = false

    private var name: String {
        store.teams.lazy.flatMap(\.macs).first { $0.id == macID }?.name ?? String(localized: "Mac", bundle: .module)
    }

    /// What this Mac's `version` said about its Share Cookies and Site Data on iPhone switch.
    private var macSwitch: String {
        let capabilities = store.macCapabilities[macID] ?? []
        if capabilities.contains("site-data-handoff-v1") {
            return String(localized: "\(name) shares its sign-ins with this \(CmuxMobileDevice.name).", bundle: .module)
        }
        if capabilities.contains("site-data-switch-v1") {
            return String(localized: "Share Cookies and Site Data on iPhone is off on \(name). Turn it on in cmux Settings > Mobile on that Mac.", bundle: .module)
        }
        return String(localized: "On the Mac, Share Cookies and Site Data on iPhone must be on, in cmux Settings > Mobile.", bundle: .module)
    }

    var body: some View {
        List {
            Section {
                ForEach(MacSignInTransfer.allCases) { choice in
                    Button {
                        signIns.setChoice(choice, for: macID)
                        theme.haptics.selection()
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(choice.title).foregroundStyle(theme.colors.label)
                                Text(choice.detail)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            if signIns.choice(for: macID) == choice {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.tint)
                                    .accessibilityHidden(true)
                            }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.cmuxPressFill)
                    .accessibilityAddTraits(signIns.choice(for: macID) == choice ? .isSelected : [])
                    .accessibilityIdentifier("settings.browser.signIns.choice.\(choice.rawValue)")
                }
            } header: {
                Text("Bring Sign-ins to This \(CmuxMobileDevice.name)", bundle: .module)
            } footer: {
                Text(macSwitch)
            }
            Section {
                Button(String(localized: "Remove Sign-ins", bundle: .module)) { confirmsRemove = true }
                    .disabled(!signIns.storedMacs.contains(macID))
                    .accessibilityIdentifier("settings.browser.signIns.remove")
                    .confirmationDialog(String(localized: "mobile.settings.browser.removeSignIns", defaultValue: "Remove sign-ins from \(name) on this \(CmuxMobileDevice.name)?", bundle: .module), isPresented: $confirmsRemove, titleVisibility: .visible) {
                        Button(String(localized: "Remove Sign-ins", bundle: .module), role: .destructive) {
                            Task {
                                await signIns.removeData(for: macID)
                                theme.haptics.success()
                            }
                        }
                        .accessibilityIdentifier("settings.browser.signIns.remove.confirm")
                        Button(String(localized: "Cancel", bundle: .module), role: .cancel) {}
                    }
            } footer: {
                Text("Removes the cookies and site data that pages from \(name) keep on this \(CmuxMobileDevice.name), including sign-ins it brought over.", bundle: .module)
            }
        }
        .settingsPage("\(name)")
    }
}

#if DEBUG
/// `-cmux-mobile-browser-signin settings` (BrowserSignInDemoRoot): Settings → Browser on its own
/// navigation stack, with a fixture's Macs, for the shots of each state.
public struct BrowserSettingsDemoStack: View {
    let settings: SettingsStore
    let store: AppStore
    let signIns: MacSignIns
    @State private var path: [SettingsRoute]

    public init(settings: SettingsStore, store: AppStore, signIns: MacSignIns, openMac: String? = nil) {
        self.settings = settings
        self.store = store
        self.signIns = signIns
        _path = State(initialValue: openMac.map { [.browserSignInsMac($0)] } ?? [])
    }

    public var body: some View {
        NavigationStack(path: $path) {
            BrowserSettingsPage(settings: settings, store: store, signIns: signIns)
                .navigationDestination(for: SettingsRoute.self) { route in
                    if case .browserSignInsMac(let id) = route {
                        BrowserSignInsMacPage(macID: id, store: store, signIns: signIns)
                    }
                }
        }
    }
}
#endif
#endif
