import Testing
@testable import CmuxMobileShellUI

@MainActor
@Suite struct MobilePrimarySearchCoordinatorTests {
    @Test func cloudSelectionCancelsSearchWithoutChangingItsScope() {
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .notifications)
        coordinator.beginSearch(for: .notifications)
        coordinator.updateNativeSearchText(
            "alerts",
            for: .notifications,
            activationGeneration: coordinator.activationGeneration
        )

        coordinator.synchronizeSelection(.cloud)

        #expect(coordinator.isPresented == false)
        #expect(coordinator.notifications.isEmpty)
        #expect(coordinator.scope == .notifications)
        #expect(MobilePrimaryTab.cloud.searchScope == nil)
    }

    @Test func feedSearchBelongsToFeedAndKeepsOtherQueriesSeparate() {
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .notifications)
        coordinator.notifications = "alerts"
        coordinator.synchronizeSelection(.feed)
        #expect(coordinator.scope.primaryTab == .feed)
        coordinator.setPresentation(true)
        coordinator.updateNativeSearchText("agent response", for: coordinator.scope,
                                           activationGeneration: coordinator.activationGeneration)
        #expect(coordinator.commitSubmit() == .feed)
        #expect(coordinator.notifications == "alerts")
        #expect(coordinator.searchDestinationText(for: coordinator.scope) == "agent response")
    }

    @Test func beginSearchSelectsRequestedScopeBeforePresenting() {
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .workspaces)
        coordinator.notifications = "alerts"

        coordinator.beginSearch(for: .notifications)

        #expect(coordinator.scope == .notifications)
        #expect(coordinator.isPresented)
        #expect(coordinator.activeNativeSearchText() == "alerts")
        #expect(coordinator.activationGeneration == 1)
    }

    @Test func beginSearchWhilePresentedRescopesTheSession() {
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .workspaces)
        coordinator.beginSearch(for: .workspaces)
        coordinator.updateNativeSearchText(
            "draft",
            for: .workspaces,
            activationGeneration: coordinator.activationGeneration
        )

        coordinator.beginSearch(for: .notifications)

        #expect(coordinator.scope == .notifications)
        #expect(coordinator.isPresented)
        // The new scope starts its own activation; the old scope's draft is
        // not committed by a scope switch.
        #expect(coordinator.activeNativeSearchText() == "")
        #expect(coordinator.committedSearchText(for: .workspaces) == "")
    }

    @Test func activePresentedSearchAcceptsExplicitClear() {
        let coordinator = MobilePrimarySearchCoordinator()
        coordinator.synchronizeSelection(.workspaces)
        coordinator.setPresentation(true)
        coordinator.updateNativeSearchText(
            "query",
            for: .workspaces,
            activationGeneration: coordinator.activationGeneration
        )

        coordinator.updateNativeSearchText(
            "",
            for: .workspaces,
            activationGeneration: coordinator.activationGeneration
        )

        #expect(coordinator.workspaces == "")
        #expect(coordinator.activeNativeSearchText() == "")
        #expect(coordinator.searchDestinationText(for: .workspaces) == "")
    }

    @Test func activePresentedSearchKeepsNonEmptyEditInDraftUntilSubmit() {
        let coordinator = MobilePrimarySearchCoordinator()
        coordinator.synchronizeSelection(.workspaces)
        coordinator.setPresentation(true)

        coordinator.updateNativeSearchText(
            "release",
            for: .workspaces,
            activationGeneration: coordinator.activationGeneration
        )

        #expect(coordinator.workspaces == "")
        #expect(coordinator.activeNativeSearchText() == "release")
        #expect(coordinator.searchDestinationText(for: .workspaces) == "release")

        #expect(coordinator.commitSubmit() == .workspaces)
        #expect(coordinator.workspaces == "release")
        #expect(coordinator.activeNativeSearchText() == "release")
    }

    @Test func dismissedSearchResetsDraftAndCommittedQuery() {
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .notifications)
        coordinator.synchronizeSelection(.notifications)
        coordinator.setPresentation(true)
        coordinator.updateNativeSearchText(
            "alerts",
            for: .notifications,
            activationGeneration: coordinator.activationGeneration
        )

        coordinator.setPresentation(false)

        #expect(coordinator.notifications == "")
        #expect(coordinator.activeNativeSearchText() == "")
        #expect(coordinator.searchDestinationText(for: .notifications) == "")
    }

    @Test func cancelPresentedSearchResetsQueryAndDismisses() {
        let coordinator = MobilePrimarySearchCoordinator()
        coordinator.synchronizeSelection(.workspaces)
        coordinator.setPresentation(true)
        coordinator.updateNativeSearchText(
            "docs",
            for: .workspaces,
            activationGeneration: coordinator.activationGeneration
        )

        coordinator.cancelPresentedSearch()

        #expect(coordinator.isPresented == false)
        #expect(coordinator.workspaces == "")
        #expect(coordinator.activeNativeSearchText() == "")
        #expect(coordinator.searchDestinationText(for: .workspaces) == "")
    }

    @Test func deactivateCurrentSearchStillCommitsDraftForResultNavigation() {
        let coordinator = MobilePrimarySearchCoordinator()
        coordinator.synchronizeSelection(.workspaces)
        coordinator.setPresentation(true)
        coordinator.updateNativeSearchText(
            "docs",
            for: .workspaces,
            activationGeneration: coordinator.activationGeneration
        )

        coordinator.deactivateCurrentSearch()

        #expect(coordinator.isPresented == false)
        #expect(coordinator.workspaces == "docs")
        #expect(coordinator.searchDestinationText(for: .workspaces) == "docs")
    }

    @Test func dismissedSearchClearsPreviouslySubmittedQuery() {
        let coordinator = MobilePrimarySearchCoordinator()
        coordinator.synchronizeSelection(.workspaces)
        coordinator.setPresentation(true)
        coordinator.updateNativeSearchText(
            "docs",
            for: .workspaces,
            activationGeneration: coordinator.activationGeneration
        )
        #expect(coordinator.commitSubmit() == .workspaces)
        #expect(coordinator.workspaces == "docs")

        coordinator.setPresentation(true)
        #expect(coordinator.activeNativeSearchText() == "docs")

        coordinator.setPresentation(false)

        #expect(coordinator.workspaces == "")
        #expect(coordinator.activeNativeSearchText() == "")
        #expect(coordinator.searchDestinationText(for: .workspaces) == "")
    }

    @Test func nativeNotificationSearchBoundsDisplayedDraftAndCommittedQuery() {
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .notifications)
        coordinator.synchronizeSelection(.notifications)
        coordinator.setPresentation(true)

        coordinator.updateNativeSearchText(
            "target" + String(repeating: "\u{0301}", count: 10_000),
            for: .notifications,
            activationGeneration: coordinator.activationGeneration
        )

        let displayedQuery = coordinator.activeNativeSearchText()
        #expect(displayedQuery.unicodeScalars.count <= MobileSearchQueryBounds().maxUnicodeScalars)
        #expect(displayedQuery.utf8.count <= MobileSearchQueryBounds().maxUTF8Bytes)
        #expect(coordinator.searchDestinationText(for: .notifications) == displayedQuery)

        #expect(coordinator.commitSubmit() == .notifications)
        #expect(coordinator.notifications == displayedQuery)
        #expect(coordinator.activeNativeSearchText() == displayedQuery)
    }

    @Test func nativeSearchPreservesTrailingSpaceWhileEditing() {
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .notifications)
        coordinator.synchronizeSelection(.notifications)
        coordinator.setPresentation(true)

        coordinator.updateNativeSearchText(
            "Docs ",
            for: .notifications,
            activationGeneration: coordinator.activationGeneration
        )
        #expect(coordinator.activeNativeSearchText() == "Docs ")
        #expect(coordinator.searchDestinationText(for: .notifications) == "Docs ")

        coordinator.updateNativeSearchText(
            "Docs m",
            for: .notifications,
            activationGeneration: coordinator.activationGeneration
        )
        #expect(coordinator.activeNativeSearchText() == "Docs m")

        #expect(coordinator.commitSubmit() == .notifications)
        #expect(coordinator.notifications == "Docs m")
    }

    @Test func directCommittedSearchBindingUsesSharedBounds() {
        let coordinator = MobilePrimarySearchCoordinator()

        coordinator.workspaces = "workspace" + String(repeating: "\u{0301}", count: 10_000)

        #expect(coordinator.workspaces.unicodeScalars.count <= MobileSearchQueryBounds().maxUnicodeScalars)
        #expect(coordinator.workspaces.utf8.count <= MobileSearchQueryBounds().maxUTF8Bytes)
        #expect(coordinator.activeNativeSearchText() == coordinator.workspaces)
    }

    @Test func directCommittedSearchBindingPreservesTrailingSpaceWhileEditing() {
        let coordinator = MobilePrimarySearchCoordinator()

        coordinator.workspaces = "Docs "
        #expect(coordinator.workspaces == "Docs ")
        #expect(coordinator.activeNativeSearchText() == "Docs ")

        coordinator.workspaces = "Docs m"
        #expect(coordinator.workspaces == "Docs m")
        #expect(coordinator.activeNativeSearchText() == "Docs m")
    }

    @Test func deactivatingSearchRejectsPlatformCleanupWrite() {
        let coordinator = MobilePrimarySearchCoordinator()
        coordinator.synchronizeSelection(.workspaces)
        coordinator.setPresentation(true)
        coordinator.updateNativeSearchText(
            "persisted",
            for: .workspaces,
            activationGeneration: coordinator.activationGeneration
        )

        let owningTab = coordinator.commitSubmit()
        coordinator.updateNativeSearchText(
            "",
            for: .workspaces,
            activationGeneration: coordinator.activationGeneration
        )

        #expect(owningTab == .workspaces)
        #expect(coordinator.workspaces == "persisted")
        #expect(coordinator.activeNativeSearchText() == "persisted")
    }

    @Test func inactiveSearchRejectsLateNativeWrite() {
        let coordinator = MobilePrimarySearchCoordinator()

        coordinator.updateNativeSearchText(
            "late",
            for: .workspaces,
            activationGeneration: coordinator.activationGeneration
        )

        #expect(coordinator.workspaces == "")
        #expect(coordinator.activeNativeSearchText() == "")
    }

    @Test func initialFalseLifecycleCallbackDoesNotEndPresentedSearch() {
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .notifications)
        coordinator.synchronizeSelection(.notifications)
        coordinator.setPresentation(true)
        let activation = coordinator.activationGeneration

        coordinator.updateLifecycle(scope: .notifications, isSearching: false)
        coordinator.updateNativeSearchText(
            "alerts",
            for: .notifications,
            activationGeneration: activation
        )

        #expect(coordinator.notifications == "")
        #expect(coordinator.activeNativeSearchText() == "alerts")
        #expect(coordinator.searchDestinationText(for: .notifications) == "alerts")
    }

    @Test func falseLifecycleCallbackAfterObservedSearchDismissesAndResetsQuery() {
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .notifications)
        coordinator.synchronizeSelection(.notifications)
        coordinator.setPresentation(true)
        coordinator.updateLifecycle(scope: .notifications, isSearching: true)
        let activation = coordinator.activationGeneration
        coordinator.updateNativeSearchText(
            "alerts",
            for: .notifications,
            activationGeneration: activation
        )

        coordinator.updateLifecycle(scope: .notifications, isSearching: false)
        coordinator.updateNativeSearchText(
            "late platform write",
            for: .notifications,
            activationGeneration: activation
        )

        #expect(coordinator.notifications == "")
        #expect(coordinator.activeNativeSearchText() == "")
        #expect(coordinator.searchDestinationText(for: .notifications) == "")
    }

    @Test func notificationDeepLinkUsesNotificationSearchOnlyWhenThatSearchScopeIsMounted() {
        let coordinator = MobilePrimarySearchCoordinator()

        #expect(
            coordinator.notificationFeedNavigationRoute(selectedTab: .search)
                == .notificationTabAfterSearchDismissal
        )

        coordinator.synchronizeSelection(.notifications)

        #expect(
            coordinator.notificationFeedNavigationRoute(selectedTab: .search)
                == .mountedNotificationSearch
        )
    }

    @Test func notificationDeepLinkDismissesPresentedSearchBeforePushingNotifications() {
        let coordinator = MobilePrimarySearchCoordinator()
        coordinator.synchronizeSelection(.workspaces)
        coordinator.setPresentation(true)

        #expect(
            coordinator.notificationFeedNavigationRoute(selectedTab: .workspaces)
                == .notificationTabAfterSearchDismissal
        )

        coordinator.synchronizeSelection(.notifications)

        #expect(
            coordinator.notificationFeedNavigationRoute(selectedTab: .notifications)
                == .notificationTabAfterSearchDismissal
        )
    }

    @Test func notificationDeepLinkUsesMountedNotificationsStackWhenSearchIsInactive() {
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .notifications)

        #expect(
            coordinator.notificationFeedNavigationRoute(selectedTab: .notifications)
                == .mountedNotificationTab
        )
    }

    @Test func otherScopeRejectsNativeWrite() {
        let coordinator = MobilePrimarySearchCoordinator()
        coordinator.synchronizeSelection(.notifications)
        coordinator.setPresentation(true)

        coordinator.updateNativeSearchText(
            "workspace leak",
            for: .workspaces,
            activationGeneration: coordinator.activationGeneration
        )

        #expect(coordinator.workspaces == "")
        #expect(coordinator.notifications == "")
        #expect(coordinator.activeNativeSearchText() == "")
    }

    @Test func staleCleanupFromPriorActivationDoesNotEraseReopenedSearch() {
        let coordinator = MobilePrimarySearchCoordinator()
        coordinator.synchronizeSelection(.workspaces)
        coordinator.setPresentation(true)
        let firstActivation = coordinator.activationGeneration
        coordinator.updateNativeSearchText(
            "docs",
            for: .workspaces,
            activationGeneration: firstActivation
        )
        _ = coordinator.commitSubmit()

        coordinator.synchronizeSelection(.notifications)
        coordinator.setPresentation(true)
        coordinator.updateNativeSearchText(
            "alerts",
            for: .notifications,
            activationGeneration: coordinator.activationGeneration
        )
        coordinator.updateNativeSearchText(
            "",
            for: .workspaces,
            activationGeneration: firstActivation
        )
        coordinator.updateNativeSearchText(
            "",
            for: .notifications,
            activationGeneration: firstActivation
        )

        #expect(coordinator.workspaces == "docs")
        #expect(coordinator.notifications == "")
        #expect(coordinator.activeNativeSearchText() == "alerts")
        #expect(coordinator.searchDestinationText(for: .notifications) == "alerts")
        #expect(coordinator.commitSubmit() == .notifications)
        #expect(coordinator.notifications == "alerts")
    }

    @Test func sidebarDestinationPickRescopesPresentedSearchOrCancelsIt() {
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .workspaces)
        coordinator.beginSearch(for: .workspaces)

        coordinator.selectDestination(.feed)
        #expect(coordinator.destination == .feed)
        #expect(coordinator.isPresented)
        #expect(coordinator.scope == .feed)

        coordinator.selectDestination(.cloud)
        #expect(coordinator.destination == .cloud)
        #expect(coordinator.isPresented == false)
        #expect(coordinator.scope == .feed)
    }

    @Test func sidebarDestinationPickWithoutSearchFollowsScope() {
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .workspaces)

        coordinator.selectDestination(.notifications)

        #expect(coordinator.destination == .notifications)
        #expect(coordinator.isPresented == false)
        #expect(coordinator.scope == .notifications)
    }

    @Test(arguments: [MobilePrimarySearchScope.feed, .notifications])
    func unfoldingDuringSearchKeepsTheSessionThroughTheScaffoldCallback(
        scope: MobilePrimarySearchScope
    ) {
        // Folded: the compact scaffold shows the Search tab over `scope`.
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .workspaces)
        coordinator.updateLayout(isCompact: true, hostsDestinationsInSidebar: false)
        coordinator.selectScaffoldTab(scope.primaryTab)
        coordinator.selectScaffoldTab(.search)
        coordinator.beginSearch(for: scope)
        coordinator.updateNativeSearchText(
            "agent",
            for: scope,
            activationGeneration: coordinator.activationGeneration
        )

        // Unfold: the scaffold moves to the split layout's tab and reports it.
        coordinator.updateLayout(isCompact: false, hostsDestinationsInSidebar: true)
        #expect(coordinator.scaffoldTab == .workspaces)
        coordinator.scaffoldSelectionChanged(coordinator.scaffoldTab)
        coordinator.selectScaffoldTab(coordinator.scaffoldTab)

        #expect(coordinator.destination == scope.primaryTab)
        #expect(coordinator.scope == scope)
        #expect(coordinator.isPresented)
        #expect(coordinator.activeNativeSearchText() == "agent")
    }

    @Test func foldingDuringNotificationsSearchCommitsTheDraftAndKeepsTheDestination() {
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .workspaces)
        coordinator.updateLayout(isCompact: false, hostsDestinationsInSidebar: true)
        coordinator.selectDestination(.notifications)
        coordinator.beginSearch(for: .notifications)
        coordinator.updateNativeSearchText(
            "deploy",
            for: .notifications,
            activationGeneration: coordinator.activationGeneration
        )

        coordinator.updateLayout(isCompact: true, hostsDestinationsInSidebar: false)

        #expect(coordinator.destination == .notifications)
        #expect(coordinator.scaffoldTab == .notifications)
        #expect(coordinator.isPresented == false)
        #expect(coordinator.searchDestinationText(for: .notifications) == "deploy")
    }

    /// Folding a Duo while the detail shows a workspace lands on that
    /// workspace, not on the destination the sidebar happened to show.
    @Test func foldingWithAWorkspaceOpenReturnsToWorkspaces() {
        for sidebarDestination in [MobilePrimaryTab.feed, .notifications, .cloud] {
            let coordinator = MobilePrimarySearchCoordinator(initialScope: .workspaces)
            coordinator.updateLayout(isCompact: false, hostsDestinationsInSidebar: true)
            coordinator.selectDestination(sidebarDestination)

            coordinator.updateLayout(isCompact: true, hostsDestinationsInSidebar: false, opensWorkspace: true)

            #expect(coordinator.destination == .workspaces)
            #expect(coordinator.scaffoldTab == .workspaces)
            #expect(coordinator.scope == .workspaces)
        }

        // With no workspace open, the stack keeps the sidebar's destination.
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .workspaces)
        coordinator.updateLayout(isCompact: false, hostsDestinationsInSidebar: true)
        coordinator.selectDestination(.feed)
        coordinator.updateLayout(isCompact: true, hostsDestinationsInSidebar: false, opensWorkspace: false)
        #expect(coordinator.destination == .feed)
        #expect(coordinator.scaffoldTab == .feed)
    }

    /// An iPad split shows destinations in the tab bar, so narrowing it to the
    /// stack keeps the tab the person picked even with a workspace open.
    @Test func narrowingATabBarSplitKeepsThePickedTab() {
        for tab in [MobilePrimaryTab.feed, .notifications, .cloud] {
            let coordinator = MobilePrimarySearchCoordinator(initialScope: .workspaces)
            coordinator.updateLayout(isCompact: false, hostsDestinationsInSidebar: false)
            coordinator.selectScaffoldTab(tab)

            coordinator.updateLayout(isCompact: true, hostsDestinationsInSidebar: false, opensWorkspace: true)

            #expect(coordinator.destination == tab)
            #expect(coordinator.scaffoldTab == tab)
        }
    }

    @Test func scaffoldTabFollowsTheDestinationUnlessTheSidebarHostsIt() {
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .workspaces)
        for destination in [MobilePrimaryTab.home, .workspaces, .feed, .notifications, .cloud] {
            coordinator.updateLayout(isCompact: true, hostsDestinationsInSidebar: false)
            coordinator.selectScaffoldTab(destination)
            #expect(coordinator.destination == destination)
            #expect(coordinator.scaffoldTab == destination)

            coordinator.updateLayout(isCompact: false, hostsDestinationsInSidebar: true)
            #expect(coordinator.scaffoldTab == .workspaces)
            coordinator.selectScaffoldTab(.workspaces)
            #expect(coordinator.destination == destination)
        }
    }

    @Test func destinationChangesKeepTheSearchScopeInStep() {
        let coordinator = MobilePrimarySearchCoordinator(initialScope: .workspaces)
        coordinator.updateLayout(isCompact: false, hostsDestinationsInSidebar: true)

        coordinator.destination = .feed
        #expect(coordinator.scope == .feed)

        // The hosted scaffold's physical tab never re-scopes search.
        coordinator.scaffoldSelectionChanged(.workspaces)
        #expect(coordinator.scope == .feed)
    }
}
