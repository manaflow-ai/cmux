import AppKit
import Foundation

extension ImmersiveOnboardingHostImpl {
    // MARK: - Beat 1 / 4

    public func runTourBeat1(onCompleted: (@MainActor () -> Void)? = nil) async {
        beat4JumpRequested = false; stopCursorDemo()
        shortcutTask?.cancel(); shortcutTask = nil; urlWatchTask?.cancel(); urlWatchTask = nil
        guard !Task.isCancelled, !isClosingForExit else { return }
        guard await waitForAppAndDaemon(maxAttempts: 250, intervalMs: 40) else { return }
        setPersonalizeBackgroundComposerHidden(false)
        await applyTourDemoSettings()
        guard !Task.isCancelled, !isClosingForExit else { return }
        ensureSidebarVisible()

        if splashPreStaged,
           !didSplitBrowserForTour,
           !didSplitTerminalForTour,
           let webappID = workspaceIDByName["webapp"],
           adapter.workspaceExists(webappID) {
            applyTourSidebarFilter()
            adapter.setNewTabPrewarm(count: 1)
            if adapter.activeWorkspaceID() != webappID {
                guard await selectWorkspaceAndWait(webappID) else { return }
            }
            guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == webappID else { return }
            await collapseExtraPanesLeavingAgentChat()
            if !adapter.hasActiveAgentChatView(),
               let paneID = adapter.focusedOrFirstPaneID() {
                adapter.openAgentChatReplacingBlankNewTab(inPaneID: paneID)
            }
            await OnboardingClock.pause(milliseconds: 60)
            guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == webappID else { return }
            await adapter.lockWorkspaceDisplayName(id: webappID, name: "webapp")
            guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == webappID else { return }
            adapter.promoteCurrentNewTabToChat()
            await OnboardingClock.pause(milliseconds: 260)
            guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == webappID else { return }
            beat1ReplayStartedDuringZoom = false
            let replayed = await runChatReplayNow(scenario: "webapp")
            if replayed, let onCompleted, !Task.isCancelled, !isClosingForExit {
                if await waitForBeat1ReplayDone(), !Task.isCancelled, !isClosingForExit {
                    onCompleted()
                }
            }
            return
        }
        beat1ReplayStartedDuringZoom = false

        captureOriginalWorkspaceIfNeeded()

        if workspaceIDByName.isEmpty {
            await sweepExistingDemoWorkspaces()
        } else if didSplitBrowserForTour || didSplitTerminalForTour {
            splashPreStaged = false
            didSplitBrowserForTour = false
            didSplitTerminalForTour = false
            didSendTerminalWelcome = false
            didOpenComputerUseTab = false
            didSetupCheckoutApiLayout = false
            didSendCheckoutApiTerminal = false
            tourBrowserTabID = nil
            tourBrowserSurface = nil
            if let oldWebapp = workspaceIDByName.removeValue(forKey: "webapp") {
                await adapter.closeWorkspaces([oldWebapp])
                if !adapter.workspaceExists(oldWebapp) {
                    createdWorkspaceIDs.removeAll { $0 == oldWebapp }
                }
            }
        }
        guard !Task.isCancelled, !isClosingForExit else { return }

        ensureSidebarVisible()

        _ = await ensureDemoWorkspace(name: "docs-site", withAgentChat: false)
        await waitForDedicatedWindowIfNeeded()
        _ = await ensureDemoWorkspace(name: "checkout-api", withAgentChat: true)
        if let webappID = await ensureDemoWorkspace(name: "webapp", withAgentChat: true) {
            await waitForDedicatedWindowIfNeeded()
            guard !Task.isCancelled, !isClosingForExit else { return }
            ensureSidebarVisible()
            applyTourSidebarFilter()
            adapter.setNewTabPrewarm(count: 1)
            guard await selectWorkspaceAndWait(webappID), !Task.isCancelled, !isClosingForExit else { return }
            if !adapter.hasActiveAgentChatView(),
               let paneID = adapter.focusedOrFirstPaneID() {
                adapter.openAgentTab(inPaneID: paneID)
            }
            splashPreStaged = true
            let replayed = await runChatReplayNow(scenario: "webapp")
            if replayed, let onCompleted, !Task.isCancelled, !isClosingForExit {
                if await waitForBeat1ReplayDone(), !Task.isCancelled, !isClosingForExit {
                    onCompleted()
                }
            }
        }
    }

    @discardableResult
    func waitForBeat1ReplayDone() async -> Bool {
        let script = "return Boolean(window.__cmuxOnbBeat1Done);"
        for _ in 0..<560 {
            guard !Task.isCancelled, !isClosingForExit else { return false }
            if isTrackedDemoWorkspace(adapter.mountedWorkspaceID()),
               let done = await adapter.callAgentChatScript(script, arguments: [:], inPaneID: nil, timeoutMs: 400) as? Bool,
               done {
                return true
            }
            await OnboardingClock.pause(milliseconds: 25)
        }
        return false
    }

    public func startTourBeat1ReplayNow() {
        beat1ReplayStartedDuringZoom = false
    }

    // MARK: - Beat 2 / 4

    public func runTourBeat2(onStepCompleted: @escaping @MainActor (String) -> Void) async {
        beat4JumpRequested = false; stopCursorDemo()
        shortcutTask?.cancel(); shortcutTask = nil; urlWatchTask?.cancel(); urlWatchTask = nil
        didSendTerminalWelcome = false
        guard !Task.isCancelled, !isClosingForExit else { return }
        guard await waitForAppAndDaemon(maxAttempts: 250, intervalMs: 40) else { return }
        setPersonalizeBackgroundComposerHidden(false)
        await ImmersiveDemoContent.writeTempText(
            ImmersiveDemoContent.beat2TermScriptBody,
            toPath: ImmersiveDemoContent.beat2TermScriptPath
        )
        await applyTourDemoSettings()
        guard !Task.isCancelled, !isClosingForExit else { return }
        ensureSidebarVisible()

        if workspaceIDByName["webapp"] == nil || didSplitBrowserForTour || didSplitTerminalForTour {
            await runTourBeat1()
        } else if let webappID = workspaceIDByName["webapp"] {
            _ = await selectWorkspaceAndWait(webappID)
        }

        guard !Task.isCancelled, !isClosingForExit, let webappID = workspaceIDByName["webapp"] else { return }
        let baselinePTYs = Set(adapter.ptySurfaceIDs(inWorkspace: webappID))

        urlWatchTask = Task { [weak self] in
            var reportedSplitRight = false
            var reportedOmnibar = false
            var reportedWebsite = false
            var reportedSplitDown = false
            var reportedTerminal = false

            while let self, !Task.isCancelled, !self.isClosingForExit {
                let daemonPanes = self.adapter.daemonPaneCount(inWorkspace: webappID)
                let mountedPanes = self.adapter.mountedPaneCount()

                if !reportedSplitRight, daemonPanes >= 2 || mountedPanes >= 2 {
                    reportedSplitRight = true
                    self.didSplitBrowserForTour = true
                    onStepCompleted("splitRight")
                }

                if reportedSplitRight, !reportedOmnibar, self.isOmnibarFocusedInRealWindow() {
                    reportedOmnibar = true
                    self.didSplitBrowserForTour = true
                    onStepCompleted("focusLocation")
                }

                if reportedSplitRight, !reportedWebsite,
                   let match = self.adapter.findBrowserTabWithRealWebsite(inWorkspace: webappID) {
                    if !reportedOmnibar {
                        reportedOmnibar = true
                        self.didSplitBrowserForTour = true
                        onStepCompleted("focusLocation")
                    }
                    reportedWebsite = true
                    self.tourBrowserTabID = match.tabID
                    if let surface = match.surfaceID {
                        self.tourBrowserSurface = surface
                    }
                    onStepCompleted("visitWebsite")
                }

                if reportedWebsite, !reportedSplitDown {
                    if daemonPanes >= 3 || mountedPanes >= 3 {
                        reportedSplitDown = true
                        self.didSplitTerminalForTour = true
                        onStepCompleted("splitDown")
                    }
                }

                if reportedWebsite, !reportedTerminal,
                   let ptySurface = self.adapter.firstConfirmedNewPTY(inWorkspace: webappID, excluding: baselinePTYs) {
                    if !reportedSplitDown {
                        reportedSplitDown = true
                        onStepCompleted("splitDown")
                    }
                    reportedTerminal = true
                    self.didSplitTerminalForTour = true
                    onStepCompleted("newSurface")
                    if !self.didSendTerminalWelcome {
                        self.didSendTerminalWelcome = true
                        Task { [weak self] in
                            await OnboardingClock.pause(milliseconds: 320)
                            guard let self, !self.isClosingForExit, self.workspaceIDByName["webapp"] == webappID else { return }
                            await self.adapter.sendTerminalText(
                                ImmersiveDemoContent.welcomeTerminalCommand,
                                toSurface: ptySurface
                            )
                        }
                    }
                    return
                }

                await OnboardingClock.pause(milliseconds: 120)
            }
        }
    }

    // MARK: - Beat 3 / 4

    public func runTourBeat3(
        onKeystroke: @escaping @MainActor () -> Void,
        onReturn: @escaping @MainActor () -> Void,
        onClick: @escaping @MainActor () -> Void,
        runCalculatorDemo: @escaping @MainActor () async -> Bool,
        onCompleted: @escaping @MainActor () -> Void
    ) async {
        beat4JumpRequested = false; stopCursorDemo()
        computerUseTask?.cancel()
        computerUseTask = nil
        urlWatchTask?.cancel()
        urlWatchTask = nil
        guard !Task.isCancelled, !isClosingForExit else { return }
        guard await waitForAppAndDaemon(maxAttempts: 250, intervalMs: 40) else { return }
        setPersonalizeBackgroundComposerHidden(false)
        await applyTourDemoSettings()
        guard !Task.isCancelled, !isClosingForExit else { return }
        ensureSidebarVisible()

        if workspaceIDByName["webapp"] == nil {
            await runTourBeat1()
        }
        if let webappID = workspaceIDByName["webapp"] {
            _ = await selectWorkspaceAndWait(webappID)
        }
        guard !Task.isCancelled, !isClosingForExit else { return }

        _ = await runChatReplayNow(scenario: "webapp-cu-prepare")
        guard !Task.isCancelled else { return }

        await OnboardingClock.pause(milliseconds: 220)
        guard !Task.isCancelled else { return }

        for ch in "@brow" {
            guard !Task.isCancelled else {
                await clearComposerInActiveAgentPane()
                return
            }
            await runComposerScript("return Boolean(window.__cmuxOnbComposerType && window.__cmuxOnbComposerType(ch));", args: ["ch": String(ch)])
            onKeystroke()
            await OnboardingClock.pause(milliseconds: 64)
        }

        await OnboardingClock.pause(milliseconds: 480)
        guard !Task.isCancelled else {
            await clearComposerInActiveAgentPane()
            return
        }

        await runComposerScript("return Boolean(window.__cmuxOnbComposerPickMention && window.__cmuxOnbComposerPickMention());", args: [:])
        onReturn()

        await OnboardingClock.pause(milliseconds: 240)
        guard !Task.isCancelled else {
            await clearComposerInActiveAgentPane()
            return
        }

        let query = "verify dark mode and tokens on localhost:5173"
        let letterCadenceMs: [Int] = [30, 40, 26, 42, 32, 28, 46, 34, 26, 40]
        for (idx, ch) in query.enumerated() {
            guard !Task.isCancelled else {
                await clearComposerInActiveAgentPane()
                return
            }
            await runComposerScript("return Boolean(window.__cmuxOnbComposerType && window.__cmuxOnbComposerType(ch));", args: ["ch": String(ch)])
            onKeystroke()
            let delayMs: Int
            if ch == " " {
                delayMs = 68
            } else if ch == ":" || ch == "-" || ch == "/" {
                delayMs = 56
            } else {
                delayMs = letterCadenceMs[idx % letterCadenceMs.count]
            }
            await OnboardingClock.pause(milliseconds: delayMs)
        }

        await OnboardingClock.pause(milliseconds: 220)
        guard !Task.isCancelled else {
            await clearComposerInActiveAgentPane()
            return
        }
        await runComposerScript("return Boolean(window.__cmuxOnbComposerSend && window.__cmuxOnbComposerSend());", args: [:])
        onReturn()

        await OnboardingClock.pause(milliseconds: 320)
        guard !Task.isCancelled else { return }

        guard let searchURL = ImmersiveDemoContent.computerUseSearchURL else { return }

        let finishBrowserUseAndRunComputerUse: @MainActor () -> Void = { [weak self] in
            guard let self, !self.isClosingForExit else { return }
            self.startChatReplay(scenario: "webapp-cu-done")
            self.computerUseTask?.cancel()
            self.computerUseTask = Task { [weak self] in
                guard let self else { return }
                await OnboardingClock.pause(milliseconds: 460)
                guard !Task.isCancelled, !self.isClosingForExit else { return }

                _ = await self.runChatReplayNow(scenario: "webapp-calc-prepare")
                guard !Task.isCancelled else { return }

                await OnboardingClock.pause(milliseconds: 180)
                guard !Task.isCancelled else { return }

                for ch in "@comp" {
                    guard !Task.isCancelled else {
                        await self.clearComposerInActiveAgentPane()
                        return
                    }
                    await self.runComposerScript("return Boolean(window.__cmuxOnbComposerType && window.__cmuxOnbComposerType(ch));", args: ["ch": String(ch)])
                    onKeystroke()
                    await OnboardingClock.pause(milliseconds: 64)
                }

                await OnboardingClock.pause(milliseconds: 460)
                guard !Task.isCancelled else {
                    await self.clearComposerInActiveAgentPane()
                    return
                }

                await self.runComposerScript("return Boolean(window.__cmuxOnbComposerPickMention && window.__cmuxOnbComposerPickMention());", args: [:])
                onReturn()

                await OnboardingClock.pause(milliseconds: 220)
                guard !Task.isCancelled else {
                    await self.clearComposerInActiveAgentPane()
                    return
                }

                let calcQuery = "calculate 1283 × 213 in Calculator"
                for (idx, ch) in calcQuery.enumerated() {
                    guard !Task.isCancelled else {
                        await self.clearComposerInActiveAgentPane()
                        return
                    }
                    await self.runComposerScript("return Boolean(window.__cmuxOnbComposerType && window.__cmuxOnbComposerType(ch));", args: ["ch": String(ch)])
                    onKeystroke()
                    let delayMs = ch == " " ? 68 : letterCadenceMs[idx % letterCadenceMs.count]
                    await OnboardingClock.pause(milliseconds: delayMs)
                }

                await OnboardingClock.pause(milliseconds: 220)
                guard !Task.isCancelled else {
                    await self.clearComposerInActiveAgentPane()
                    return
                }
                await self.runComposerScript("return Boolean(window.__cmuxOnbComposerSend && window.__cmuxOnbComposerSend());", args: [:])
                onReturn()

                await OnboardingClock.pause(milliseconds: 240)
                guard !Task.isCancelled else { return }

                let finished = await runCalculatorDemo()
                guard finished, !Task.isCancelled else { return }

                self.startChatReplay(scenario: "webapp-calc-done")
                onCompleted()
            }
        }

        let webappID = workspaceIDByName["webapp"] ?? ""
        if !didOpenComputerUseTab {
            didOpenComputerUseTab = true
            didSplitBrowserForTour = true
            if let browserPaneID = adapter.browserPaneID(inWorkspace: webappID, matchingSurface: nil) {
                adapter.openBrowserTab(
                    inPaneID: browserPaneID,
                    url: searchURL,
                    splitRight: false,
                    useWebKit: true
                ) { [weak self] surface in
                    guard let self else { return }
                    self.tourBrowserSurface = surface
                    self.resolveAndStartBrowserCursor(
                        surface: surface,
                        startChoreography: true,
                        onClick: onClick,
                        onCompleted: finishBrowserUseAndRunComputerUse
                    )
                }
            } else if let paneID = adapter.focusedOrFirstPaneID() {
                adapter.openBrowserTab(
                    inPaneID: paneID,
                    url: searchURL,
                    splitRight: true,
                    useWebKit: true
                ) { [weak self] surface in
                    guard let self else { return }
                    self.tourBrowserSurface = surface
                    self.resolveAndStartBrowserCursor(
                        surface: surface,
                        startChoreography: true,
                        onClick: onClick,
                        onCompleted: finishBrowserUseAndRunComputerUse
                    )
                }
            }
        } else if let existingBrowserID = tourBrowserTabID ?? adapter.findAnyBrowserTab(inWorkspace: webappID)?.tabID {
            tourBrowserTabID = existingBrowserID
            adapter.loadBrowserURL(searchURL, inTabID: existingBrowserID, onlyIfNil: false)
            startBrowserCursorChoreography(
                targetTabID: existingBrowserID,
                onClick: onClick,
                onCompleted: finishBrowserUseAndRunComputerUse
            )
        }
    }

    // MARK: - Beat 4 / 4

    public func runTourBeat4(onUserJumped: @escaping @MainActor () -> Void) async {
        stopCursorDemo()
        computerUseTask?.cancel(); computerUseTask = nil; jumpWatchTask?.cancel(); jumpWatchTask = nil
        guard !Task.isCancelled, !isClosingForExit else { return }
        guard await waitForAppAndDaemon(maxAttempts: 250, intervalMs: 40) else { return }
        setPersonalizeBackgroundComposerHidden(false)
        await applyTourDemoSettings()
        guard !Task.isCancelled, !isClosingForExit else { return }
        ensureSidebarVisible()

        if workspaceIDByName["webapp"] == nil || workspaceIDByName["checkout-api"] == nil {
            let requestedEarly = beat4JumpRequested
            await runTourBeat1()
            beat4JumpRequested = beat4JumpRequested || requestedEarly
        }
        if !beat4JumpRequested, let webappID = workspaceIDByName["webapp"] { _ = await selectWorkspaceAndWait(webappID) }

        guard !Task.isCancelled, !isClosingForExit, let targetID = workspaceIDByName["checkout-api"] else { return }
        if let pendingApi = apiConfirmTask { _ = await pendingApi.value; apiConfirmTask = nil }
        guard !Task.isCancelled, !isClosingForExit else { return }
        await prewarmCheckoutApiInBackground(apiID: targetID)

        if !beat4JumpRequested {
            await OnboardingClock.pause(milliseconds: 350)
            guard !Task.isCancelled, !isClosingForExit else { return }
            if !beat4JumpRequested {
                applyTourSidebarFilter(first: targetID)
                adapter.sendDaemonNotification(
                    inWorkspace: targetID,
                    title: "checkout-api finished",
                    body: "Tax rounding fixed · 14 tests passed & server up on :8080"
                )
            }
        }
        if beat4JumpRequested, adapter.activeWorkspaceID() != targetID || adapter.isShowingTopPage() { _ = await selectWorkspaceAndWait(targetID) }
        guard !Task.isCancelled, !isClosingForExit else { return }

        if adapter.activeWorkspaceID() == targetID && !adapter.isShowingTopPage() {
            beat4JumpRequested = false; onUserJumped()
            await setupCheckoutApiLayout(apiID: targetID); await focusCheckoutApiNewMessage()
            return
        }

        jumpWatchTask = Task { [weak self] in
            while let self, !Task.isCancelled, !self.isClosingForExit {
                if self.beat4JumpRequested, self.adapter.activeWorkspaceID() != targetID || self.adapter.isShowingTopPage() {
                    _ = await self.selectWorkspaceAndWait(targetID)
                }
                if self.adapter.activeWorkspaceID() == targetID && !self.adapter.isShowingTopPage() {
                    self.beat4JumpRequested = false; onUserJumped()
                    await self.setupCheckoutApiLayout(apiID: targetID); await self.focusCheckoutApiNewMessage()
                    return
                }
                await OnboardingClock.pause(milliseconds: 20)
            }
        }
    }

    private func focusCheckoutApiNewMessage() async {
        await NewMessageSpotlightCircle.focusAndMeasure(adapter: adapter, isAlive: { [weak self] in
            guard let self, !self.isClosingForExit else { return false }
            return self.isTrackedDemoWorkspace(self.adapter.mountedWorkspaceID())
        }, onMeasured: { [weak self] circle in self?.onNewMessageSpotlight?(circle) })
    }

    private func setupCheckoutApiLayout(apiID: String) async {
        for _ in 0..<25 {
            guard !Task.isCancelled, !isClosingForExit else { return }
            if adapter.mountedWorkspaceID() == apiID { break }
            await OnboardingClock.pause(milliseconds: 40)
        }
        guard !Task.isCancelled, !isClosingForExit,
              workspaceIDByName["checkout-api"] == apiID,
              adapter.mountedWorkspaceID() == apiID else { return }

        if !didSetupCheckoutApiLayout {
            didSetupCheckoutApiLayout = true

            var resolvedChatPaneID = adapter.agentChatPaneID()
            if resolvedChatPaneID == nil {
                for _ in 0..<30 {
                    guard !Task.isCancelled, !isClosingForExit,
                          workspaceIDByName["checkout-api"] == apiID,
                          adapter.mountedWorkspaceID() == apiID else { return }
                    if let found = adapter.agentChatPaneID() {
                        resolvedChatPaneID = found
                        break
                    }
                    await OnboardingClock.pause(milliseconds: 50)
                }
            }
            guard !Task.isCancelled, !isClosingForExit,
                  workspaceIDByName["checkout-api"] == apiID,
                  adapter.mountedWorkspaceID() == apiID,
                  let chatPaneID = resolvedChatPaneID ?? adapter.focusedOrFirstPaneID() else { return }

            apiReplayTask?.cancel()
            let chatReplayTask = Task { [weak self] in
                guard let self, !self.isClosingForExit else { return }
                _ = await self.runChatReplayNow(scenario: "api", targetPaneID: chatPaneID)
            }
            apiReplayTask = chatReplayTask
            defer {
                chatReplayTask.cancel()
                if self.apiReplayTask == chatReplayTask {
                    self.apiReplayTask = nil
                }
            }

            var createdBrowserSurface: String?
            if let apiURL = ImmersiveDemoContent.apiExplorerPreviewURL {
                adapter.openBrowserTab(
                    inPaneID: chatPaneID,
                    url: apiURL,
                    splitRight: true,
                    useWebKit: true
                ) { surface in
                    createdBrowserSurface = surface
                }
            }

            var rightPaneID: String?
            for _ in 0..<40 {
                guard !Task.isCancelled, !isClosingForExit,
                      workspaceIDByName["checkout-api"] == apiID,
                      adapter.mountedWorkspaceID() == apiID else { return }
                if rightPaneID == nil {
                    rightPaneID = adapter.firstOtherPaneID(excluding: chatPaneID)
                }
                if rightPaneID != nil && createdBrowserSurface != nil {
                    break
                }
                await OnboardingClock.pause(milliseconds: 45)
            }

            if let rightPaneID {
                await OnboardingClock.pause(milliseconds: 80)
                guard !Task.isCancelled, !isClosingForExit,
                      workspaceIDByName["checkout-api"] == apiID,
                      adapter.mountedWorkspaceID() == apiID else { return }

                await ImmersiveDemoContent.writeTempText(
                    ImmersiveDemoContent.checkoutApiTermScriptBody,
                    toPath: ImmersiveDemoContent.checkoutApiTermScriptPath
                )
                guard !Task.isCancelled, !isClosingForExit,
                      workspaceIDByName["checkout-api"] == apiID,
                      adapter.mountedWorkspaceID() == apiID else { return }
                if await adapter.createDirectTerminalAndSplitDown(
                    inWorkspace: apiID,
                    argv: ["/bin/sh", ImmersiveDemoContent.checkoutApiTermScriptPath],
                    name: "~/checkout-api",
                    targetPaneID: rightPaneID
                ) != nil {
                    didSendCheckoutApiTerminal = true
                } else {
                    let baselinePTYs = Set(adapter.ptySurfaceIDs(inWorkspace: apiID))
                    performInternalAction("splitDown", paneTargetID: rightPaneID, opensTerminal: true)

                    if !didSendCheckoutApiTerminal {
                        didSendCheckoutApiTerminal = true
                        Task { [weak self] in
                            guard let self else { return }
                            for _ in 0..<25 {
                                guard !Task.isCancelled, !self.isClosingForExit, self.workspaceIDByName["checkout-api"] == apiID else { return }
                                if let ptySurface = self.adapter.firstConfirmedNewPTY(inWorkspace: apiID, excluding: baselinePTYs) {
                                    await OnboardingClock.pause(milliseconds: 220)
                                    guard !self.isClosingForExit, self.workspaceIDByName["checkout-api"] == apiID else { return }
                                    await self.adapter.sendTerminalText(
                                        ImmersiveDemoContent.checkoutApiTerminalCommand,
                                        toSurface: ptySurface
                                    )
                                    return
                                }
                                await OnboardingClock.pause(milliseconds: 80)
                            }
                        }
                    }
                }

                await OnboardingClock.pause(milliseconds: 40)
                guard !Task.isCancelled, !isClosingForExit,
                      workspaceIDByName["checkout-api"] == apiID,
                      adapter.mountedWorkspaceID() == apiID else { return }
                adapter.focusPane(chatPaneID, refreshAttention: true)

                if let apiURL = ImmersiveDemoContent.apiExplorerPreviewURL {
                    let surfaceToLoad = createdBrowserSurface
                    Task { [weak self] in
                        guard let self else { return }
                        await OnboardingClock.pause(milliseconds: 80)
                        guard !self.isClosingForExit, self.workspaceIDByName["checkout-api"] == apiID else { return }
                        let tabID = surfaceToLoad.flatMap { self.adapter.findBrowserTabID(forSurface: $0) }
                            ?? self.adapter.findAnyBrowserTab(inWorkspace: apiID)?.tabID
                        if let tabID {
                            self.adapter.loadBrowserURL(apiURL, inTabID: tabID, onlyIfNil: true)
                        }
                    }
                }
            } else {
                adapter.focusPane(chatPaneID, refreshAttention: true)
            }
            await chatReplayTask.value
        } else {
            let chatPaneID = adapter.agentChatPaneID()
            if let chatPaneID {
                adapter.focusPane(chatPaneID, refreshAttention: true)
            }
            _ = await runChatReplayNow(scenario: "api", targetPaneID: chatPaneID)
        }
    }

    // MARK: - Personalize & Shortcuts

    public func previewWorkStyle(_ style: WorkStyle) {
        guard !isClosingForExit else { return }
        adapter.tidyOnboardingTabs()
        let info = adapter.paneTabInfos(inPaneID: nil)
        let cur = info.tabs.first { $0.id == info.selectedID }
        switch style {
        case .terminal:
            if cur?.isPTY == true { return }
            let blankID = (cur?.isNewTab == true) ? cur?.id : nil
            if let pty = info.tabs.first(where: { $0.isPTY }) {
                adapter.selectTab(pty.id, inPaneID: nil)
                if let blankID { adapter.closeTabs([blankID], inPaneID: nil) }
                return
            }
            didOpenTerminalForWorkStylePreview = true
            adapter.openTerminalTab(inPaneID: adapter.focusedOrFirstPaneID() ?? "", typing: nil)
            if let blankID {
                Task { [weak self] in
                    await OnboardingClock.pause(milliseconds: 90, reason: "close-blank-workstyle")
                    guard let self, !self.isClosingForExit else { return }
                    self.adapter.closeTabs([blankID], inPaneID: nil)
                }
            }
        case .gui:
            if cur?.isNewTab == true {
                if personalizeComposerHidden { setPersonalizeBackgroundComposerHidden(true) }
                return
            }
            let ptyID = (didOpenTerminalForWorkStylePreview && cur?.isPTY == true) ? cur?.id : nil
            if let nt = info.tabs.first(where: { $0.isNewTab }) {
                adapter.selectTab(nt.id, inPaneID: nil)
                if let ptyID {
                    didOpenTerminalForWorkStylePreview = false
                    adapter.closeTabs([ptyID], inPaneID: nil)
                }
                if personalizeComposerHidden { setPersonalizeBackgroundComposerHidden(true) }
                return
            }
            if let ptyID {
                didOpenTerminalForWorkStylePreview = false
                adapter.openNewTabPage(inPaneID: nil, reusingShown: false)
                if personalizeComposerHidden { setPersonalizeBackgroundComposerHidden(true) }
                Task { [weak self] in
                    await OnboardingClock.pause(milliseconds: 90, reason: "close-pty-workstyle")
                    guard let self, !self.isClosingForExit else { return }
                    self.adapter.closeTabs([ptyID], inPaneID: nil)
                }
            }
        }
    }

    public func performTourShortcut(_ actionID: String) {
        guard !isClosingForExit, adapter.realAppWindow() != nil else { return }
        if actionID == "visitWebsite" {
            adapter.focusRealWindow()
        }
        let webappID = workspaceIDByName["webapp"] ?? ""

        switch actionID {
        case "splitRight":
            didSplitBrowserForTour = true
            performInternalAction("splitRight")
        case "focusLocation":
            didSplitBrowserForTour = true
            adapter.focusRealWindow()
            if let rightPaneID = rightTourPaneID() {
                adapter.focusPane(rightPaneID, refreshAttention: false)
                performInternalAction("focusLocation", paneTargetID: rightPaneID)
            }
            shortcutTask = Task { [weak self] in
                for _ in 0..<12 {
                    await OnboardingClock.pause(milliseconds: 50, reason: "focus-location-retry")
                    guard let self, !Task.isCancelled, !self.isClosingForExit else { return }
                    if self.isOmnibarFocusedInRealWindow() { return }
                    guard let rightPaneID = self.rightTourPaneID() else { continue }
                    self.adapter.focusRealWindow()
                    self.adapter.focusPane(rightPaneID, refreshAttention: false)
                    self.performInternalAction("focusLocation", paneTargetID: rightPaneID)
                }
            }
        case "visitWebsite":
            if let url = URL(string: "https://cmux.com") {
                if let match = adapter.findAnyBrowserTab(inWorkspace: webappID) {
                    adapter.loadBrowserURL(url, inTabID: match.tabID, onlyIfNil: false)
                    tourBrowserTabID = match.tabID
                    if let s = match.surfaceID { tourBrowserSurface = s }
                } else {
                    let rightPaneID = rightTourPaneID() ?? adapter.focusedOrFirstPaneID()
                    if let rightPaneID {
                        adapter.focusPane(rightPaneID, refreshAttention: false)
                    }
                    let blankNewTabs = adapter.paneTabInfos(inPaneID: rightPaneID).tabs
                        .filter(\.isNewTab)
                        .map(\.id)
                    performInternalAction("openBrowser", paneTargetID: rightPaneID, urlArgument: "https://cmux.com")
                    if !blankNewTabs.isEmpty, let rightPaneID {
                        Task { [weak self] in
                            await OnboardingClock.pause(milliseconds: 140)
                            guard let self, !self.isClosingForExit else { return }
                            let now = self.adapter.paneTabInfos(inPaneID: rightPaneID)
                            guard now.tabs.count + now.pageTabIDs.count > blankNewTabs.count else { return }
                            self.adapter.closeTabs(blankNewTabs, inPaneID: rightPaneID)
                        }
                    }
                }
            }
        case "splitDown":
            if let browserPaneID = adapter.browserPaneID(inWorkspace: webappID, matchingSurface: tourBrowserSurface) {
                adapter.focusPane(browserPaneID, refreshAttention: false)
            }
            didSplitTerminalForTour = true
            performInternalAction("splitDown")
        case "newSurface":
            didSplitTerminalForTour = true
            let targetPaneID = adapter.bottomRightTerminalTargetPaneID(inWorkspace: webappID) ?? adapter.focusedOrFirstPaneID()
            if let paneID = targetPaneID {
                adapter.focusPane(paneID, refreshAttention: false)
                didSendTerminalWelcome = true
                Task { [weak self] in
                    await ImmersiveDemoContent.writeTempText(
                        ImmersiveDemoContent.beat2TermScriptBody,
                        toPath: ImmersiveDemoContent.beat2TermScriptPath
                    )
                    guard let self, !self.isClosingForExit else { return }
                    self.adapter.openTerminalTab(inPaneID: paneID, typing: ImmersiveDemoContent.welcomeTerminalCommand)
                }
            } else {
                performInternalAction("newSurface")
            }
        case "jumpToUnread":
            beat4JumpRequested = true; adapter.focusRealWindow(); shortcutTask?.cancel()
            shortcutTask = Task { [weak self] in
                guard let self, !self.isClosingForExit else { return }
                if let pending = self.apiConfirmTask { _ = await pending.value; self.apiConfirmTask = nil }
                guard !Task.isCancelled, !self.isClosingForExit, let apiID = self.workspaceIDByName["checkout-api"] else { return }
                _ = await self.selectWorkspaceAndWait(apiID)
            }
        default:
            performInternalAction(actionID)
        }
    }

    private func rightTourPaneID() -> String? {
        if let chatPaneID = adapter.agentChatPaneID() {
            return adapter.firstOtherPaneID(excluding: chatPaneID)
        }
        return adapter.mountedPaneIDs().dropFirst().first
    }

    private func isOmnibarFocusedInRealWindow() -> Bool {
        guard let appWindow = adapter.realAppWindow(),
              let textView = appWindow.firstResponder as? NSTextView,
              let delegate = textView.delegate else {
            return false
        }
        return String(describing: type(of: delegate)).contains("AddressField")
    }
}
