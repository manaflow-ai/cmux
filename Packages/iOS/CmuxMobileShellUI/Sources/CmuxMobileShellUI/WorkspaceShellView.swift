import CMUXMobileCore
import Foundation
import CmuxMobilePairedMac
import CmuxMobileShell
import CmuxMobileShellModel
import CmuxMobileSupport
import CmuxMobileToast
import CmuxMobileWorkspace
import SwiftUI
#if os(iOS)
@preconcurrency import UIKit
#elseif os(macOS)
import AppKit
#endif

#if os(iOS)
private struct WorkspaceRootToolbarContentWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = WorkspaceRootToolbarSizing.maximumPickerWidth
}

private struct WorkspaceRootToolbarRenderContext: Equatable {
    let title: String
    let visibleSelection: WorkspaceMacSelection
    let machines: [WorkspaceFilterMachine]
    var statusLine: WorkspaceConnectionStatusLine?

    static let fallback = WorkspaceRootToolbarRenderContext(
        title: L10n.string("mobile.workspaces.macPicker.connectionLabel", defaultValue: "Computer"),
        visibleSelection: .all,
        machines: []
    )
}

private struct WorkspaceRootToolbarRenderContextKey: EnvironmentKey {
    static let defaultValue = WorkspaceRootToolbarRenderContext.fallback
}

extension EnvironmentValues {
    var workspaceRootToolbarContentWidth: CGFloat {
        get { self[WorkspaceRootToolbarContentWidthKey.self] }
        set { self[WorkspaceRootToolbarContentWidthKey.self] = newValue }
    }

    fileprivate var workspaceRootToolbarRenderContext: WorkspaceRootToolbarRenderContext {
        get { self[WorkspaceRootToolbarRenderContextKey.self] }
        set { self[WorkspaceRootToolbarRenderContextKey.self] = newValue }
    }
}

/// Geometry shared by every regular-width toolbar control. Keeping this in one
/// contract prevents the system toolbar from giving the two-line picker a
/// different glass height from the icon controls beside it.
struct WorkspaceRootToolbarSizing {
    package init() {}
    static let controlHeight: CGFloat = 44
    static let regularControlHorizontalPadding: CGFloat = 14
    static let regularControlVerticalPadding: CGFloat = 5
    static let minimumPickerWidth: CGFloat = 98
    static let maximumPickerWidth: CGFloat = 124
    private static let nonPickerWidth: CGFloat = 277

    static func pickerWidth(for contentWidth: CGFloat) -> CGFloat {
        min(
            maximumPickerWidth,
            max(minimumPickerWidth, contentWidth - nonPickerWidth)
        )
    }

    /// UIKit drops a `.principal` toolbar item wholesale when the leading
    /// controls consume nearly all of a narrow iPad sidebar. Moving the
    /// picker into the leading group keeps it present, where its label can
    /// apply the requested ellipsis instead of disappearing as a whole.
    static func usesLeadingPlacement(for contentWidth: CGFloat) -> Bool {
        contentWidth > 0 && contentWidth < nonPickerWidth + minimumPickerWidth
    }

    /// Where the computer picker goes. A phone's split sidebar reports a
    /// compact size class but is just as narrow as an iPad sidebar, and its
    /// leading toggle leaves even less room, so it takes the same fallback.
    static func usesLeadingTitlePlacement(
        contentWidth: CGFloat,
        isRegularWidth: Bool,
        hostsSidebarToggle: Bool
    ) -> Bool {
        (isRegularWidth || hostsSidebarToggle) && usesLeadingPlacement(for: contentWidth)
    }

    /// Whether the picker draws as a single ellipsis control. Only the phone
    /// split sidebar needs it: a titled picker there pushes the whole leading
    /// group into the overflow menu, while the iPad sidebar has room for it.
    static func usesIconTitleLabel(
        contentWidth: CGFloat,
        isRegularWidth: Bool,
        hostsSidebarToggle: Bool
    ) -> Bool {
        !isRegularWidth && hostsSidebarToggle && usesLeadingPlacement(for: contentWidth)
    }

    /// Titled destinations plus the create and compose controls need about
    /// 360 pt; a phone's portrait split sidebar (320 pt) switches to symbols.
    static func usesSymbolDestinationBar(for sidebarWidth: CGFloat) -> Bool {
        sidebarWidth > 0 && sidebarWidth < 360
    }
}

/// The shared root toolbar used by both primary tabs. Keeping the leading
/// controls and principal picker in one component prevents the notification
/// feed from drifting away from the workspace-list toolbar contract.
struct WorkspaceRootToolbarContent: ToolbarContent {
    @Environment(\.workspaceRootToolbarContentWidth) private var contentWidth
#if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
#endif

    let openSettings: () -> Void
    let openDevices: () -> Void
    let openChief: (() -> Void)?
    let title: String
    let isLoading: Bool
    let selection: WorkspaceMacSelection
    let select: (WorkspaceMacSelection) -> Void
    let machines: [WorkspaceFilterMachine]
    let showAddDevice: (() -> Void)?
    var gateWarningPairingIDs: Set<String> = []
    var statusLine: WorkspaceConnectionStatusLine?
    /// The phone split sidebar's toggle. It leads the group so it sits at the
    /// far leading edge the HIG reserves for it, in the same place as the
    /// detail bar's toggle once the sidebar is hidden.
    var sidebarToggle: (() -> Void)?
    /// Reports the toggle's window frame so the detail bar can line up with
    /// the row the system toolbar actually lays out.
    var sidebarToggleFrameChanged: ((CGRect) -> Void)?

    /// The phone split sidebar's top bar fits three controls, so the picker
    /// takes the Computers button's place and opens that screen from its menu.
    private var pickerReplacesDevicesButton: Bool {
        WorkspaceRootToolbarSizing.usesIconTitleLabel(
            contentWidth: contentWidth,
            isRegularWidth: horizontalSizeClass == .regular,
            hostsSidebarToggle: sidebarToggle != nil
        )
    }

    private var titlePlacement: ToolbarItemPlacement {
        if WorkspaceRootToolbarSizing.usesLeadingTitlePlacement(
            contentWidth: contentWidth,
            isRegularWidth: horizontalSizeClass == .regular,
            hostsSidebarToggle: sidebarToggle != nil
        ) {
            return .topBarLeading
        }
        return .principal
    }

    var body: some ToolbarContent {
        if let sidebarToggle {
            ToolbarItem(id: "workspace-list-sidebar-toggle-leading", placement: .topBarLeading) {
                WorkspaceSidebarToggleButton(
                    action: sidebarToggle,
                    usesSystemToolbarChrome: true
                )
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .global)
                } action: { frame in
                    sidebarToggleFrameChanged?(frame)
                }
            }
        }
        ToolbarItem(id: "workspace-list-settings", placement: .topBarLeading) {
            Button(action: openSettings) {
                MobileWorkspaceSettingsIcon()
            }
            .frame(
                minWidth: horizontalSizeClass == .regular
                    ? WorkspaceRootToolbarSizing.controlHeight
                    : nil,
                minHeight: horizontalSizeClass == .regular
                    ? WorkspaceRootToolbarSizing.controlHeight
                    : nil
            )
            .accessibilityLabel(L10n.string("mobile.workspaces.settings", defaultValue: "Settings"))
            .accessibilityIdentifier("MobileWorkspaceSettingsMenu")
        }
        ToolbarItem(id: "workspace-list-title", placement: titlePlacement) {
            WorkspaceMacTitlePicker(
                value: WorkspaceMacTitlePickerValue(
                    title: title,
                    isLoading: isLoading,
                    selection: selection,
                    machines: machines,
                    canAddDevice: showAddDevice != nil,
                    labelWidth: WorkspaceRootToolbarSizing.pickerWidth(for: contentWidth),
                    usesCompactLabelTreatment: horizontalSizeClass != .regular,
                    statusLine: statusLine,
                    usesIconLabel: pickerReplacesDevicesButton
                ),
                actions: WorkspaceMacTitlePickerActions(
                    select: select,
                    addDevice: showAddDevice,
                    openDevices: pickerReplacesDevicesButton ? openDevices : nil
                )
            )
            .equatable()
            .frame(
                minHeight: horizontalSizeClass == .regular
                    ? WorkspaceRootToolbarSizing.controlHeight
                    : nil
            )
        }
        if !pickerReplacesDevicesButton {
            ToolbarItem(id: "workspace-list-devices", placement: .topBarLeading) {
                Button(action: openDevices) {
                    MobileDevicesToolbarLabel(
                        gateWarningPairingIDs: gateWarningPairingIDs,
                        computerPairingIDs: Set(machines.map(\.id))
                    )
                }
                .frame(
                    minWidth: horizontalSizeClass == .regular
                        ? WorkspaceRootToolbarSizing.controlHeight
                        : nil,
                    minHeight: horizontalSizeClass == .regular
                        ? WorkspaceRootToolbarSizing.controlHeight
                        : nil
                )
                .accessibilityLabel(L10n.string("mobile.connections.title", defaultValue: "Computers"))
                .accessibilityIdentifier("MobileWorkspaceDevicesButton")
            }
        }
        if let openChief {
            ToolbarItem(id: "workspace-list-chief", placement: .topBarTrailing) {
                Button(action: openChief) {
                    Image(systemName: "bubble.left.and.bubble.right.fill")
                }
                .accessibilityLabel("Chief")
                .accessibilityIdentifier("MobileWorkspaceChiefButton")
            }
        }
    }
}

private struct WorkspaceRootToolbarLiveContent: ToolbarContent {
    @Environment(\.workspaceRootToolbarRenderContext) private var renderContext

    let openSettings: () -> Void
    let openDevices: () -> Void
    let openChief: (() -> Void)?
    let pendingSelection: WorkspaceMacSelection?
    let select: (WorkspaceMacSelection) -> Void
    let showAddDevice: (() -> Void)?
    var gateWarningPairingIDs: Set<String> = []
    var sidebarToggle: (() -> Void)?
    var sidebarToggleFrameChanged: ((CGRect) -> Void)?

    var body: some ToolbarContent {
        WorkspaceRootToolbarContent(
            openSettings: openSettings,
            openDevices: openDevices,
            openChief: openChief,
            title: renderContext.title,
            isLoading: pendingSelection != nil,
            selection: pendingSelection ?? renderContext.visibleSelection,
            select: select,
            machines: renderContext.machines,
            showAddDevice: showAddDevice,
            gateWarningPairingIDs: gateWarningPairingIDs,
            statusLine: renderContext.statusLine,
            sidebarToggle: sidebarToggle,
            sidebarToggleFrameChanged: sidebarToggleFrameChanged
        )
    }
}

private struct WorkspaceShellRenderPresentation {
    let selectionScope: WorkspaceMacSelectionScope
    let notificationFeedItems: [MobileNotificationFeedItem]
    let notificationUnreadCount: Int
    let notificationFeedStatus: MobileNotificationFeedStatus
    let selectedNotificationFeedMacDeviceIDs: Set<String>?
    let toolbarMachineSnapshots: WorkspaceMachineSnapshots
    let canCreateWorkspaceForSelection: Bool
}
#endif

struct WorkspaceShellView: View {
    #if os(iOS)
    #if DEBUG
    @Environment(\.releaseGateUIProbe) var releaseGateUIProbe
    #endif
    /// The Cloud tab's content, supplied by the composition root.
    @Environment(\.mobileCloudTabContent) private var cloudTabContent
    #endif
    @Bindable var store: CMUXMobileShellStore
    let signOut: @MainActor @Sendable () -> Void
    var isInitialConnectionLoading = false
    var initialConnectionTimedOut = false
    var retryInitialConnection: (() -> Void)?
    /// Present the add-device (pairing) flow from the Computers screen. `nil`
    /// hides the add affordance.
    var showAddDevice: (() -> Void)?
    var showPairingScanner: (() -> Void)?
    /// Whether Tailscale still needs its one-time Mac authorization.
    var tailscalePairingRequired = false
    var showSettings: () -> Void = {}
    var showComputers: () -> Void = {}
    /// Present the SSH computer form (PRD D6). `nil` hides SSH add actions.
    var showAddSSHComputer: (() -> Void)? = nil
    var taskComposerPresentation = MobileChildSheetPresentation()
    let compactNavigationPolicy = WorkspaceShellCompactNavigationPolicy()
    @Environment(MobileDisplaySettings.self) private var displaySettings
    @State var compactNavigationPath: [MobileWorkspacePreview.ID] = []
    @State var pendingCompactCreateNavigationWorkspaceIDs: Set<MobileWorkspacePreview.ID>?
    #if os(iOS)
    /// The logical destination, owned by the search coordinator so destination
    /// and search-scope transitions have one owner.
    private var selectedPrimaryTab: MobilePrimaryTab {
        get { primarySearchCoordinator.destination }
        nonmutating set { primarySearchCoordinator.destination = newValue }
    }
    /// One-time What's New notice: the unseen-page snapshot captured when the
    /// sheet presents, so remote list changes mid-presentation cannot mutate
    /// an open sheet.
    @Environment(MobileWhatsNewCenter.self) private var whatsNewCenter: MobileWhatsNewCenter?
    @Environment(\.mobileWhatsNewPresentationPolicy) private var whatsNewPresentationPolicy
    @Environment(\.mobileWebAppSession) private var whatsNewWebAppSession
    @Environment(\.colorScheme) private var whatsNewColorScheme
    @State private var whatsNewSheetPages: [MobileWhatsNewPage] = []
    /// Unseen pages staged for presentation, awaiting the web-page preload
    /// gate; the preload task keys off this so it is view-owned (cancelled on
    /// disappear) yet triggerable from every presentation call site.
    @State private var whatsNewCandidatePages: [MobileWhatsNewPage]?
    /// Finished preloads for the presented sheet's web pages, keyed by
    /// `listID`. Kept here so the webviews outlive sheet content rebuilds and
    /// are released when the sheet is dismissed.
    @State private var whatsNewWebLoads: [String: MobileWhatsNewWebPageLoad] = [:]
    @State private var showsWhatsNewSheet = false
    @State private var notificationNavigationPath: [MobileWorkspacePreview.ID] = []
    /// Compact Feed-tab stack: workspaces opened from Feed rows push here.
    @State private var feedNavigationPath: [MobileWorkspacePreview.ID] = []
    @State private var notificationSearchNavigationPath: [MobileWorkspacePreview.ID] = []
    @State private var workspaceSearchNavigationPath: [MobileWorkspacePreview.ID] = []
    @State private var pendingPrimarySearchWorkspaceNavigationID: MobileWorkspacePreview.ID?
    @State private var pendingPrimarySearchNotificationNavigationID: MobileWorkspacePreview.ID?
    // A NavigationStack path write only reaches UIKit while the stack is in the
    // window. Writing a push mid tab-transition (search morph still animating)
    // records the pushed state without pushing, which strands the root list
    // with the tab bar and toolbar hidden. These flags defer pending pushes to
    // the destination stack's own onAppear.
    @State private var workspacesStackIsOnScreen = false
    @State private var notificationsStackIsOnScreen = false
    // Set when a workspace is opened from search results: popping back then
    // finishes the search round on the Workspaces tab with the query cleared,
    // instead of stranding the user on a deactivated search tab whose selected
    // (tinted) search control suggests a search is still in progress.
    @State private var searchSelectionReturnsToWorkspaces = false
    @State private var rootToolbarMachineSnapshots: WorkspaceMachineSnapshots?
    @State private var rootToolbarPendingSelection: WorkspaceMacSelection?
    @State private var rootToolbarSelectionTask: Task<Void, Never>?
    @State private var rootToolbarSelectionGeneration: UInt64 = 0
    #endif
    @State private var primarySearchCoordinator = MobilePrimarySearchCoordinator()
    @State private var workspaceListFilterState = WorkspaceListFilterState()
    @State private var notificationFeedProjection = NotificationFeedProjection()
    @State private var hasPresentedSplitDetail = false
    @State private var splitColumnVisibility: NavigationSplitViewVisibility = .automatic
    /// Whether the phone split sidebar was last hidden, so a relaunch opens it
    /// the way the user left it.
    @AppStorage(MobileWorkspaceShellLayoutPolicy.splitSidebarHiddenStorageKey)
    private var splitSidebarHidden = false
    /// Set while a launch shows the hidden-by-choice sidebar only because no
    /// workspace is picked yet, so that showing is not remembered.
    @State private var splitSidebarShownUntilWorkspacePicked = false
    /// Once per shell, so a later fold or unfold keeps the user's pick. A
    /// new shell (after signing back in) starts with fresh state and runs
    /// its own launch.
    @State private var launchSelectionHandled = false
    /// The workspaces when a create started during the launch's wait, until
    /// the store selects the created one or the create fails.
    @State private var workspaceIDsBeforeLaunchCreate: Set<MobileWorkspacePreview.ID>?
    /// Set from launch until the user picks, creates or deep-links into a
    /// workspace; the phone split detail stays empty meanwhile.
    @State var splitDetailAwaitsWorkspacePick = false
    /// The workspace open when the scene was last saved, so a relaunch after
    /// the system ended the suspended app reopens it.
    @SceneStorage(MobileWorkspaceShellLayoutPolicy.openWorkspaceSceneStorageKey)
    private var sceneOpenWorkspaceID = ""
    /// A remembered workspace waiting for the workspace list to include it.
    @State private var pendingRestoredWorkspaceID: MobileWorkspacePreview.ID?
    #if os(iOS)
    /// Measured width of the split sidebar column. Feeds the root toolbar's
    /// content-width environment so the computer picker budgets against the
    /// sidebar it actually renders in, not the full screen.
    @State private var splitSidebarWidth: CGFloat = 0
    /// The phone split sidebar toggle's window frame, used to line the detail
    /// bar up with the sidebar's toolbar row.
    @State private var splitSidebarToggleFrame: CGRect = .zero
    #endif
    @AppStorage(WorkspaceMacSelection.storageKey) private var macSelection: WorkspaceMacSelection = .all
    /// Legacy fallback while the toast presenter is disabled: the old
    /// dismissible bottom banner for workspace-action failures.
    @State var workspaceActionToast: WorkspaceActionToastContent?
    var workspaceActionToastClock: any Clock<Duration> = ContinuousClock()
    @Environment(ToastCenter.self) var toasts
    @State private var pendingMacSwitchID: String?
    @State private var pendingMacSwitchGeneration: UInt64 = 0
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif

    var usesCompactStack: Bool {
        #if os(iOS)
        MobileWorkspaceShellLayoutPolicy.usesCompactStack(
            horizontalSizeClass: horizontalSizeClass,
            verticalSizeClass: verticalSizeClass
        )
        #else
        false
        #endif
    }

    /// The split layout on a phone (the unfolded iPhone Duo) moves top-level
    /// destinations into the sidebar so the bottom tab bar cannot cover the
    /// workspace detail.
    var hostsSplitDestinationsInSidebar: Bool {
        #if os(iOS)
        MobileWorkspaceShellLayoutPolicy.hostsSplitDestinationsInSidebar(
            usesCompactStack: usesCompactStack,
            isPhoneIdiom: UIDevice.current.userInterfaceIdiom == .phone
        )
        #else
        false
        #endif
    }

    /// The scaffold's physical tab, kept separate from the logical
    /// `selectedPrimaryTab` (see `MobilePrimarySearchCoordinator.scaffoldTab`).
    private var primaryScaffoldSelection: Binding<MobilePrimaryTab> {
        Binding(
            get: { primarySearchCoordinator.scaffoldTab },
            set: { primarySearchCoordinator.selectScaffoldTab($0) }
        )
    }

    private var listConnectionStatus: MobileMacConnectionStatus {
        if isInitialConnectionLoading || initialConnectionTimedOut {
            return .reconnecting
        }
        return store.workspaceListConnectionStatus
    }

    private var workspaceListIsAuthoritative: Bool {
        guard !isInitialConnectionLoading, !initialConnectionTimedOut else {
            return false
        }
        return store.workspaceListIsAuthoritative
    }

    private var canCreateWorkspaceOnForegroundConnection: Bool {
        store.connectionState == .connected
    }

    var body: some View {
        #if os(iOS)
        let presentation = workspaceShellRenderPresentation
        let toolbarRenderContext = rootToolbarRenderContext(for: presentation)
        let visibleSimulatorWorkspaceID = Self.visibleSimulatorStreamWorkspaceID(
            selectedPrimaryTab: selectedPrimaryTab,
            searchScope: primarySearchCoordinator.scope,
            usesCompactStack: usesCompactStack,
            selectedWorkspaceID: store.selectedWorkspaceID,
            compactNavigationPath: compactNavigationPath,
            notificationNavigationPath: notificationNavigationPath,
            workspaceSearchNavigationPath: workspaceSearchNavigationPath,
            notificationSearchNavigationPath: notificationSearchNavigationPath,
            feedNavigationPath: feedNavigationPath
        )
        #if os(iOS)
        GeometryReader { geometry in
            primaryScaffold(presentation: presentation)
            .background {
                NotificationFeedSearchProjectionSync(
                    searchCoordinator: primarySearchCoordinator,
                    projection: notificationFeedProjection
                )
            }
            .environment(
                \.workspaceRootToolbarContentWidth,
                !usesCompactStack && splitSidebarWidth > 0
                    ? splitSidebarWidth
                    : geometry.size.width
            )
            .environment(\.workspaceRootToolbarRenderContext, toolbarRenderContext)
            .onChange(of: primarySearchCoordinator.isPresented) { _, isPresented in
                store.recordAppEvent(
                    isPresented ? .searchPresented : .searchDismissed,
                    detail: .searchScope(diagnosticSearchScope)
                )
                if !isPresented {
                    consumePendingPrimarySearchNavigation(for: selectedPrimaryTab)
                }
            }
            .onChange(of: displaySettings.feedReplacesNotifications, initial: true) { _, replaces in
                // A hidden destination cannot stay selected; the Feed is its
                // replacement.
                if replaces, selectedPrimaryTab == .notifications {
                    selectedPrimaryTab = .feed
                }
            }
            .onChange(of: store.supportsChief, initial: true) { _, supported in
                if !supported, selectedPrimaryTab == .home {
                    selectedPrimaryTab = .workspaces
                }
            }
            .onChange(of: selectedPrimaryTab) { oldValue, newValue in
                store.recordAppEvent(
                    .primaryTabSelected,
                    detail: .primaryTab(diagnosticPrimaryTab(newValue))
                )
                if oldValue == .search, newValue != .search {
                    notificationSearchNavigationPath = []
                    workspaceSearchNavigationPath = []
                    searchSelectionReturnsToWorkspaces = false
                }
            }
            .onChange(of: visibleSimulatorWorkspaceID) { previousWorkspaceID, workspaceID in
                guard let previousWorkspaceID,
                      previousWorkspaceID != workspaceID else { return }
                store.stopActiveMobileSimulatorStream(in: previousWorkspaceID)
            }
            .onChange(of: workspaceSearchNavigationPath) { _, path in
                guard path.isEmpty, searchSelectionReturnsToWorkspaces else { return }
                searchSelectionReturnsToWorkspaces = false
                guard selectedPrimaryTab == .search else { return }
                primarySearchCoordinator.workspaces = ""
                selectedPrimaryTab = .workspaces
            }
            .onChange(of: store.deeplinkWorkspaceNavigationRequest) { _, request in
                guard request != nil else { return }
                consumeDeeplinkNavigationRequestIfNeeded()
            }
            .onChange(of: pendingRestoredWorkspaceIsListed) { _, isListed in
                guard isListed else { return }
                restorePendingWorkspaceIfListed()
            }
            .onChange(of: openWorkspaceID) { _, id in
                rememberOpenWorkspace(id)
            }
            .onChange(of: store.selectedWorkspaceID) { _, selectedWorkspaceID in
                guard MobileWorkspaceShellLayoutPolicy.selectionEndsLaunchWaitForCreate(
                    selectedWorkspaceID: selectedWorkspaceID,
                    workspaceIDsBeforeCreate: workspaceIDsBeforeLaunchCreate
                ) else { return }
                noteWorkspacePicked()
            }
            .onAppear {
                store.recordAppEvent(
                    .primaryTabSelected,
                    detail: .primaryTab(diagnosticPrimaryTab(selectedPrimaryTab))
                )
                updateRootToolbarMachineSnapshots(presentation.toolbarMachineSnapshots)
                beginLaunchWorkspacePickIfNeeded()
                consumeDeeplinkNavigationRequestIfNeeded()
            }
            .onChange(of: presentation.toolbarMachineSnapshots) { _, snapshots in
                updateRootToolbarMachineSnapshots(snapshots)
            }
            .onChange(of: presentation.notificationFeedItems, initial: true) { _, items in
                notificationFeedProjection.update(items: items)
            }
        }
        #endif
        #else
        workspaceTabContent(canCreateWorkspaceForSelection: canCreateWorkspaceForMacSelection)
        .onAppear {
            consumeDeeplinkNavigationRequestIfNeeded()
        }
        #endif
    }

    #if os(iOS)
    /// Primary destinations retain their own navigation across tab switches.
    /// Workspace tabs keep split navigation at regular widths.
    private func primaryScaffold(presentation: WorkspaceShellRenderPresentation) -> some View {
        MobilePrimaryTabScaffold(
            selection: primaryScaffoldSelection,
            searchCoordinator: primarySearchCoordinator,
            notificationUnreadCount: presentation.notificationUnreadCount,
            feedNeedsInputCountProvider: {
                presentation.selectionScope.agentFeedNeedsInputCount(
                    from: store.agentFeedItems
                )
            },
            showsNotificationsTab: !displaySettings.feedReplacesNotifications,
            homeContent: store.supportsChief ? AnyView(chiefHomeContent) : nil,
            // The sidebar's destination bar carries compose while it hosts
            // destinations.
            taskComposerAction: (usesCompactStack && !compactNavigationPath.isEmpty)
                || hostsSplitDestinationsInSidebar
                ? nil
                : taskComposerAction
        ) {
            workspaceTabContent(
                presentation: presentation
            )
        } feed: {
            NavigationStack(path: $feedNavigationPath) {
                agentFeedStoreView(
                    for: presentation,
                    isActive: selectedPrimaryTab == .feed
                )
                    .toolbar {
                        if feedNavigationPath.isEmpty {
                            rootToolbarContent
                        }
                    }
                    .navigationDestination(for: MobileWorkspacePreview.ID.self) { workspaceID in
                        workspaceDestination(
                            for: workspaceID,
                            createWorkspace: createWorkspaceInCompactStack,
                            canCreateWorkspaceForSelection: presentation.canCreateWorkspaceForSelection
                        )
                        .mobileToolbarVisibility(.hidden, for: .tabBar)
                    }
            }
            // The root stack owns the shared picker toolbar. Keep its title
            // region inline so the list and Feed start directly below it.
            .mobileInlineNavigationTitle()
        } notifications: {
            if !usesCompactStack {
                workspaceTabContent(presentation: presentation)
            } else {
            NavigationStack(path: $notificationNavigationPath) {
                NotificationFeedStoreView(
                    store: store,
                    items: presentation.notificationFeedItems,
                    status: presentation.notificationFeedStatus,
                    projection: notificationFeedProjection,
                    selectedMacDeviceIDs: presentation.selectedNotificationFeedMacDeviceIDs
                )
                    .toolbar {
                        if notificationNavigationPath.isEmpty {
                            rootToolbarContent
                        }
                    }
                    .navigationDestination(for: MobileWorkspacePreview.ID.self) { workspaceID in
                        workspaceDestination(
                            for: workspaceID,
                            createWorkspace: createWorkspaceInCompactStack,
                            canCreateWorkspaceForSelection: presentation.canCreateWorkspaceForSelection
                        )
                        .mobileToolbarVisibility(.hidden, for: .tabBar)
                }
            }
            // The root stack owns the shared picker toolbar. Keep its title
            // region inline so the list starts directly below it.
            .mobileInlineNavigationTitle()
            .onAppear {
                notificationsStackIsOnScreen = true
                consumePendingPrimarySearchNavigation(for: .notifications)
            }
            .onDisappear {
                notificationsStackIsOnScreen = false
            }
            .onChange(of: pendingPrimarySearchNotificationNavigationID) { _, _ in
                consumePendingPrimarySearchNavigation(for: .notifications)
            }
            }
        } cloud: {
            // Supplied by the composition root; the shell owns no Cloud code.
            cloudTabContent?.makeView()
        } search: {
            primarySearchTabContent(presentation: presentation)
        }
    }

    /// Home is a negotiated destination. Keeping the unavailable state in the
    /// destination itself means a stale tab selection degrades to a useful
    /// explanation during reconnect instead of leaving a blank tab.
    private var chiefHomeContent: some View {
        Group {
            if let client = store.makeChiefClient() {
                ChiefHomeView(client: client)
                    // Chief RPC clients are bound to the selected Mac. Reset
                    // the list/transcript state when that connection changes
                    // so a Home view never shows the previous Mac's rows.
                    .id("\(store.connectedMacDeviceID ?? "unknown"):\(store.connectedMacInstanceTag ?? "")")
            } else {
                ContentUnavailableView(
                    "Chief unavailable",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("Connect to a Mac that supports Chief.")
                )
            }
        }
    }

    #endif

    #if os(iOS)
    private func workspaceTabContent(
        presentation: WorkspaceShellRenderPresentation
    ) -> some View {
        workspaceActionToastOverlay {
            layoutContent(presentation: presentation)
        }
    }
    #else
    private func workspaceTabContent(canCreateWorkspaceForSelection: Bool) -> some View {
        workspaceActionToastOverlay {
            layoutContent(canCreateWorkspaceForSelection: canCreateWorkspaceForSelection)
        }
    }
    #endif

    private var primarySearchNavigationPath: Binding<[MobileWorkspacePreview.ID]> {
        switch primarySearchCoordinator.scope {
        case .workspaces: $workspaceSearchNavigationPath
        case .notifications: $notificationSearchNavigationPath
        case .feed: .constant([])
        }
    }

    private func primarySearchTabContent(
        presentation: WorkspaceShellRenderPresentation
    ) -> some View {
        workspaceActionToastOverlay {
            MobilePrimarySearchNavigationStack(
                path: primarySearchNavigationPath,
                selection: $primarySearchCoordinator.destination,
                searchCoordinator: primarySearchCoordinator
            ) {
                Group {
                    switch primarySearchCoordinator.scope {
                    case .workspaces:
                        MobilePrimaryWorkspaceSearchContentHost(
                            searchCoordinator: primarySearchCoordinator
                        ) { searchText in
                            workspaceList(
                                navigationStyle: .push,
                                searchText: searchText,
                                canCreateWorkspaceForSelection: presentation.canCreateWorkspaceForSelection,
                                showsNavigationToolbar: true,
                                selectWorkspaceAction: selectWorkspaceFromSearch,
                                createWorkspaceAction: createWorkspaceFromSearch,
                                createWorkspaceInGroupAction: createWorkspaceInGroupFromSearchClosure,
                                createWorkspaceGroupAction: createWorkspaceGroupFromSearchClosure
                            )
                        }
                    case .feed:
                        agentFeedStoreView(for: presentation)
                    case .notifications:
                        NotificationFeedStoreView(
                            store: store,
                            items: presentation.notificationFeedItems,
                            status: presentation.notificationFeedStatus,
                            projection: notificationFeedProjection,
                            selectedMacDeviceIDs: presentation.selectedNotificationFeedMacDeviceIDs
                        )
                    }
                }
                .toolbar {
                    if primarySearchNavigationPath.wrappedValue.isEmpty {
                        rootToolbarContent
                    }
                }
            } destination: { workspaceID in
                workspaceDestination(
                    for: workspaceID,
                    createWorkspace: createWorkspaceInCompactStack,
                    canCreateWorkspaceForSelection: presentation.canCreateWorkspaceForSelection
                )
            }
        }
    }

    @ViewBuilder
    private func workspaceActionToastOverlay<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        // If the presenter is re-enabled, failures surface through the
        // app-wide toast layer; the legacy bottom banner remains the fallback.
        ZStack(alignment: .bottom) {
            content()
            if let workspaceActionToast {
                WorkspaceActionToast(
                    content: workspaceActionToast,
                    clock: workspaceActionToastClock,
                    dismiss: dismissWorkspaceActionToast
                )
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .accessibilityIdentifier("MobileWorkspaceActionToast")
            }
        }
    }

    #if os(iOS)
    private func layoutContent(presentation: WorkspaceShellRenderPresentation) -> some View {
        Group {
            if usesCompactStack {
                stackLayout(
                    canCreateWorkspaceForSelection: presentation.canCreateWorkspaceForSelection
                )
            } else {
                splitLayout(presentation: presentation)
            }
        }
        // `initial` gives the coordinator the launch layout before any
        // scaffold callback can arrive.
        .onChange(of: usesCompactStack, initial: true) { wasCompact, isCompact in
            let carriedWorkspaceID = isCompact
                ? MobileWorkspaceShellLayoutPolicy.workspaceCarriedIntoCompactStack(
                    hasPresentedSplitDetail: hasPresentedSplitDetail,
                    splitDetailAwaitsWorkspacePick: splitDetailAwaitsWorkspacePick,
                    selectedWorkspaceID: store.selectedWorkspaceID
                )
                : nil
            #if os(iOS)
            primarySearchCoordinator.updateLayout(
                isCompact: isCompact,
                hostsDestinationsInSidebar: hostsSplitDestinationsInSidebar,
                opensWorkspace: carriedWorkspaceID != nil
            )
            if isCompact {
                splitColumnVisibility = MobileWorkspaceShellLayoutPolicy.splitColumnVisibilityWhileCompactStack(
                    splitColumnVisibility,
                    isPhoneIdiom: UIDevice.current.userInterfaceIdiom == .phone
                )
            }
            #endif
            if let path = MobileWorkspaceShellLayoutPolicy.compactStackPathAfterLayoutChange(
                wasCompact: wasCompact,
                isCompact: isCompact,
                carriedWorkspaceID: carriedWorkspaceID
            ) {
                compactNavigationPath = path
            }
        }
        #if os(iOS)
        .taskComposerPresentation(
            isPresented: taskComposerPresentation.isPresented,
            onDismiss: taskComposerPresentation.didDismiss
        ) { launch, switchDraft in
            TaskComposerSheet(
                store: store,
                launchIntent: launch.intent,
                onSwitchDraft: switchDraft,
                submitTaskComposer: submitTaskComposerFromShell
            )
        }
        // Wait for the first remote-list attempt before presenting, so a
        // cached native page cannot overtake a newer remote announcement.
        // A failed fetch still permits the cached/offline pages.
        .onAppear {
            presentWhatsNewIfNeeded()
        }
        // `.task` (not an unstructured Task in onAppear) so the refresh and
        // paired-Mac load are owned by the view: cancelled on disappear and
        // never running concurrently across repeated shell appearances. The
        // explicit cancellation checks matter because `refresh()` absorbs a
        // cancelled load into its cache-wins error handling instead of
        // rethrowing, which would otherwise let this task keep working for a
        // view that is already gone.
        .task {
            await whatsNewCenter?.refresh()
            guard !Task.isCancelled else { return }
            await store.loadPairedMacs()
            guard !Task.isCancelled else { return }
            presentWhatsNewIfNeeded()
        }
        .onChange(of: store.pairedMacs.isEmpty) { _, _ in
            presentWhatsNewIfNeeded()
        }
        // The staged candidate's preload gate: web pages load into live
        // webviews BEFORE the sheet presents, so the sheet never surfaces
        // with a page still loading behind it. `.task(id:)` (not a Task in
        // presentWhatsNewIfNeeded) so the preload is view-owned and a
        // candidate upgraded by a late refresh restarts the gate.
        .task(id: whatsNewCandidateID) {
            await preloadAndPresentWhatsNew()
        }
        .sheet(isPresented: $showsWhatsNewSheet, onDismiss: {
            // Release the preloaded webviews only after the dismissal
            // animation finished; clearing at gate time would blank the
            // still-visible sheet content mid-animation.
            whatsNewSheetPages = []
            whatsNewWebLoads = [:]
        }) {
            // Presentation sizing lives inside the sheet: fitted to content
            // for each selected native page, full height for web pages and
            // accessibility type.
            MobileWhatsNewSheet(
                pages: whatsNewSheetPages,
                allowedWebHosts: whatsNewCenter?.allowedWebHosts ?? [],
                webLoads: whatsNewWebLoads,
                dismiss: { showsWhatsNewSheet = false }
            )
            // Acknowledge on the sheet's ACTUAL appearance, not at gate time:
            // a competing presentation (e.g. a state-restored Settings sheet)
            // can swallow this presentation entirely, and gate-time
            // acknowledgement would burn the marker for pages nobody saw.
            // First appearance still acknowledges everything shown, so a kill
            // mid-presentation cannot re-show the sheet forever.
            .onAppear {
                whatsNewCenter?.acknowledge(whatsNewSheetPages)
            }
        }
        #endif
        .accessibilityIdentifier("MobileWorkspaceShell")
    }
    #else
    private func layoutContent(canCreateWorkspaceForSelection: Bool) -> some View {
        splitLayout(canCreateWorkspaceForSelection: canCreateWorkspaceForSelection)
            .accessibilityIdentifier("MobileWorkspaceShell")
    }
    #endif

    #if os(iOS)
    /// Bound on the whole pre-presentation preload (all pages load
    /// concurrently). Generous enough for a slow cellular page, short enough
    /// that a stalled page cannot postpone the notice indefinitely: pages
    /// that miss it are dropped unacknowledged and try again next launch.
    private static let whatsNewPreloadDeadline: Duration = .seconds(10)

    /// Stages the one-time What's New sheet when there are unseen pages.
    /// Pairing requirements must be visible before the first Mac is
    /// discovered, so this gate cannot depend on a nonempty computer list.
    /// Staging is not presenting: the preload gate
    /// (`preloadAndPresentWhatsNew`) presents only once every page in the
    /// sheet renders immediately. Acknowledgement happens in the sheet
    /// content's `onAppear` (first actual presentation, not on dismiss):
    /// early enough that a kill mid-presentation cannot re-show the sheet
    /// forever, late enough that a swallowed presentation (a state-restored
    /// sheet already occupying the presenter) never marks pages as seen.
    private func presentWhatsNewIfNeeded() {
        guard let whatsNewCenter, whatsNewCenter.hasCompletedInitialRefresh,
              !showsWhatsNewSheet,
              !whatsNewPresentationPolicy.suppressLaunchPresentation else { return }
        let pages = whatsNewCenter.unseenPages
        guard !pages.isEmpty else { return }
        whatsNewCandidatePages = pages
    }

    /// The staged candidate's task identity: page identity (not count), so a
    /// candidate re-staged with the same pages does not restart an in-flight
    /// preload, while a late refresh that changes the page set does.
    private var whatsNewCandidateID: String? {
        whatsNewCandidatePages.map { pages in
            pages.map(\.listID).joined(separator: "|")
        }
    }

    /// Presents the staged candidate once its content is ready. Native
    /// feature pages are compiled in and always ready; web pages preload
    /// into live webviews first, and a page that fails or misses the
    /// deadline is dropped from THIS presentation without acknowledgement
    /// (same policy as the offline skip in `unseenPages`), so it returns on
    /// a later launch instead of presenting a sheet that shows loading UI.
    private func preloadAndPresentWhatsNew() async {
        guard let pages = whatsNewCandidatePages, !showsWhatsNewSheet else { return }
        let allowedHosts = whatsNewCenter?.allowedWebHosts ?? []
        var loads: [String: MobileWhatsNewWebPageLoad] = [:]
        for page in pages {
            if case .web(let url) = page.body {
                loads[page.listID] = MobileWhatsNewWebPageLoad(
                    url: url,
                    allowedHosts: allowedHosts,
                    webAppSession: whatsNewWebAppSession,
                    deadline: Self.whatsNewPreloadDeadline,
                    initialInterfaceStyle: whatsNewColorScheme == .dark ? .dark : .light
                )
            }
        }
        // Loads run concurrently from init; each settles by its own deadline,
        // so awaiting them in sequence is bounded and cannot hang this task.
        for load in loads.values {
            _ = await load.outcome()
        }
        guard !Task.isCancelled else { return }
        whatsNewCandidatePages = nil
        // The remote list can change during the bounded preload window, so
        // re-check visibility now instead of trusting the staging snapshot.
        guard let whatsNewCenter else { return }
        let stillUnseen = Set(whatsNewCenter.unseenPages.map(\.listID))
        let readyPages = pages.filter { page in
            guard stillUnseen.contains(page.listID) else { return false }
            switch page.body {
            case .features, .pairingSetup:
                return true
            case .web:
                return loads[page.listID]?.phase == .loaded
            }
        }
        guard !readyPages.isEmpty, !showsWhatsNewSheet else { return }
        whatsNewSheetPages = readyPages
        whatsNewWebLoads = loads.filter { $0.value.phase == .loaded }
        showsWhatsNewSheet = true
    }
    #endif

    private func stackLayout(canCreateWorkspaceForSelection: Bool) -> some View {
        NavigationStack(path: $compactNavigationPath) {
            MobilePrimaryWorkspaceSearchHost(
                searchCoordinator: primarySearchCoordinator,
                taskComposerAction: taskComposerAction
            ) { searchText in
                workspaceList(
                    navigationStyle: .push,
                    searchText: searchText,
                    canCreateWorkspaceForSelection: canCreateWorkspaceForSelection
                )
            }
            .toolbar {
                if compactNavigationPath.isEmpty {
                    rootToolbarContent
                }
            }
            .navigationDestination(for: MobileWorkspacePreview.ID.self) { workspaceID in
                workspaceDestination(
                    for: workspaceID,
                    createWorkspace: createWorkspaceInCompactStack,
                    canCreateWorkspaceForSelection: canCreateWorkspaceForSelection,
                    backButtonConfiguration: WorkspaceBackButtonConfiguration(
                        unreadCount: unreadWorkspaceCount(excluding: workspaceID),
                        badgeContrast: .darkBackground,
                        action: popCompactStack
                    )
                )
                    #if os(iOS)
                    .mobileToolbarVisibility(.hidden, for: .tabBar, .bottomBar)
                    #endif
                    // Only on the pushed compact stack (where a back button
                    // exists): replace the system back button with a custom one
                    // that folds the unread-workspace count INTO the same button
                    // ("‹ 3"). Hiding the system button disables the interactive
                    // swipe-back, so re-enable it via InteractiveSwipeBackEnabler.
                    .navigationBarBackButtonHidden(true)
                    .background(InteractiveSwipeBackEnabler())
            }
        }
        .mobileInlineNavigationTitle()
        .onChange(of: store.selectedWorkspaceID) { _, selectedWorkspaceID in
            if let createdPath = compactNavigationPolicy.pathForCreatedWorkspaceSelection(
                currentPath: compactNavigationPath,
                selectedWorkspaceID: selectedWorkspaceID,
                existingWorkspaceIDs: pendingCompactCreateNavigationWorkspaceIDs
            ) {
                pendingCompactCreateNavigationWorkspaceIDs = nil
                compactNavigationPath = createdPath
                autoOpenSelectedWorkspaceForSoakIfNeeded()
                return
            }
            compactNavigationPath = compactNavigationPolicy.pathForSelectionChange(
                currentPath: compactNavigationPath,
                selectedWorkspaceID: selectedWorkspaceID,
                visibleWorkspaceIDs: Set(store.workspaces.map(\.id)),
                listIsAuthoritative: workspaceListIsAuthoritative
            )
            autoOpenSelectedWorkspaceForSoakIfNeeded()
        }
        .onChange(of: compactNavigationPath) { _, path in
            guard let selectedWorkspaceID = path.last else {
                return
            }
            pendingCompactCreateNavigationWorkspaceIDs = nil
            guard store.selectedWorkspaceID != selectedWorkspaceID else {
                return
            }
            store.selectedWorkspaceID = selectedWorkspaceID
        }
        .onChange(of: store.workspaces.map(\.id)) { _, workspaceIDs in
            compactNavigationPath = compactNavigationPolicy.pathForVisibleWorkspaceIDsChange(
                currentPath: compactNavigationPath,
                visibleWorkspaceIDs: Set(workspaceIDs),
                selectedWorkspaceID: store.selectedWorkspaceID,
                listIsAuthoritative: workspaceListIsAuthoritative
            )
            autoOpenSelectedWorkspaceForSoakIfNeeded()
        }
        .onAppear {
            workspacesStackIsOnScreen = true
            #if os(iOS) && DEBUG
            if let releaseGateUIProbe, releaseGateUIProbe.awaitsVisibleRows {
                releaseGateUIProbe.closeWorkspace = { popCompactStack() }
            }
            #endif
            autoOpenSelectedWorkspaceForSoakIfNeeded()
            consumePendingPrimarySearchNavigation(for: .workspaces)
        }
        .onDisappear {
            workspacesStackIsOnScreen = false
        }
        .onChange(of: pendingPrimarySearchWorkspaceNavigationID) { _, _ in
            consumePendingPrimarySearchNavigation(for: .workspaces)
        }
    }

    private func openTaskComposer() {
        taskComposerPresentation.present()
    }

    private var taskComposerAction: (() -> Void)? {
        guard store.supportsTaskComposer else { return nil }
        return openTaskComposer
    }

    #if os(iOS)
    private func splitLayout(presentation: WorkspaceShellRenderPresentation) -> some View {
        let destinationShortcuts: WorkspaceSidebarDestinationShortcuts? = splitSidebarDestinationShortcuts(
            unreadCount: presentation.notificationUnreadCount
        )
        return NavigationSplitView(columnVisibility: $splitColumnVisibility) {
            #if os(iOS)
            splitSidebar(presentation: presentation)
                .navigationSplitViewColumnWidth(min: 320, ideal: 380, max: 440)
            #else
            MobilePrimaryWorkspaceSearchHost(
                searchCoordinator: primarySearchCoordinator,
                taskComposerAction: taskComposerAction
            ) { searchText in
                workspaceList(
                    navigationStyle: .sidebar,
                    searchText: searchText,
                    canCreateWorkspaceForSelection: presentation.canCreateWorkspaceForSelection
                )
            }
            .navigationSplitViewColumnWidth(min: 320, ideal: 380, max: 440)
            #endif
        } detail: {
            workspaceDestination(
                for: splitDetailWorkspaceID,
                createWorkspace: createWorkspaceIfConnected,
                canCreateWorkspaceForSelection: presentation.canCreateWorkspaceForSelection,
                safeAreaContext: splitColumnVisibility == .detailOnly ? .fullWidth : .splitSidebarVisible,
                toggleSidebar: toggleSplitSidebar,
                showsSidebarToggle: splitColumnVisibility == .detailOnly,
                sidebarDestinationShortcuts: destinationShortcuts,
                sidebarToolbarRowFrame: splitSidebarToolbarRowFrame,
                fallsBackToSelectedWorkspace: MobileWorkspaceShellLayoutPolicy.splitDetailFallsBackToFirstWorkspace(
                    hostsSplitDestinationsInSidebar: hostsSplitDestinationsInSidebar
                )
            )
        }
        .navigationSplitViewStyle(.balanced)
        .mobileToolbarVisibility(
            hostsSplitDestinationsInSidebar ? .hidden : .automatic,
            for: .tabBar
        )
        .onChange(of: splitColumnVisibility) { _, visibility in
            guard hostsSplitDestinationsInSidebar,
                  !splitSidebarShownUntilWorkspacePicked else { return }
            splitSidebarHidden = MobileWorkspaceShellLayoutPolicy.splitSidebarIsHidden(visibility)
        }
        .onAppear {
            hasPresentedSplitDetail = true
            // `.automatic` lets portrait collapse the sidebar while the binding
            // still reads `.automatic`, which hides the detail's show-sidebar
            // control. An explicit state keeps the toggle reachable.
            beginLaunchWorkspacePickIfNeeded()
            if hostsSplitDestinationsInSidebar, splitColumnVisibility == .automatic {
                let hasSelectedWorkspace = splitDetailWorkspaceID != nil
                splitSidebarShownUntilWorkspacePicked = !hasSelectedWorkspace && splitSidebarHidden
                splitColumnVisibility = MobileWorkspaceShellLayoutPolicy.launchSplitColumnVisibility(
                    sidebarWasHidden: splitSidebarHidden,
                    hasSelectedWorkspace: hasSelectedWorkspace
                )
            }
            #if os(iOS) && DEBUG
            if let releaseGateUIProbe, releaseGateUIProbe.awaitsVisibleRows {
                releaseGateUIProbe.closeWorkspace = {
                    withAnimation {
                        store.selectedWorkspaceID = nil
                        splitColumnVisibility = .all
                    }
                }
            }
            #endif
        }
    }
    #else
    private func splitLayout(canCreateWorkspaceForSelection: Bool) -> some View {
        NavigationSplitView(columnVisibility: $splitColumnVisibility) {
            MobilePrimaryWorkspaceSearchHost(
                searchCoordinator: primarySearchCoordinator,
                taskComposerAction: taskComposerAction
            ) { searchText in
                workspaceList(
                    navigationStyle: .sidebar,
                    searchText: searchText,
                    canCreateWorkspaceForSelection: canCreateWorkspaceForSelection
                )
            }
            .navigationSplitViewColumnWidth(min: 320, ideal: 380, max: 440)
        } detail: {
            workspaceDestination(
                for: store.selectedWorkspaceID,
                createWorkspace: createWorkspaceIfConnected,
                canCreateWorkspaceForSelection: canCreateWorkspaceForSelection,
                safeAreaContext: splitColumnVisibility == .detailOnly ? .fullWidth : .splitSidebarVisible,
                toggleSidebar: toggleSplitSidebar,
                showsSidebarToggle: splitColumnVisibility == .detailOnly
            )
        }
        .navigationSplitViewStyle(.balanced)
        .onAppear {
            hasPresentedSplitDetail = true
        }
    }
    #endif

    #if os(iOS)
    /// The workspace tab's split sidebar. Top-level destination navigation is
    /// provided by the system tab bar; this sidebar owns workspace search and
    /// the Mac picker.
    private func splitSidebar(presentation: WorkspaceShellRenderPresentation) -> some View {
        let selectedMacDeviceIDs = presentation.selectedNotificationFeedMacDeviceIDs
        let notificationItems = presentation.notificationFeedItems
        // On a phone the root toolbar leads with the toggle; on iPad it trails
        // the workspace list's controls.
        let listSidebarToggleAction: (() -> Void)? = hostsSplitDestinationsInSidebar
            ? nil
            : { toggleSplitSidebar() }
        let rootSidebarToggle: (() -> Void)? = hostsSplitDestinationsInSidebar
            ? { toggleSplitSidebar() }
            : nil
        return Group {
            switch splitSidebarDestination {
            case .home:
                chiefHomeContent
            case .feed:
                agentFeedStoreView(for: presentation)
            case .notifications:
                NotificationFeedStoreView(
                    store: store,
                    items: notificationItems,
                    status: presentation.notificationFeedStatus,
                    projection: notificationFeedProjection,
                    selectedMacDeviceIDs: selectedMacDeviceIDs
                )
            case .cloud where cloudTabContent != nil:
                // The sidebar column already owns a navigation container and
                // the destination bar, so Cloud renders inside it rather than
                // bringing a stack of its own.
                cloudTabContent?.makeEmbeddedView()
            case .workspaces, .cloud, .search:
                workspaceList(
                    navigationStyle: .sidebar,
                    searchText: primarySearchCoordinator.searchDestinationText(for: .workspaces),
                    canCreateWorkspaceForSelection: presentation.canCreateWorkspaceForSelection,
                    sidebarToggleAction: listSidebarToggleAction
                )
            }
        }
        .toolbar {
            splitSidebarToolbar(unreadCount: presentation.notificationUnreadCount)
        }
        .toolbar {
            rootToolbarContent(sidebarToggle: rootSidebarToggle)
        }
        // Keep NavigationSplitView's synthesized control out of the toolbar.
        // The shared custom action is owned by this sidebar while open and by
        // the detail bar after the sidebar is hidden.
        .toolbar(removing: .sidebarToggle)
        .searchable(
            text: splitSearchText,
            isPresented: splitSearchPresentation,
            prompt: splitSearchPrompt
        )
        .searchScopes(splitSearchScope, activation: .onSearchPresentation) {
            Text(L10n.string("mobile.tabs.workspaces", defaultValue: "Workspaces"))
                .tag(MobilePrimarySearchScope.workspaces)
            Text(L10n.string("mobile.tabs.feed", defaultValue: "Feed"))
                .tag(MobilePrimarySearchScope.feed)
            Text(L10n.string("mobile.tabs.notifications", defaultValue: "Notifications"))
                .tag(MobilePrimarySearchScope.notifications)
        }
        .onSubmit(of: .search) {
            _ = primarySearchCoordinator.commitSubmit()
        }
        // Keep the sidebar's navigation container opaque through the status
        // bar. A plain view background only paints the list's content bounds,
        // leaving the top safe area to the split view's default system color.
        .mobileNavigationContainerBackground(Color(uiColor: .systemGroupedBackground))
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            splitSidebarWidth = width
        }
    }

    /// The sidebar toolbar row the detail bar lines up with: set only on a
    /// phone split layout once the sidebar's toggle has laid out. The last
    /// reading is kept while the sidebar is hidden, so the detail bar stays on
    /// the same row as the sidebar opens and closes.
    private var splitSidebarToolbarRowFrame: CGRect? {
        guard hostsSplitDestinationsInSidebar,
              splitSidebarToggleFrame.height > 0 else { return nil }
        return splitSidebarToggleFrame
    }

    /// The destination the split sidebar currently shows. While search is
    /// presented the sidebar follows the search scope, so switching scope
    /// chips swaps the result list in place instead of presenting whichever
    /// destination was selected before the search began.
    private var splitSidebarDestination: MobilePrimaryTab {
        if primarySearchCoordinator.isPresented || selectedPrimaryTab == .search {
            return primarySearchCoordinator.scope.primaryTab
        }
        return selectedPrimaryTab
    }

    /// The split sidebar's own toolbar items: the hosted-destinations chrome on
    /// a phone, or the trailing toggle for sidebar destinations that have no
    /// workspace-list toolbar of their own.
    /// - Parameter unreadCount: The notification badge count for the destination bar.
    @ToolbarContentBuilder
    private func splitSidebarToolbar(unreadCount: Int) -> some ToolbarContent {
        if hostsSplitDestinationsInSidebar {
            hostedDestinationsSidebarToolbar(unreadCount: unreadCount)
        } else if splitSidebarDestination == .notifications
            || splitSidebarDestination == .feed
            || (splitSidebarDestination == .cloud && cloudTabContent != nil) {
            ToolbarItem(placement: .topBarTrailing) {
                // Notifications has no WorkspaceListView toolbar, so the
                // sidebar owns its trailing control directly in this path.
                WorkspaceSidebarToggleButton(
                    action: toggleSplitSidebar,
                    usesSystemToolbarChrome: true
                )
            }
        }
    }

    /// The sidebar chrome while it hosts top-level destinations: the
    /// destination bar along the bottom. The toggle leads the shared root
    /// toolbar (see `rootToolbarContent(sidebarToggle:)`).
    @ToolbarContentBuilder
    private func hostedDestinationsSidebarToolbar(unreadCount: Int) -> some ToolbarContent {
        splitSidebarBottomBar(unreadCount: unreadCount)
    }

    @ToolbarContentBuilder
    private func splitSidebarBottomBar(unreadCount: Int) -> some ToolbarContent {
        ToolbarItem(placement: .bottomBar) {
            // iOS 26 already wraps a bottom-bar item in its own glass capsule.
            // A segmented Picker adds a second capsule inside it, producing
            // the doubled control shown in the iPad sidebar. These plain
            // buttons keep the toolbar's single surface and communicate the
            // selection with hierarchy and tint instead of nested chrome.
            WorkspaceSidebarDestinationControl(
                selection: splitSidebarDestinationSelection,
                items: splitSidebarDestinationItems(unreadCount: unreadCount),
                usesSymbols: WorkspaceRootToolbarSizing.usesSymbolDestinationBar(
                    for: splitSidebarWidth
                )
            )
        }
        if #available(iOS 26.0, *) {
            ToolbarSpacer(.flexible, placement: .bottomBar)
        }
        if let taskComposerAction {
            ToolbarItem(placement: .bottomBar) {
                Button(action: taskComposerAction) {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel(
                    L10n.string("mobile.taskComposer.button.accessibilityLabel", defaultValue: "New Task")
                )
                .accessibilityHint(
                    L10n.string("mobile.taskComposer.button.accessibilityHint", defaultValue: "Opens the task composer.")
                )
                .accessibilityIdentifier("MobileTaskComposerButton")
            }
        }
    }

    private struct WorkspaceSidebarDestinationControl: View {
        let selection: Binding<MobilePrimaryTab>
        let items: [WorkspaceSidebarDestinationShortcuts.Item]
        /// Symbols instead of titles, so a narrow sidebar keeps room for the
        /// create and compose controls in the same bar.
        var usesSymbols = false

        var body: some View {
            HStack(spacing: 0) {
                ForEach(items) { item in
                    destinationButton(item)
                }
            }
            .frame(minHeight: 44)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityIdentifier("MobileSplitSidebarDestinationPicker")
        }

        private func destinationButton(_ item: WorkspaceSidebarDestinationShortcuts.Item) -> some View {
            let isSelected = selection.wrappedValue == item.destination
            return Button {
                selection.wrappedValue = item.destination
            } label: {
                Group {
                    if usesSymbols {
                        Image(systemName: item.destination.symbolName)
                            .symbolVariant(isSelected ? .fill : .none)
                            .font(.body.weight(isSelected ? .semibold : .regular))
                            .frame(minWidth: 36)
                    } else {
                        Text(item.title)
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            .lineLimit(1)
                            .allowsTightening(true)
                            .minimumScaleFactor(0.82)
                    }
                }
                .foregroundStyle(isSelected ? .primary : .secondary)
                .padding(.horizontal, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.title)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityIdentifier(Self.accessibilityID(for: item.destination))
        }

        private static func accessibilityID(for destination: MobilePrimaryTab) -> String {
            switch destination {
            case .home: "MobileSplitSidebarHome"
            case .workspaces: "MobileSplitSidebarWorkspaces"
            case .feed: "MobileSplitSidebarFeed"
            case .notifications: "MobileSplitSidebarNotifications"
            case .cloud: "MobileSplitSidebarCloud"
            case .search: "MobileSplitSidebarSearch"
            }
        }
    }

    /// The split sidebar's destinations, in display order. The sidebar's
    /// destination bar and the detail bar's destination menu share this list,
    /// so availability (Home with Chief, Notifications unless the Feed
    /// replaces it, Cloud when the build has it) is decided once.
    /// - Parameter unreadCount: The notification unread count shown in its title.
    private func splitSidebarDestinationItems(unreadCount: Int) -> [WorkspaceSidebarDestinationShortcuts.Item] {
        var items: [WorkspaceSidebarDestinationShortcuts.Item] = []
        if store.supportsChief {
            items.append(.init(destination: .home, title: L10n.string("mobile.tabs.home", defaultValue: "Home")))
        }
        items.append(.init(destination: .workspaces, title: L10n.string("mobile.tabs.workspaces", defaultValue: "Workspaces")))
        items.append(.init(destination: .feed, title: L10n.string("mobile.tabs.feed", defaultValue: "Feed")))
        if !displaySettings.feedReplacesNotifications {
            items.append(.init(destination: .notifications, title: notificationsSegmentTitle(unreadCount: unreadCount)))
        }
        if cloudTabContent != nil {
            items.append(.init(destination: .cloud, title: L10n.string("mobile.tabs.cloud", defaultValue: "Cloud")))
        }
        return items
    }

    /// The detail bar's shortcuts into the hidden phone sidebar, or `nil`
    /// outside the phone split layout.
    /// - Parameter unreadCount: The notification unread count shown in its title.
    private func splitSidebarDestinationShortcuts(unreadCount: Int) -> WorkspaceSidebarDestinationShortcuts? {
        guard hostsSplitDestinationsInSidebar else { return nil }
        return WorkspaceSidebarDestinationShortcuts(
            items: splitSidebarDestinationItems(unreadCount: unreadCount),
            current: splitSidebarDestination,
            open: { destination in
                splitSidebarDestinationSelection.wrappedValue = destination
                withAnimation {
                    splitColumnVisibility = .all
                }
            }
        )
    }

    private func notificationsSegmentTitle(unreadCount: Int) -> String {
        guard unreadCount > 0 else {
            return L10n.string("mobile.tabs.notifications", defaultValue: "Notifications")
        }
        return String(
            format: L10n.string(
                "mobile.tabs.notifications.unreadCount",
                defaultValue: "Notifications (%lld)"
            ),
            Int64(unreadCount)
        )
    }

    /// Starts a phone launch on the workspace list. Runs from whichever
    /// launch `onAppear` fires first, once per shell.
    private func beginLaunchWorkspacePickIfNeeded() {
        guard !launchSelectionHandled else { return }
        launchSelectionHandled = true
        #if os(iOS)
        let hasPendingDeeplink = store.deeplinkWorkspaceNavigationRequest != nil
        splitDetailAwaitsWorkspacePick = MobileWorkspaceShellLayoutPolicy.launchAwaitsWorkspacePick(
            isPhoneIdiom: UIDevice.current.userInterfaceIdiom == .phone,
            hasPendingDeeplink: hasPendingDeeplink
        )
        pendingRestoredWorkspaceID = MobileWorkspaceShellLayoutPolicy.launchRestoredWorkspaceID(
            sceneOpenWorkspaceID: sceneOpenWorkspaceID,
            hasPendingDeeplink: hasPendingDeeplink
        ).map(MobileWorkspacePreview.ID.init(rawValue:))
        restorePendingWorkspaceIfListed()
        #endif
    }

    /// The workspace the shell shows, which scene storage remembers.
    private var openWorkspaceID: MobileWorkspacePreview.ID? {
        Self.rememberedOpenWorkspaceID(
            selectedPrimaryTab: selectedPrimaryTab,
            searchScope: primarySearchCoordinator.scope,
            usesCompactStack: usesCompactStack,
            splitDetailWorkspaceID: splitDetailWorkspaceID,
            compactNavigationPath: compactNavigationPath,
            notificationNavigationPath: notificationNavigationPath,
            workspaceSearchNavigationPath: workspaceSearchNavigationPath,
            notificationSearchNavigationPath: notificationSearchNavigationPath,
            feedNavigationPath: feedNavigationPath
        )
    }

    private var pendingRestoredWorkspaceIsListed: Bool {
        guard let pendingRestoredWorkspaceID else { return false }
        return store.workspaces.contains { $0.id == pendingRestoredWorkspaceID }
    }

    /// Reopens the remembered workspace once the workspace list includes it,
    /// the same way a tap opens it.
    private func restorePendingWorkspaceIfListed() {
        guard pendingRestoredWorkspaceIsListed, let pendingRestoredWorkspaceID else { return }
        selectWorkspaceImmediately(pendingRestoredWorkspaceID)
    }

    /// Remembers the open workspace, except while a launch still waits to
    /// reopen the remembered one.
    private func rememberOpenWorkspace(_ id: MobileWorkspacePreview.ID?) {
        guard pendingRestoredWorkspaceID == nil else { return }
        sceneOpenWorkspaceID = id?.rawValue ?? ""
    }

    /// The workspace the split detail and sidebar highlight show: none until
    /// the launch's first pick, ignoring the store's own selection.
    private var splitDetailWorkspaceID: MobileWorkspacePreview.ID? {
        splitDetailAwaitsWorkspacePick ? nil : store.selectedWorkspaceID
    }

    /// Ends the launch wait at an explicit open (a tap, search result,
    /// create or deep link), and brings back a sidebar the user had hidden.
    func noteWorkspacePicked() {
        pendingRestoredWorkspaceID = nil
        workspaceIDsBeforeLaunchCreate = nil
        guard splitDetailAwaitsWorkspacePick else { return }
        splitDetailAwaitsWorkspacePick = false
        guard splitSidebarShownUntilWorkspacePicked else { return }
        splitSidebarShownUntilWorkspacePicked = false
        splitColumnVisibility = MobileWorkspaceShellLayoutPolicy.restoredSplitColumnVisibility(
            sidebarWasHidden: splitSidebarHidden
        )
    }

    /// A create during the launch's wait counts as the pick only once the
    /// store selects the created workspace, so the detail never shows the
    /// store's earlier selection meanwhile.
    func noteWorkspaceCreationStarted() {
        pendingRestoredWorkspaceID = nil
        guard splitDetailAwaitsWorkspacePick else { return }
        workspaceIDsBeforeLaunchCreate = Set(store.workspaces.map(\.id))
    }

    /// A failed create leaves the launch's wait, and the list, as they were.
    func noteWorkspaceCreationFailed() {
        workspaceIDsBeforeLaunchCreate = nil
    }

    private func toggleSplitSidebar() {
        splitSidebarShownUntilWorkspacePicked = false
        withAnimation {
            splitColumnVisibility = splitColumnVisibility == .detailOnly ? .all : .detailOnly
        }
    }

    private var splitSidebarDestinationSelection: Binding<MobilePrimaryTab> {
        Binding(
            get: { splitSidebarDestination },
            set: { newValue in
                primarySearchCoordinator.selectDestination(newValue)
            }
        )
    }

    /// The scope the sidebar's one search field addresses: the presented
    /// search's scope while active (they are equal by construction), else the
    /// visible destination's. Keying the field off the coordinator's scope
    /// alone leaked the previous scope's placeholder and committed text into
    /// the other destination after a segment switch.
    private var splitSearchFieldScope: MobilePrimarySearchScope {
        splitSidebarDestination.searchScope ?? .workspaces
    }

    private var splitSearchText: Binding<String> {
        let scope = splitSearchFieldScope
        let activationGeneration = primarySearchCoordinator.activationGeneration
        return Binding(
            get: { primarySearchCoordinator.nativeSearchText(for: scope) },
            set: { value in
                primarySearchCoordinator.updateNativeSearchText(
                    value,
                    for: scope,
                    activationGeneration: activationGeneration
                )
            }
        )
    }

    private var splitSearchPresentation: Binding<Bool> {
        Binding(
            get: { primarySearchCoordinator.isPresented },
            set: { presented in
                if presented {
                    primarySearchCoordinator.beginSearch(
                        for: splitSidebarDestination.searchScope ?? .workspaces
                    )
                } else {
                    primarySearchCoordinator.setPresentation(false)
                }
            }
        )
    }

    private var splitSearchScope: Binding<MobilePrimarySearchScope> {
        Binding(
            get: { primarySearchCoordinator.scope },
            set: { scope in
                guard primarySearchCoordinator.scope != scope else { return }
                primarySearchCoordinator.beginSearch(for: scope)
                selectedPrimaryTab = scope.primaryTab
            }
        )
    }

    private var splitSearchPrompt: Text {
        switch splitSearchFieldScope {
        case .feed:
            Text(L10n.string("mobile.agentFeed.search.placeholder", defaultValue: "Search Feed"))
        case .workspaces:
            Text(
                L10n.string(
                    "mobile.workspaces.search.placeholder",
                    defaultValue: "Search workspaces"
                )
            )
        case .notifications:
            Text(
                L10n.string(
                    "mobile.notificationFeed.search.placeholder",
                    defaultValue: "Search notifications"
                )
            )
        }
    }
    #endif

    private func workspaceList(
        navigationStyle: WorkspaceNavigationStyle,
        searchText: String,
        canCreateWorkspaceForSelection: Bool,
        showsNavigationToolbar: Bool? = nil,
        selectWorkspaceAction: ((MobileWorkspacePreview.ID) -> Void)? = nil,
        createWorkspaceAction: (() -> Void)? = nil,
        createWorkspaceInGroupAction: ((MobileWorkspaceGroupPreview.ID) -> Void)? = nil,
        createWorkspaceGroupAction: (() -> Void)? = nil,
        sidebarToggleAction: (() -> Void)? = nil
    ) -> some View {
        let resolvedSelectWorkspace = selectWorkspaceAction ?? selectWorkspace
        let resolvedCreateWorkspace = createWorkspaceAction ?? (
            navigationStyle == .push
                ? createWorkspaceInCompactStack
                : createWorkspaceIfConnected
        )
        let resolvedCreateWorkspaceInGroup = createWorkspaceInGroupAction ?? (
            navigationStyle == .push
                ? createWorkspaceInGroupInCompactStackClosure
                : createWorkspaceInGroupIfConnectedClosure
        )
        let resolvedCreateWorkspaceGroup = createWorkspaceGroupAction ?? (
            navigationStyle == .push
                ? createWorkspaceGroupInCompactStackClosure
                : createWorkspaceGroupIfConnectedClosure
        )
        return WorkspaceListView(
            workspaces: store.workspaces,
            groups: store.workspaceGroups,
            selectedWorkspaceID: splitDetailWorkspaceID,
            host: store.connectedHostName,
            connectionStatus: listConnectionStatus,
            workspaceChangesCapable: store.workspaceChangesCapable,
            workspaceChangeChipsByWorkspaceID: store.workspaceChangeChipsByWorkspaceID,
            macUpdateHint: store.macUpdateHint,
            macUpdateHintMacName: store.connectedHostName,
            dismissMacUpdateHint: { store.dismissMacUpdateHint() },
            navigationStyle: navigationStyle,
            showsNavigationToolbar: showsNavigationToolbar
                ?? (navigationStyle != .push || compactNavigationPath.isEmpty),
            usesExternalSharedToolbar: true,
            sidebarToggleAction: sidebarToggleAction,
            placesNewWorkspaceControlInBottomBar: navigationStyle == .sidebar
                && hostsSplitDestinationsInSidebar,
            wrapWorkspaceTitles: displaySettings.wrapWorkspaceTitles,
            previewLineLimit: displaySettings.workspacePreviewLineCount,
            unreadIndicatorLeftShift: displaySettings.unreadIndicatorLeftShift,
            unreadBadgeDiameter: displaySettings.unreadBadgeDiameter,
            selectWorkspace: resolvedSelectWorkspace,
            createWorkspace: resolvedCreateWorkspace,
            createWorkspaceInGroup: resolvedCreateWorkspaceInGroup,
            createWorkspaceGroup: resolvedCreateWorkspaceGroup,
            createWorkspaceOnCloudMachine: { createWorkspaceOnExternalHost(onHost: $0) },
            newWorkspaceComputerTargets: newWorkspaceComputerTargets,
            createWorkspaceOnComputer: { target, kind in
                createWorkspace(on: target, kind: kind, create: resolvedCreateWorkspace)
            },
            sshNewWorkspaceKinds: sshNewWorkspaceKinds,
            createSSHWorkspace: sshCreateHostID.map { hostID in
                { kind in createSSHWorkspace(hostID: hostID, kind: kind) }
            },
            sshCreateHostID: sshCreateHostID,
            canCreateWorkspace: canCreateWorkspaceForSelection,
            macSelection: $macSelection,
            switchMac: { macDeviceID, instanceTag in
                await switchMacFromWorkspacePicker(
                    macDeviceID: macDeviceID,
                    instanceTag: instanceTag
                )
            },
            cancelMacSwitch: cancelMacSwitchFromWorkspacePicker,
            refresh: refreshWorkspacesClosure,
            isRecoveringWorkspaceList: store.isRecoveringWorkspaceList,
            cancelRefresh: cancelRefreshWorkspaces,
            signOut: signOut,
            reconnect: tailscalePairingRequired ? showPairingScanner : reconnectClosure,
            tailscalePairingRequired: tailscalePairingRequired,
            showAddDevice: showAddDevice,
            showComputers: showComputers,
            showPairingScanner: showPairingScanner,
            store: store,
            renameWorkspace: renameWorkspaceClosure,
            customizeWorkspace: customizeWorkspaceClosure,
            setPinned: setWorkspacePinnedClosure,
            setUnread: setWorkspaceUnreadClosure,
            closeWorkspace: closeWorkspaceClosure,
            moveWorkspace: moveWorkspaceClosure,
            renameWorkspaceGroup: renameWorkspaceGroupClosure,
            setGroupPinned: setWorkspaceGroupPinnedClosure,
            ungroupWorkspaceGroup: ungroupWorkspaceGroupClosure,
            deleteWorkspaceGroup: deleteWorkspaceGroupClosure,
            toggleGroupCollapsed: toggleGroupCollapsedClosure,
            isInitialConnectionLoading: isInitialConnectionLoading,
            initialConnectionTimedOut: initialConnectionTimedOut,
            retryInitialConnection: retryInitialConnection,
            workspaceSortMode: store.workspaceSortMode,
            setWorkspaceSortMode: { store.setWorkspaceSortMode($0) },
            workspaceComputerPriority: store.workspaceComputerPriority,
            setWorkspaceComputerPriority: { store.setWorkspaceComputerPriority($0) },
            filterState: workspaceListFilterState,
            searchText: searchText
        )
    }

    #if os(iOS)
    @ToolbarContentBuilder
    private var rootToolbarContent: some ToolbarContent {
        rootToolbarContent(sidebarToggle: nil)
    }

    /// The shared root toolbar, optionally led by the phone split sidebar's toggle.
    /// - Parameter sidebarToggle: The toggle action, or `nil` for no toggle.
    private func rootToolbarContent(sidebarToggle: (() -> Void)?) -> some ToolbarContent {
        WorkspaceRootToolbarLiveContent(
            openSettings: showSettings,
            openDevices: showComputers,
            // The split sidebar keeps its native search field mounted while
            // a search is presented. Route toolbar navigation through the
            // same transition helper as the tab bar so Home cannot be
            // immediately replaced by the still-present search scope.
            openChief: store.supportsChief ? { transitionPrimaryTab(to: .home) } : nil,
            pendingSelection: rootToolbarPendingSelection,
            select: handleRootToolbarSelection,
            showAddDevice: showAddDevice,
            gateWarningPairingIDs: store.macVersionUpdateRequiredPairingIDs,
            sidebarToggle: sidebarToggle,
            sidebarToggleFrameChanged: sidebarToggle == nil ? nil : { splitSidebarToggleFrame = $0 }
        )
    }

    /// The Mail-style status line under the computers picker. Derived through
    /// the same chrome policy as the list rows so exactly one surface owns the
    /// connection story: reauth and initial restore render their own chrome,
    /// transient degradation renders only this line.
    private var toolbarConnectionStatusLine: WorkspaceConnectionStatusLine? {
        WorkspaceListConnectionChrome(
            hasStore: true,
            connectionRequiresReauth: store.connectionRequiresReauth,
            connectionRecoveryFailed: store.connectionRecoveryFailed,
            isRecoveringConnection: store.isRecoveringConnection
                && store.workspaceListShowsForegroundRecovery,
            isRecoveringWorkspaceList: store.isRecoveringWorkspaceList,
            connectionStatus: listConnectionStatus,
            tailscalePairingRequired: tailscalePairingRequired,
            isInitialConnectionLoading: isInitialConnectionLoading,
            initialConnectionTimedOut: initialConnectionTimedOut,
            hasLiveTransportPath: store.workspaceListHasLiveTransportPath
        ).statusLine
    }

    private var workspaceShellRenderPresentation: WorkspaceShellRenderPresentation {
        let scope = macSelectionScope
        let selectedMachineIDs = scope.selectedScopeEntries
        let visibleNotificationFeedItems = store.notificationFeedItems(scopedTo: selectedMachineIDs)
        let notificationUnreadCount = visibleNotificationFeedItems.lazy.filter { !$0.isRead }.count
        var names: [String: String] = [:]
        for workspace in store.workspaces {
            if let id = workspace.macDeviceID,
               let name = workspace.macDisplayName,
               !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                names[id] = name
                names[MobilePairedMac.pairingID(
                    macDeviceID: id,
                    instanceTag: workspace.macInstanceTag
                )] = name
            }
        }
        for item in store.notificationFeedItems {
            if !item.macDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                names[item.macDeviceID] = item.macDisplayName
                names[MobilePairedMac.pairingID(
                    macDeviceID: item.macDeviceID,
                    instanceTag: item.macInstanceTag
                )] = item.macDisplayName
            }
        }
        for device in store.deviceTreeDevices {
            if let name = device.displayName, !name.isEmpty {
                names[device.deviceId] = name
            }
        }
        for mac in store.pairedMacs + store.displayPairedMacs {
            names[mac.macDeviceID] = mac.resolvedName
            names[mac.id] = mac.resolvedName
        }
        if let buildScope = MobileIOSBuildScope.current() {
            names = buildScope.computerDisplayNames(names, isExternalHost: store.externalHostOwnsHost)
        }

        let buildLabelsByID = WorkspaceMacBuildLabelResolver().labels(
            workspaces: store.workspaces,
            existing: store.pairedMacBuildLabelsByEntryID()
        )
        let toolbarMachineSnapshots = WorkspaceMachineSnapshots(
            workspaces: store.workspaces,
            filterMachineIDFor: { scope.aliasIndex.representativeID(for: $0) },
            macPickerMachineIDs: scope.machineIDs,
            namesByID: names,
            buildLabelsByID: buildLabelsByID,
            fallbackName: L10n.string("mobile.workspaces.macPicker.connectionLabel", defaultValue: "Computer")
        )
        return WorkspaceShellRenderPresentation(
            selectionScope: scope,
            notificationFeedItems: visibleNotificationFeedItems,
            notificationUnreadCount: notificationUnreadCount,
            notificationFeedStatus: store.notificationFeedStatus(scopedTo: selectedMachineIDs),
            selectedNotificationFeedMacDeviceIDs: selectedMachineIDs,
            toolbarMachineSnapshots: toolbarMachineSnapshots,
            canCreateWorkspaceForSelection: scope.canCreateWorkspace(
                base: canCreateWorkspace,
                switchPending: pendingMacSwitchID != nil
            )
        )
    }

    private func agentFeedStoreView(
        for presentation: WorkspaceShellRenderPresentation,
        isActive: Bool = true
    ) -> AgentFeedStoreView {
        AgentFeedStoreView(
            store: store,
            selectionScope: presentation.selectionScope,
            isActive: isActive,
            searchCoordinator: primarySearchCoordinator
        )
    }

    private func rootToolbarRenderContext(
        for presentation: WorkspaceShellRenderPresentation
    ) -> WorkspaceRootToolbarRenderContext {
        let machineSnapshots = rootToolbarMachineSnapshots ?? presentation.toolbarMachineSnapshots
        let visibleSelection = presentation.selectionScope.visibleSelection
        let title: String
        switch visibleSelection {
        case .all, .automatic:
            title = L10n.string("mobile.workspaces.macPicker.allConnections", defaultValue: "All Computers")
        case .machine(let id):
            title = machineSnapshots.macPickerTitle(
                for: id,
                fallback: L10n.string("mobile.workspaces.macPicker.connectionLabel", defaultValue: "Computer")
            )
        }
        return WorkspaceRootToolbarRenderContext(
            title: title,
            visibleSelection: visibleSelection,
            machines: machineSnapshots.macPickerMachines,
            statusLine: toolbarConnectionStatusLine
        )
    }

    private func handleRootToolbarSelection(_ selection: WorkspaceMacSelection) {
        rootToolbarSelectionGeneration &+= 1
        let generation = rootToolbarSelectionGeneration
        let previousTask = rootToolbarSelectionTask
        previousTask?.cancel()
        let startsSwitch = rootToolbarSelectionNeedsMacSwitch(selection)
        // Filtering is local and immediate. A foreground connection switch can
        // continue in parallel, but an offline Mac's retained feed must remain
        // selectable even when that switch cannot complete.
        macSelection = selection
        rootToolbarPendingSelection = startsSwitch ? selection : nil

        let task = Task { @MainActor in
            defer {
                if rootToolbarSelectionGeneration == generation {
                    rootToolbarPendingSelection = nil
                    rootToolbarSelectionTask = nil
                }
            }
            if previousTask != nil {
                await cancelMacSwitchFromWorkspacePicker(restorePreviousOnCancel: true)
            }
            guard !Task.isCancelled, rootToolbarSelectionGeneration == generation else { return }
            if case .machine(let id) = selection,
               startsSwitch,
               let target = macSelectionScope.switchTarget(for: id) {
                let switched = await switchMacFromWorkspacePicker(
                    macDeviceID: target.macDeviceID,
                    instanceTag: target.instanceTag
                )
                guard !Task.isCancelled,
                      rootToolbarSelectionGeneration == generation,
                      switched else { return }
            }
        }
        rootToolbarSelectionTask = task
    }

    private func rootToolbarSelectionNeedsMacSwitch(_ selection: WorkspaceMacSelection) -> Bool {
        guard case .machine(let id) = selection else { return false }
        return macSelectionScope.shouldSwitch(to: id)
    }

    private func updateRootToolbarMachineSnapshots(_ snapshots: WorkspaceMachineSnapshots) {
        if rootToolbarMachineSnapshots != snapshots {
            rootToolbarMachineSnapshots = snapshots
        }
    }

    #endif

    /// Apply (and clear) a pending deep-link navigation intent. On the compact
    /// stack this pushes the workspace; on the split layout the store's
    /// selection already presents the detail column, so consuming just clears
    /// the request so a later size-class change cannot replay a stale push.
    private func consumeDeeplinkNavigationRequestIfNeeded() {
        guard let request = store.deeplinkWorkspaceNavigationRequest else { return }
        noteWorkspacePicked()
        guard let workspaceID = store.consumeDeeplinkWorkspaceNavigationRequest() else { return }
        #if os(iOS)
        // Split navigation has no per-tab stacks: the store's selection
        // change already presents the workspace in the detail column, so
        // consuming only clears the request.
        guard usesCompactStack else { return }
        if request.origin == .notificationFeed {
            switch primarySearchCoordinator.notificationFeedNavigationRoute(
                selectedTab: selectedPrimaryTab
            ) {
            case .mountedNotificationSearch:
                primarySearchCoordinator.deactivateCurrentSearch()
                if notificationSearchNavigationPath.last != workspaceID {
                    notificationSearchNavigationPath = [workspaceID]
                }
            case .notificationTabAfterSearchDismissal:
                pendingPrimarySearchNotificationNavigationID = workspaceID
                transitionPrimaryTab(to: .notifications)
            case .mountedNotificationTab:
                transitionPrimaryTab(to: .notifications)
                if notificationNavigationPath.last != workspaceID {
                    notificationNavigationPath = [workspaceID]
                }
            }
            return
        }
        if request.origin == .agentFeed,
           selectedPrimaryTab == .feed,
           !primarySearchCoordinator.isPresented {
            if feedNavigationPath.last != workspaceID {
                feedNavigationPath = [workspaceID]
            }
            return
        }
        if selectedPrimaryTab == .search || primarySearchCoordinator.isPresented {
            pendingPrimarySearchWorkspaceNavigationID = workspaceID
            transitionPrimaryTab(to: .workspaces)
        } else {
            transitionPrimaryTab(to: .workspaces) {
                guard usesCompactStack, compactNavigationPath.last != workspaceID else { return }
                compactNavigationPath = [workspaceID]
            }
        }
        #endif
        guard usesCompactStack else { return }
    }

    private func consumePendingPrimarySearchNavigation(for tab: MobilePrimaryTab) {
        guard !primarySearchCoordinator.isPresented else { return }
        switch tab {
        case .home:
            break
        case .workspaces:
            // Compact pushes must wait for the workspaces stack to be in the
            // window (its onAppear re-runs this); the split layout only writes
            // the store selection, which is safe at any time.
            guard !usesCompactStack || workspacesStackIsOnScreen else { return }
            guard let workspaceID = pendingPrimarySearchWorkspaceNavigationID else { return }
            pendingPrimarySearchWorkspaceNavigationID = nil
            selectWorkspaceImmediately(workspaceID)
        case .feed:
            // The Feed has no search-result navigation lane yet.
            break
        case .notifications:
            guard notificationsStackIsOnScreen else { return }
            guard let workspaceID = pendingPrimarySearchNotificationNavigationID else { return }
            pendingPrimarySearchNotificationNavigationID = nil
            if notificationNavigationPath.last != workspaceID {
                notificationNavigationPath = [workspaceID]
            }
        case .cloud:
            break
        case .search:
            break
        }
    }

    @discardableResult
    private func transitionPrimaryTab(
        to tab: MobilePrimaryTab,
        beforeSelection: () -> Void = {}
    ) -> Bool {
        let previousTab = selectedPrimaryTab
        if (selectedPrimaryTab == .search || primarySearchCoordinator.isPresented),
           tab != .search {
            primarySearchCoordinator.deactivateCurrentSearch()
        }
        beforeSelection()
        selectedPrimaryTab = tab
        return previousTab != tab
    }

    private func selectWorkspace(_ id: MobileWorkspacePreview.ID) {
        #if os(iOS)
        // Compact only: the search UI is a transient tab, so the push must
        // wait for the workspaces stack to return on screen. The split
        // sidebar keeps its search session presented and simply shows the
        // selection in the detail column, like Mail on iPad.
        if usesCompactStack,
           selectedPrimaryTab == .search || primarySearchCoordinator.isPresented {
            pendingPrimarySearchWorkspaceNavigationID = id
            transitionPrimaryTab(to: .workspaces)
            return
        }
        #endif
        selectWorkspaceImmediately(id)
    }

    private func selectWorkspaceImmediately(_ id: MobileWorkspacePreview.ID) {
        noteWorkspacePicked()
        pendingCompactCreateNavigationWorkspaceIDs = nil
        store.selectedWorkspaceID = id
        if usesCompactStack, compactNavigationPath.last != id {
            compactNavigationPath = [id]
        }
    }

    /// Opens a workspace tapped in the search results by pushing it onto the
    /// search tab's own stack — no tab transition, so the push cannot land on
    /// an off-window stack. Choosing a result also ends the search session
    /// (committing the query, like every other search exit): left presented,
    /// the field re-presents after popping anchored to the navigation bar at
    /// the top instead of the search tab's bottom control. Popping back lands
    /// on the still-filtered results with the bottom search control collapsed.
    private func selectWorkspaceFromSearch(_ id: MobileWorkspacePreview.ID) {
        noteWorkspacePicked()
        store.recordAppEvent(
            .searchResultSelected,
            correlationID: id.rawValue,
            detail: .searchScope(.workspaces)
        )
        pendingCompactCreateNavigationWorkspaceIDs = nil
        primarySearchCoordinator.deactivateCurrentSearch()
        searchSelectionReturnsToWorkspaces = true
        store.selectedWorkspaceID = id
        if workspaceSearchNavigationPath.last != id {
            workspaceSearchNavigationPath = [id]
        }
    }

    private func diagnosticPrimaryTab(_ tab: MobilePrimaryTab) -> DiagnosticPrimaryTab {
        switch tab {
        case .home: .home
        case .workspaces: .workspaces
        case .feed: .feed
        case .notifications: .notifications
        case .cloud: .cloud
        case .search: .search
        }
    }

    private var diagnosticSearchScope: DiagnosticSearchScope {
        switch primarySearchCoordinator.scope {
        case .workspaces: .workspaces
        case .notifications: .notifications
        case .feed: .feed
        }
    }

    private func createWorkspaceFromSearch() {
        transitionPrimaryTab(to: .workspaces) {
            if usesCompactStack {
                createWorkspaceInCompactStack()
            } else {
                createWorkspaceIfConnected()
            }
        }
    }

    private var createWorkspaceInGroupFromSearchClosure: ((MobileWorkspaceGroupPreview.ID) -> Void)? {
        guard store.supportsWorkspaceCreateInGroup else { return nil }
        return { groupID in
            transitionPrimaryTab(to: .workspaces) {
                if usesCompactStack {
                    createWorkspaceInCompactStack(inGroup: groupID)
                } else {
                    createWorkspaceIfConnected(inGroup: groupID)
                }
            }
        }
    }

    private var createWorkspaceGroupFromSearchClosure: (() -> Void)? {
        guard store.supportsWorkspaceGroupCreate else { return nil }
        return {
            transitionPrimaryTab(to: .workspaces) {
                createWorkspaceGroupIfConnected()
            }
        }
    }

    /// Pull-to-refresh closure for the workspace list. Awaits the store's real
    /// `mobile.workspace.list` re-sync so the system refresh spinner reflects the
    /// actual round-trip. Captures `store` as a local so the closure (not a store
    /// reference) is what crosses into the `List`-hosting view.
    private var refreshWorkspacesClosure: @Sendable () async -> Void {
        let store = store
        // Reconnect-or-refresh: when offline, pull-to-refresh re-attempts the saved
        // active Mac or the visible unavailable workspace owner instead of
        // no-opping, so the offline list can recover itself.
        return { await store.runPreparedWorkspaceListRecovery() }
    }

    private var cancelRefreshWorkspaces: () -> Void {
        let store = store
        return { store.cancelWorkspaceListRecovery() }
    }

    /// Manual reconnect for the offline status row's Reconnect button.
    private var reconnectClosure: () -> Void {
        let store = store
        return { Task { await store.reconnectOrRefresh() } }
    }

    private var canCreateWorkspace: Bool {
        canCreateWorkspaceOnForegroundConnection
    }

    var canCreateWorkspaceForMacSelection: Bool {
        if sshCreateHostID != nil || newWorkspaceComputerTargets.count > 1 {
            return pendingMacSwitchID == nil
        }
        return macSelectionScope.canCreateWorkspace(
            base: canCreateWorkspace,
            switchPending: pendingMacSwitchID != nil
        )
    }

    /// The SSH computer the workspace list is scoped to, if any.
    var selectedSSHHostID: UUID? {
        guard case .machine(let id) = macSelection,
              let hostID = store.sshHostID(computerDeviceID: id),
              store.sshComputers.host(id: hostID) != nil else { return nil }
        return hostID
    }

    /// Where New Workspace goes when it targets an SSH computer: the selected
    /// one, or the only one when no Mac is connected.
    var sshCreateHostID: UUID? {
        if let selectedSSHHostID { return selectedSSHHostID }
        guard store.connectionState != .connected,
              case .all = macSelectionScope.visibleSelection,
              store.sshComputers.hosts.count == 1 else { return nil }
        return store.sshComputers.hosts.first?.id
    }

    @MainActor
    func switchMacFromWorkspacePicker(
        macDeviceID: String,
        instanceTag: String?
    ) async -> Bool {
        pendingMacSwitchGeneration &+= 1
        let generation = pendingMacSwitchGeneration
        pendingMacSwitchID = macDeviceID
        defer {
            if pendingMacSwitchGeneration == generation {
                pendingMacSwitchID = nil
            }
        }
        return await store.switchToMac(macDeviceID: macDeviceID, instanceTag: instanceTag)
    }

    @MainActor
    private func cancelMacSwitchFromWorkspacePicker(restorePreviousOnCancel: Bool) async {
        pendingMacSwitchGeneration &+= 1
        let generation = pendingMacSwitchGeneration
        let restoreTask = store.cancelPendingMacSwitch(restorePreviousOnCancel: restorePreviousOnCancel)
        if restorePreviousOnCancel, let restoreTask {
            _ = await restoreTask.value
        }
        if pendingMacSwitchGeneration == generation {
            pendingMacSwitchID = nil
        }
    }

    var macSelectionScope: WorkspaceMacSelectionScope {
        WorkspaceMacSelectionScope(
            selection: macSelection,
            workspaces: store.workspaces,
            displayPairedMacs: store.displayPairedMacs,
            notificationFeedItems: store.notificationFeedItems,
            foregroundMacDeviceID: store.connectedMacDeviceID ?? store.activeTicket?.macDeviceID,
            foregroundInstanceTag: store.connectedMacInstanceTag,
            aliasesFor: {
                store.pairedMacAliasIDs(for: $0, instanceTag: $1)
            }
        )
    }

    private func autoOpenSelectedWorkspaceForSoakIfNeeded() {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["CMUX_MOBILE_SOAK_OPEN_SELECTED_WORKSPACE"] == "1",
              compactNavigationPath.isEmpty,
              let selectedWorkspaceID = store.selectedWorkspaceID,
              store.workspaces.contains(where: { $0.id == selectedWorkspaceID }) else {
            return
        }
        compactNavigationPath = [selectedWorkspaceID]
        #endif
    }

    /// Count of workspaces with unread activity, excluding the one currently
    /// open (you are looking at it, so it should not count toward "waiting back
    /// in the list"). Drives the back-button unread count.
    private func unreadWorkspaceCount(excluding workspaceID: MobileWorkspacePreview.ID?) -> Int {
        store.workspaces.filter { $0.hasUnread && $0.id != workspaceID }.count
    }

    /// Pop the pushed workspace detail back to the list — the action behind the
    /// custom back button (which replaces the system one to carry the count).
    private func popCompactStack() {
        guard !compactNavigationPath.isEmpty else { return }
        compactNavigationPath.removeLast()
    }

    @ViewBuilder
    private func workspaceDestination(
        for workspaceID: MobileWorkspacePreview.ID?,
        createWorkspace: @escaping () -> Void,
        canCreateWorkspaceForSelection: Bool,
        safeAreaContext: MobileTerminalSafeAreaContext = .fullWidth,
        backButtonConfiguration: WorkspaceBackButtonConfiguration? = nil,
        toggleSidebar: (() -> Void)? = nil,
        showsSidebarToggle: Bool = false,
        sidebarDestinationShortcuts: WorkspaceSidebarDestinationShortcuts? = nil,
        sidebarToolbarRowFrame: CGRect? = nil,
        fallsBackToSelectedWorkspace: Bool = true
    ) -> some View {
        // A Cloud machine's workspace makes its new workspace on that machine,
        // whether or not a Mac is connected.
        let externalHostID = workspaceID.flatMap { store.externalHostID(ofWorkspace: $0) }
        return WorkspaceDetailContainer(
            store: store,
            workspaceID: workspaceID,
            createWorkspace: externalHostID == nil || workspaceID == nil
                ? createWorkspace
                : { [workspaceID] in
                    if let workspaceID { createWorkspaceOnExternalHost(beside: workspaceID) }
                },
            canCreateWorkspace: externalHostID.map { store.externalHostIsConnected($0) }
                ?? canCreateWorkspaceForSelection,
            renameWorkspace: renameWorkspaceClosure,
            customizeWorkspace: customizeWorkspaceClosure,
            setWorkspaceUnread: setWorkspaceUnreadClosure,
            closeWorkspace: closeWorkspaceClosure,
            safeAreaContext: safeAreaContext,
            backButtonConfiguration: backButtonConfiguration,
            signOut: signOut,
            toggleSidebar: toggleSidebar,
            showsSidebarToggle: showsSidebarToggle,
            sidebarDestinationShortcuts: sidebarDestinationShortcuts,
            sidebarToolbarRowFrame: sidebarToolbarRowFrame,
            fallsBackToSelectedWorkspace: fallsBackToSelectedWorkspace
        )
    }
}

#if os(iOS)
/// Re-enables the interactive swipe-from-edge back gesture, which UIKit disables
/// whenever a custom leading bar button replaces the system back button (we do
/// that to fold the unread count into the back control). Owns the pop gesture's
/// delegate and only lets it begin when there is actually a screen to pop, so it
/// never fires on the root list.
/// `internal` (not `private`) so `cmuxFeatureTests` can drive
/// `GestureHostController`'s delegate decisions directly.
struct InteractiveSwipeBackEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController { GestureHostController() }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}

    final class GestureHostController: UIViewController, UIGestureRecognizerDelegate {
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            navigationController?.interactivePopGestureRecognizer?.delegate = self
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            (navigationController?.viewControllers.count ?? 0) > 1
        }

        // The terminal and browser both cover the pushed workspace detail with
        // scroll views. Letting their pans recognize alongside the pop gesture
        // makes a diagonal back swipe scroll the surface while navigation moves.
        // The dynamic failure rule below restores the system ownership order:
        // off-edge touches fail the edge recognizer and then scroll normally,
        // while an edge touch lets navigation win without dual recognition.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard gestureRecognizer === navigationController?.interactivePopGestureRecognizer,
                  otherGestureRecognizer is UIPanGestureRecognizer,
                  let navigationView = navigationController?.view,
                  let otherView = otherGestureRecognizer.view else {
                return false
            }
            return otherView.isDescendant(of: navigationView)
        }
    }
}
#endif
