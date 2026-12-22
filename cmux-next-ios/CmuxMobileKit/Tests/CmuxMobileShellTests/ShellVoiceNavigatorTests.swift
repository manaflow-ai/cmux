import CmuxMobileAuth
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileWorkspaces
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileSettings
@testable import CmuxMobileShell
@testable import CmuxMobileVoice

#if os(iOS)
/// Voice's requests through the shell's own navigation: every tab, workspace and setting is reached, and nothing
/// it does leaves the store or the settings different.
@MainActor @Suite(.serialized) struct ShellVoiceNavigatorTests {
    private func shell() -> ShellModel {
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: "dev.cmux.mobile.tests",
                                            devTag: nil, devBuild: false)
        let defaults = UserDefaults(suiteName: "ShellVoiceNavigatorTests-\(UUID().uuidString)")!
        return ShellModel(store: .mock(), auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel(),
                          lastOpen: LastOpenMemory(load: { nil }, save: { _ in }), feedEnabled: false)
    }

    private func navigator(_ shell: ShellModel) -> ShellVoiceNavigator {
        ShellVoiceNavigator(shell: shell, page: WorkspacePageOnScreen(), screen: { nil })
    }

    @Test func everyRootTabIsReached() async {
        let shell = shell()
        shell.feedEnabled = true
        let voice = navigator(shell)
        for tab in RootTab.allCases {
            let command: VoiceCommand
            switch tab {
            case .chief: command = .showChief
            case .workspaces: command = .showWorkspaces
            case .feed: command = .showFeed
            case .settings: command = .showSettings
            case .search: command = .searchWorkspaces
            }
            guard case .done = await voice.perform(VoiceRequest(command)) else { Issue.record("\(tab)"); continue }
            await shell.navigationSettled()
            #expect(shell.tab == (tab == .search ? .workspaces : tab))
        }
        #expect(shell.workspacesSearchRequest == 1)
    }

    /// Said to the real matcher with everything the shell offers.
    @Test func whatIsSaidGoesToTheThingCalledThat() async {
        let shell = shell()
        let voice = navigator(shell)
        func place(_ said: String) -> String? {
            guard case .run(let request, _) = VoiceUnderstanding().meaning(of: said, offers: voice.offers()) else { return nil }
            return request.command == .scrollToText ? "text" : request.target?.name
        }
        _ = await voice.perform(VoiceRequest(.showSettings))
        await shell.navigationSettled()
        #expect(place("open terminal settings") == "Terminal")
        #expect(place("open privacy settings") == "Privacy & Security")
        #expect(place("scroll to font size") == "Font size")
        _ = await voice.perform(VoiceRequest(.showChief))
        await shell.navigationSettled()
        #expect(place("scroll to transport") == "text")
    }

    #if DEBUG
    /// The strip voice's bar took is given back when it ends, by a page a full-screen one covers as well.
    @Test func theBarsRoomIsGivenBack() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer { window.isHidden = true }
        root.view.layoutIfNeeded()
        let own = root.view.safeAreaInsets.top
        VoiceControlBarController.keep(root, below: own + 60) {}
        #expect(root.additionalSafeAreaInsets.top == 60)
        root.view.removeFromSuperview()
        VoiceControlBarController.keep(root, below: nil) {}
        #expect(root.additionalSafeAreaInsets.top == 0)
    }
    #endif

    @Test func aHiddenFeedIsNotOffered() async {
        let shell = shell()
        shell.feedEnabled = false
        #expect(!navigator(shell).offers().commands.contains(.showFeed))
        guard case .unavailable = await navigator(shell).perform(VoiceRequest(.showFeed)) else { return #expect(Bool(false)) }
    }

    @Test func everyWorkspaceIsNamedAndOpens() async {
        let shell = shell()
        let voice = navigator(shell)
        let named = voice.offers().named[.workspace] ?? []
        #expect(Set(named.map(\.id)) == Set(shell.store.activeWorkspaces.map(\.id)))
        for workspace in named.prefix(4) {
            _ = await voice.perform(VoiceRequest(.openWorkspace, target: workspace))
            await shell.navigationSettled()
            #expect(shell.tab == .workspaces)
            #expect(shell.workspacesPath.map(\.id) == [workspace.id])
        }
    }

    /// Every page of Settings this launch shows has a place, and asking for each place pushes its pages.
    @Test func everySettingIsReachedAndNoneIsChanged() async {
        let shell = shell()
        let voice = navigator(shell)
        let before = UserDefaults.standard.dictionaryRepresentation() as NSDictionary
        let places = SettingsPlaces.all(store: shell.store, screenSharing: false, cloud: false)
        let offered = voice.offers().named[.setting] ?? []
        #expect(Set(offered.map(\.id)) == Set(places.map(\.id)))
        #expect(Set(places.map(\.id)).count == places.count, "ids are unique")
        for place in places {
            _ = await voice.perform(VoiceRequest(.changeSetting, target: VoiceNamed(id: place.id, name: place.title)))
            await shell.navigationSettled()
            #expect(shell.tab == .settings)
            #expect(shell.settingsPath == place.path, "\(place.id)")
        }
        #expect(before.isEqual(to: UserDefaults.standard.dictionaryRepresentation()), "voice changed a setting")
    }

    /// With a window up, a move's steps wait for frames, and waiting for them must leave the main thread to draw
    /// one: opening a Settings page by voice froze the app.
    @Test func waitingForAMoveLetsTheScreenDraw() async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let stack = UINavigationController(rootViewController: UIViewController())
        window.rootViewController = stack
        window.isHidden = false
        defer { window.isHidden = true }
        NavigationTransitions.shared.track(stack)
        let shell = shell()
        shell.navigate([.tab(.settings), .settings([.terminal])])
        // The stack that was up leaves with its tab, before the second step has run.
        window.rootViewController = UIViewController()
        await shell.navigationEnded()
        #expect(shell.tab == .settings)
        #expect(shell.settingsPath == [.terminal])
    }

    /// A route added to Settings must have a place, or be named here as hidden in this launch.
    @Test func everySettingsRouteHasAPlace() {
        let shell = shell()
        let reached = Set(SettingsPlaces.all(store: shell.store, screenSharing: true, cloud: true, push: true).flatMap(\.path))
        let mac = MacRoster.acrossTeams(shell.store.teams, activeTeamID: shell.store.activeTeamID)[0].id
        let routes: [SettingsRoute] = [.account, .team, .transport, .devices, .terminal, .composer, .notifications, .acknowledgements, .help,
                                       .browser, .browserSignInsMac(mac), .folderAccess, .folderAccessMac(mac), .terminalSizing,
                                       .terminalSizingMac(mac), .screenSharing, .accentColor, .general, .appearance, .privacy, .developer,
                                       .about, .devSwitches, .feature("performance"), .feature("sessionTimeline")]
        for route in routes { #expect(reached.contains(route), "\(route)") }
        // The compiler asks for a new case here.
        for route in routes {
            switch route {
            case .account, .team, .transport, .devices, .terminal, .composer, .notifications, .acknowledgements, .help, .browser,
                 .browserSignInsMac, .folderAccess, .folderAccessMac, .terminalSizing, .terminalSizingMac, .screenSharing, .accentColor,
                 .general, .appearance, .privacy, .developer, .about, .devSwitches, .feature: break
            // Shown only behind their gates (SettingsSearchIndexTests).
            case .chiefCalls, .cloudMachines, .automations, .longPressMenus, .internalSettings: break
            }
        }
    }

    @Test func nothingItDoesChangesTheAccount() async {
        let shell = shell()
        let voice = navigator(shell)
        let before = (shell.store.workspaces, shell.store.teams.map(\.id))
        let offers = voice.offers()
        for command in VoiceCommand.allCases where ![.newTabOfKind, .switchTeam, .pick, .cancel, .end, .showHelp].contains(command) {
            let slot = VoiceSlot.allCases.first { command.slots.contains($0) }
            _ = await voice.perform(VoiceRequest(command, target: slot.flatMap { offers.named[$0]?.first }, number: 1, text: "word"))
            await shell.navigationSettled()
        }
        #expect(shell.store.workspaces.map(\.id) == before.0.map(\.id))
        #expect(shell.store.workspaces.map(\.tabStubs) == before.0.map(\.tabStubs))
        #expect(shell.store.teams.map(\.id) == before.1)
        #expect(shell.auth.isSignedIn)
    }

    @Test func behindTheAppLockItDoesNothing() async {
        let shell = shell()
        NotificationRouter.shared.appLocked = true
        defer { NotificationRouter.shared.appLocked = false }
        let was = shell.tab
        guard case .unavailable = await navigator(shell).perform(VoiceRequest(.showSettings)) else { return #expect(Bool(false)) }
        #expect(shell.tab == was)
    }

    /// An alert, or a sheet that must be answered, is the person's: voice neither answers it nor puts it away.
    @Test func aQuestionOnScreenStaysTheirs() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer { window.isHidden = true }
        let must = UIViewController()
        must.isModalInPresentation = true
        root.present(must, animated: false)
        let screen = VoiceScreen(root: root)
        #expect(screen.cover == .question)
        #expect(await screen.dismissSheet() == false)
        #expect(root.presentedViewController === must)
    }

    /// A page with words typed on it is not put away; an empty one is.
    @Test func aDraftOnScreenIsKept() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer { window.isHidden = true }
        let page = UIViewController()
        let text = UITextView()
        page.view.addSubview(text)
        root.present(page, animated: false)
        let screen = VoiceScreen(root: root)
        #expect(screen.cover == .sheet)
        text.text = "half a message"
        #expect(screen.cover == .draft)
        text.isEditable = false
        #expect(screen.cover == .sheet)
    }

    @Test func scrollingFindsTheMainListAndItsEnds() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        defer { window.isHidden = true }
        let list = UIScrollView(frame: CGRect(x: 0, y: 100, width: 390, height: 700))
        list.contentSize = CGSize(width: 390, height: 3000)
        list.contentInsetAdjustmentBehavior = .never
        let strip = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 100))
        strip.contentSize = CGSize(width: 2000, height: 100)
        root.view.addSubview(list)
        root.view.addSubview(strip)
        let screen = VoiceScreen(root: root)
        #expect(screen.mainScrollView === list)
        #expect(screen.scroll(.top) == .atEnd)
        #expect(screen.scroll(.down) == .moved)
        list.isScrollEnabled = false
        #expect(screen.scroll(.down) == .nothing)
    }
}
#endif
