import AppKit
import CmuxNextPages
import Foundation

extension ImmersiveOnboardingHostImpl {
    public func prepareSplashLivePreview() async {
        let prepStart = CFAbsoluteTimeGetCurrent()
        var prepTrace: [String] = []
        let logPrep: (String) -> Void = { label in
            let ms = Int(round((CFAbsoluteTimeGetCurrent() - prepStart) * 1000))
            prepTrace.append("\(label)=\(ms)ms")
            let line = prepTrace.joined(separator: " ") + "\n"
            Task {
                await ImmersiveDemoContent.writeTempText(line, toPath: "/tmp/cmux-onboarding-prep.log")
            }
        }
        guard !Task.isCancelled, !isClosingForExit else { return }
        guard await waitForAppAndDaemon(maxAttempts: 500, intervalMs: 20) else { return }
        guard !Task.isCancelled, !isClosingForExit else { return }
        logPrep("ctrlReady")
        setPersonalizeBackgroundComposerHidden(false)
        if let win = adapter.realAppWindow() {
            opticalRegistry.setTreeAlpha(0, window: win)
        }
        // Apply clean factory-default settings BEFORE creating or displaying the Splash workspace so
        // every pane, tab strip, and chrome style starts on exact cmux defaults.
        await applyTourDemoSettings()
        guard !Task.isCancelled, !isClosingForExit else { return }
        logPrep("settingsDone")
        captureOriginalWorkspaceIfNeeded()

        if workspaceIDByName.isEmpty {
            await sweepExistingDemoWorkspaces()
            await OnboardingClock.pause(milliseconds: 20)
        } else {
            splashPreStaged = false
            didSplitBrowserForTour = false
            didSplitTerminalForTour = false
            didSendTerminalWelcome = false
            didOpenComputerUseTab = false
            didSetupCheckoutApiLayout = false
            didSendCheckoutApiTerminal = false
            tourBrowserTabID = nil
            tourBrowserSurface = nil
            var staleIDs: [String] = []
            for key in ["webapp", "dashboard", "webapp-showcase", "beat1-cached", "personalize-preview"] {
                if let oldID = workspaceIDByName.removeValue(forKey: key) {
                    staleIDs.append(oldID)
                }
            }
            if !staleIDs.isEmpty {
                await adapter.closeWorkspaces(staleIDs)
                createdWorkspaceIDs.removeAll { staleIDs.contains($0) && !adapter.workspaceExists($0) }
                await OnboardingClock.pause(milliseconds: 20)
            }
        }
        guard !Task.isCancelled, !isClosingForExit else { return }
        logPrep("swept")
        ensureSidebarVisible()

        let paintedScript = """
        return document.querySelectorAll('[id^=acpmux-row-]').length >= 2
          && document.documentElement.dataset.onboardingSplashScale === 'true';
        """

        if let cachedShowcaseID = workspaceIDByName["webapp-bg"],
           adapter.workspaceExists(cachedShowcaseID) {
            applyTourSidebarFilter()
            let mountedCached = await selectWorkspaceAndWait(cachedShowcaseID)
            guard !Task.isCancelled, !isClosingForExit else { return }
            setPersonalizeBackgroundComposerHidden(false)
            if let content = adapter.realAppWindow()?.contentView {
                PageWebView.syncChromiumVisibility(in: content)
            }
            splashSetSidebarVisible(true, animated: false)
            if mountedCached,
               adapter.mountedPaneCount() >= 3,
               let chatPaneID = adapter.agentChatPaneID() ?? adapter.focusedOrFirstPaneID() {
                var painted = (await adapter.callAgentChatScript(paintedScript, arguments: [:], inPaneID: chatPaneID, timeoutMs: 250) as? Bool) == true
                if !painted {
                    logPrep("cacheRepaint")
                    if await runChatReplayNow(scenario: "webapp-splash", targetPaneID: chatPaneID, maxAttempts: 40) {
                        for iter in 0..<60 {
                            guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == cachedShowcaseID else { return }
                            if let ok = await adapter.callAgentChatScript(paintedScript, arguments: [:], inPaneID: chatPaneID, timeoutMs: 200) as? Bool, ok {
                                painted = true
                                break
                            }
                            if iter > 0 && iter % 20 == 0 {
                                setPersonalizeBackgroundComposerHidden(false)
                                _ = await runChatReplayNow(scenario: "webapp-splash", targetPaneID: chatPaneID, maxAttempts: 20)
                            }
                            await OnboardingClock.pause(milliseconds: 20)
                        }
                    }
                }
                if painted {
                    await OnboardingClock.pause(milliseconds: 20)
                    guard !Task.isCancelled, !isClosingForExit else { return }
                    splashPreStaged = true
                    logPrep("cacheHit")
                    pendingWarmupWorkspaces = (
                        apiID: workspaceIDByName["checkout-api"],
                        docsID: workspaceIDByName["docs-site"]
                    )
                    return
                }
            }
            // Stale or unpainted cache: close and rebuild fresh so Splash never shows a blank pane.
            logPrep("cacheStale")
            workspaceIDByName.removeValue(forKey: "webapp-bg")
            await adapter.closeWorkspaces([cachedShowcaseID])
            if !adapter.workspaceExists(cachedShowcaseID) {
                createdWorkspaceIDs.removeAll { $0 == cachedShowcaseID }
            }
            await OnboardingClock.pause(milliseconds: 20)
            guard !Task.isCancelled, !isClosingForExit else { return }
        }

        guard let showcaseID = await ensureDemoWorkspace(
            name: "webapp",
            storeKey: "webapp-bg",
            withAgentChat: true,
            lockNameImmediately: false
        ) else { return }
        guard !Task.isCancelled, !isClosingForExit else { return }
        await waitForDedicatedWindowIfNeeded()
        guard !Task.isCancelled, !isClosingForExit else { return }
        if let win = adapter.realAppWindow() {
            opticalRegistry.setTreeAlpha(0, window: win)
        }
        ensureSidebarVisible()
        logPrep("wsCreated")

        let apiStarted = startQuietOptimisticWorkspace(
            name: "checkout-api",
            storeKey: "checkout-api",
            withAgentChat: true,
            opensNewTabPage: false,
            belowWorkspaceID: showcaseID
        )
        apiConfirmTask = apiStarted.confirmTask
        let docsStarted = startQuietOptimisticWorkspace(
            name: "docs-site",
            storeKey: "docs-site",
            withAgentChat: false,
            opensNewTabPage: true,
            belowWorkspaceID: apiStarted.id
        )
        docsConfirmTask = docsStarted.confirmTask
        let apiID: String? = apiStarted.id
        let docsID: String? = docsStarted.id

        Task { [weak self] in
            guard let self, !self.isClosingForExit, self.workspaceIDByName["webapp-bg"] == showcaseID else { return }
            await self.adapter.lockWorkspaceDisplayName(id: showcaseID, name: "webapp")
        }

        applyTourSidebarFilter()
        let mountedShowcase = await selectWorkspaceAndWait(showcaseID)
        guard mountedShowcase, !Task.isCancelled, !isClosingForExit else { return }
        logPrep("wsSelected")

        adapter.prewarmChatView(forWorkspaceID: showcaseID)
        setPersonalizeBackgroundComposerHidden(false)
        var resolvedChatPaneID = adapter.agentChatPaneID()
        if resolvedChatPaneID == nil {
            for _ in 0..<30 {
                guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == showcaseID else { return }
                if let id = adapter.agentChatPaneID() {
                    resolvedChatPaneID = id
                    break
                }
                await OnboardingClock.pause(milliseconds: 20)
            }
        }
        if !Task.isCancelled, !isClosingForExit,
           adapter.mountedWorkspaceID() == showcaseID,
           let chatPaneID = resolvedChatPaneID ?? adapter.focusedOrFirstPaneID() {
            splashReplayTask?.cancel()
            let chatReplayTask = Task { [weak self] in
                guard let self, !self.isClosingForExit else { return }
                _ = await self.runChatReplayNow(scenario: "webapp-splash", targetPaneID: chatPaneID)
            }
            splashReplayTask = chatReplayTask
            defer {
                chatReplayTask.cancel()
                if self.splashReplayTask == chatReplayTask {
                    self.splashReplayTask = nil
                }
            }

            let splashBrowserURL = ImmersiveDemoContent.splashWebappBrowserURL ?? ImmersiveDemoContent.computerUseSearchURL
            var createdBrowserSurface: String?
            if let browserURL = splashBrowserURL {
                adapter.openBrowserTab(
                    inPaneID: chatPaneID,
                    url: browserURL,
                    splitRight: true,
                    useWebKit: true
                ) { surface in
                    createdBrowserSurface = surface
                }
            }

            var rightPaneID: String?
            for _ in 0..<50 {
                guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == showcaseID else { return }
                if rightPaneID == nil {
                    rightPaneID = adapter.firstOtherPaneID(excluding: chatPaneID)
                }
                if rightPaneID != nil && createdBrowserSurface != nil {
                    break
                }
                await OnboardingClock.pause(milliseconds: 16)
            }
            logPrep("browserSplit")

            var sentPtySurface: String?
            var spawnedDirectTermScript = false
            if let rightPaneID {
                await OnboardingClock.pause(milliseconds: 16)
                guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == showcaseID else { return }

                await ImmersiveDemoContent.removeTempFile(atPath: ImmersiveDemoContent.splashWebappTermDonePath)
                await ImmersiveDemoContent.writeTempText(
                    ImmersiveDemoContent.splashWebappTermScriptBody,
                    toPath: ImmersiveDemoContent.splashWebappTermScriptPath
                )
                guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == showcaseID else { return }

                if let surface = await adapter.createDirectTerminalAndSplitDown(
                    inWorkspace: showcaseID,
                    argv: ["/bin/sh", ImmersiveDemoContent.splashWebappTermScriptPath],
                    name: "~/webapp",
                    targetPaneID: rightPaneID
                ) {
                    sentPtySurface = surface
                    spawnedDirectTermScript = true
                } else {
                    let baselinePTYs = Set(adapter.ptySurfaceIDs(inWorkspace: showcaseID))
                    performInternalAction("splitDown", paneTargetID: rightPaneID, opensTerminal: true)

                    for _ in 0..<40 {
                        guard !Task.isCancelled, !isClosingForExit, self.workspaceIDByName["webapp-bg"] == showcaseID else { return }
                        if let ptySurface = adapter.firstConfirmedNewPTY(inWorkspace: showcaseID, excluding: baselinePTYs) {
                            await OnboardingClock.pause(milliseconds: 120)
                            guard !Task.isCancelled, !isClosingForExit, self.workspaceIDByName["webapp-bg"] == showcaseID else { return }
                            sentPtySurface = ptySurface
                            await adapter.sendTerminalText(
                                " exec sh \(ImmersiveDemoContent.splashWebappTermScriptPath)\n",
                                toSurface: ptySurface
                            )
                            break
                        }
                        await OnboardingClock.pause(milliseconds: 20)
                    }
                }
                guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == showcaseID else { return }
                adapter.focusPane(chatPaneID, refreshAttention: false)

                if let browserURL = splashBrowserURL {
                    let tabID = createdBrowserSurface.flatMap { adapter.findBrowserTabID(forSurface: $0) }
                        ?? adapter.findAnyBrowserTab(inWorkspace: showcaseID)?.tabID
                    if let tabID {
                        adapter.loadBrowserURL(browserURL, inTabID: tabID, onlyIfNil: true)
                    }
                }
                logPrep("termSent")
            }

            await chatReplayTask.value
            guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == showcaseID else { return }
            var chatPainted = false
            var termDone = false
            var browserDone = false
            var retriedPtySend = spawnedDirectTermScript
            var retriedBrowserLoad = false
            for iter in 0..<80 {
                guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == showcaseID else { return }
                if !chatPainted {
                    if let painted = await adapter.callAgentChatScript(paintedScript, arguments: [:], inPaneID: chatPaneID, timeoutMs: 200) as? Bool,
                       painted {
                        chatPainted = true
                        logPrep("chatPainted")
                    } else if iter > 0 && iter % 10 == 0 {
                        setPersonalizeBackgroundComposerHidden(false)
                        if let content = adapter.realAppWindow()?.contentView {
                            PageWebView.syncChromiumVisibility(in: content)
                        }
                        _ = await runChatReplayNow(scenario: "webapp-splash", targetPaneID: chatPaneID, maxAttempts: 20)
                    }
                }
                if !termDone {
                    termDone = await ImmersiveDemoContent.tempFileExists(atPath: ImmersiveDemoContent.splashWebappTermDonePath)
                    if termDone {
                        logPrep("termDone")
                    } else if !retriedPtySend && iter == 8, let surf = sentPtySurface {
                        retriedPtySend = true
                        await adapter.sendTerminalText(
                            " exec sh \(ImmersiveDemoContent.splashWebappTermScriptPath)\n",
                            toSurface: surf
                        )
                    }
                }
                if !browserDone {
                    let tabID = createdBrowserSurface.flatMap { adapter.findBrowserTabID(forSurface: $0) }
                        ?? adapter.findAnyBrowserTab(inWorkspace: showcaseID)?.tabID
                    if let tabID, let loadState = adapter.browserLoadState(forTabID: tabID) {
                        if loadState.hasEndedLoad && !loadState.isLoading {
                            browserDone = true
                            logPrep("browserDone")
                        } else if !retriedBrowserLoad && iter == 16, let browserURL = splashBrowserURL {
                            retriedBrowserLoad = true
                            adapter.loadBrowserURL(browserURL, inTabID: tabID, onlyIfNil: false)
                        }
                    }
                }
                if chatPainted && termDone && browserDone {
                    break
                }
                await OnboardingClock.pause(milliseconds: 50)
            }
            if !browserDone { logPrep("browserTimeout") }
            if !termDone { logPrep("termTimeout") }
            if !chatPainted { logPrep("chatTimeout") }
            setPersonalizeBackgroundComposerHidden(false)
            if let content = adapter.realAppWindow()?.contentView {
                PageWebView.syncChromiumVisibility(in: content)
            }
            await OnboardingClock.pause(milliseconds: 40)
            guard !Task.isCancelled, !isClosingForExit else { return }
        }

        splashSetSidebarVisible(true, animated: false)
        await OnboardingClock.pause(milliseconds: 20)
        guard !Task.isCancelled, !isClosingForExit else { return }
        splashPreStaged = true
        logPrep("allReady")
        pendingWarmupWorkspaces = (apiID: apiID, docsID: docsID)
    }

    public func startPostSplashBackgroundWarmup() {
        guard !isClosingForExit, let pending = pendingWarmupWorkspaces else { return }
        pendingWarmupWorkspaces = nil
        schedulePostSplashBackgroundWarmup(apiID: pending.apiID, docsID: pending.docsID)
    }

    func schedulePostSplashBackgroundWarmup(apiID: String?, docsID: String?) {
        beat1PrewarmTask?.cancel()
        beat1PrewarmTask = Task { [weak self] in
            guard let self else { return }
            if let pendingApi = self.apiConfirmTask {
                _ = await pendingApi.value
                self.apiConfirmTask = nil
            }
            if let pendingDocs = self.docsConfirmTask {
                _ = await pendingDocs.value
                self.docsConfirmTask = nil
            }
            guard !Task.isCancelled, !self.isClosingForExit else { return }
            if let apiID {
                await self.adapter.lockWorkspaceDisplayName(id: apiID, name: "checkout-api")
                guard !Task.isCancelled, !self.isClosingForExit else { return }
                await self.prewarmCheckoutApiInBackground(apiID: apiID)
            }
            if let docsID {
                guard !Task.isCancelled, !self.isClosingForExit else { return }
                await self.adapter.lockWorkspaceDisplayName(id: docsID, name: "docs-site")
            }
            guard !Task.isCancelled, !self.isClosingForExit else { return }
            self.adapter.setNewTabPrewarm(count: 1)
            if self.workspaceIDByName["beat1-cached"] == nil {
                let beat1Started = self.startQuietOptimisticWorkspace(
                    name: "New Workspace",
                    storeKey: "beat1-cached",
                    withAgentChat: false,
                    opensNewTabPage: true,
                    belowWorkspaceID: nil,
                    hidePendingRow: true
                )
                _ = await beat1Started.confirmTask.value
            }
        }
    }

    func prewarmCheckoutApiInBackground(apiID: String) async {
        await ImmersiveDemoContent.writeTempText(
            ImmersiveDemoContent.checkoutApiTermScriptBody,
            toPath: ImmersiveDemoContent.checkoutApiTermScriptPath
        )
        adapter.prewarmChatView(forWorkspaceID: apiID)
    }

    public func splashSetSidebarVisible(_ visible: Bool, animated: Bool) {
        adapter.setSidebarVisible(visible, animated: animated)
    }

    public func runRealNewWorkspaceAndBeat1(
        onCommandN: @escaping @MainActor () -> Void,
        onKeystroke: @escaping @MainActor () -> Void,
        onReturn: @escaping @MainActor () -> Void,
        onCompleted: (@MainActor () -> Void)?
    ) async {
        stopCursorDemo()
        shortcutTask?.cancel()
        shortcutTask = nil
        urlWatchTask?.cancel()
        urlWatchTask = nil
        guard !Task.isCancelled, !isClosingForExit else { return }
        guard await waitForAppAndDaemon(maxAttempts: 250, intervalMs: 40) else { return }
        setPersonalizeBackgroundComposerHidden(false)
        await applyTourDemoSettings()
        guard !Task.isCancelled, !isClosingForExit else { return }
        ensureSidebarVisible()

        let beat1Start = CFAbsoluteTimeGetCurrent()
        var beat1Trace: [String] = []
        let logBeat1: (String) -> Void = { label in
            let ms = Int(round((CFAbsoluteTimeGetCurrent() - beat1Start) * 1000))
            beat1Trace.append("\(label)=\(ms)ms")
            let line = beat1Trace.joined(separator: " ") + "\n"
            Task {
                await ImmersiveDemoContent.writeTempText(line, toPath: "/tmp/cmux-onboarding-beat1.log")
            }
        }
        onCommandN()
        logBeat1("cmdN")

        let oldWebapp = workspaceIDByName.removeValue(forKey: "webapp")
        if workspaceIDByName["beat1-cached"] == nil, let prewarm = beat1PrewarmTask {
            await prewarm.value
        }
        let webappID: String
        if let cachedID = workspaceIDByName.removeValue(forKey: "beat1-cached"),
           adapter.workspaceExists(cachedID) {
            workspaceIDByName["webapp"] = cachedID
            webappID = cachedID
            logBeat1("wsCacheHit")
        } else {
            guard let createdID = await ensureDemoWorkspace(
                name: "New Workspace",
                storeKey: "webapp",
                withAgentChat: false,
                opensNewTabPage: true,
                lockNameImmediately: false
            ) else {
                logBeat1("wsNil")
                return
            }
            webappID = createdID
            await waitForDedicatedWindowIfNeeded()
            logBeat1("wsCreated")
        }
        guard !Task.isCancelled, !isClosingForExit else { return }

        applyTourSidebarFilter()
        let mountedWebapp = await selectWorkspaceAndWait(webappID)
        guard mountedWebapp, !Task.isCancelled, !isClosingForExit else { return }
        logBeat1("selected")

        if let paneID = adapter.focusedOrFirstPaneID(), !adapter.isCurrentTabNewTabPage(inPaneID: paneID) {
            adapter.ensureCleanNewTabComposer(inPaneID: paneID)
        }
        if let oldWebapp {
            Task { [weak self] in
                guard let self else { return }
                await self.adapter.closeWorkspaces([oldWebapp])
                if !self.adapter.workspaceExists(oldWebapp) {
                    self.createdWorkspaceIDs.removeAll { $0 == oldWebapp }
                }
            }
        }

        await OnboardingClock.pause(milliseconds: 700)
        guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == webappID else { return }
        logBeat1("composerPauseDone")

        let prompt = "Add dark mode support across the dashboard and verify contrast in the live browser."
        let findFieldJS = """
        const findVisibleField = () => {
          for (const sel of ['.nt-field.acpmux-md-field', '.nt-field', '.acpmux-newtab-field.acpmux-md-field', '.acpmux-composer-box .acpmux-md-field', '.acpmux-md-field']) {
            for (const el of document.querySelectorAll(sel)) {
              if (el.offsetWidth > 20 && el.offsetHeight > 10) return el;
            }
          }
          return null;
        };
        """
        let startTypeScript = """
        delete document.documentElement.dataset.onboardingLosingComposer;
        delete document.documentElement.dataset.onboardingPrestage;
        delete document.documentElement.dataset.onboardingSplashScale;
        document.documentElement.dataset.onboardingCuTyping = 'true';
        \(findFieldJS)
        const field = findVisibleField();
        if (!field) return '';
        if (window.__cmuxOnbTypeRaf) {
          cancelAnimationFrame(window.__cmuxOnbTypeRaf);
          window.__cmuxOnbTypeRaf = 0;
        }
        const old = document.getElementById('cmux-onb-nt-typer');
        if (old) old.remove();
        if (document.activeElement && typeof document.activeElement.blur === 'function') {
          document.activeElement.blur();
        }

        const ph = field.querySelector('.acpmux-md-placeholder');
        const refStyle = getComputedStyle(ph || field);
        const fieldStyle = getComputedStyle(field);
        if (fieldStyle.position === 'static') field.style.position = 'relative';

        for (const child of Array.from(field.children)) {
          if (child.id !== 'cmux-onb-nt-typer') {
            child.dataset.cmuxOnbPrevVis = child.style.visibility || '';
            child.style.visibility = 'hidden';
          }
        }

        let styleEl = document.getElementById('cmux-onb-nt-style');
        if (!styleEl) {
          styleEl = document.createElement('style');
          styleEl.id = 'cmux-onb-nt-style';
          styleEl.textContent = `
            @keyframes cmuxOnbCaretBlink { 0%,49%{opacity:1} 50%,100%{opacity:0.15} }
            #cmux-onb-nt-typer {
              position: absolute;
              top: 0; left: 0; right: 0;
              margin: 0;
              white-space: pre-wrap;
              word-break: break-word;
              pointer-events: none;
              z-index: 5;
            }
            .cmux-onb-nt-caret {
              display: inline-block;
              width: 1.5px;
              height: 1.15em;
              margin-left: 1px;
              vertical-align: -0.18em;
              background: rgba(240, 244, 255, 0.92);
              animation: cmuxOnbCaretBlink 0.9s infinite;
            }
            html[data-onboarding-cu-typing="true"] .nt-popover {
              display: none !important;
            }
          `;
          document.head.appendChild(styleEl);
        }

        const typer = document.createElement('div');
        typer.id = 'cmux-onb-nt-typer';
        typer.style.fontFamily = refStyle.fontFamily;
        typer.style.fontSize = refStyle.fontSize;
        typer.style.fontWeight = refStyle.fontWeight;
        typer.style.lineHeight = refStyle.lineHeight;
        typer.style.letterSpacing = refStyle.letterSpacing;
        typer.style.color = fieldStyle.color || 'rgba(240, 244, 255, 0.94)';
        typer.style.paddingTop = ph ? getComputedStyle(ph).top : fieldStyle.paddingTop;
        typer.style.paddingLeft = ph ? getComputedStyle(ph).left : fieldStyle.paddingLeft;
        typer.style.paddingRight = fieldStyle.paddingRight;

        const textNode = document.createTextNode('');
        const caret = document.createElement('span');
        caret.className = 'cmux-onb-nt-caret';
        typer.appendChild(textNode);
        typer.appendChild(caret);
        field.appendChild(typer);

        const offsets = [];
        let accMs = 0;
        const rhythm = [19, 24, 18, 26, 21, 19, 25, 22, 18, 24];
        for (let i = 0; i < text.length; i++) {
          offsets.push(accMs);
          accMs += text[i] === ' ' ? 34 : rhythm[i % rhythm.length];
        }

        window.__cmuxOnbTypingDone = false;
        window.__cmuxOnbTypedLen = 0;
        const startMs = performance.now();
        let lastCount = -1;
        const frame = (now) => {
          const elapsed = Math.max(0, now - startMs);
          let count = 0;
          while (count < offsets.length && elapsed >= offsets[count]) count++;
          if (count !== lastCount) {
            lastCount = count;
            textNode.nodeValue = text.slice(0, count);
            window.__cmuxOnbTypedLen = count;
            const hNeeded = typer.scrollHeight;
            if (hNeeded > field.clientHeight) {
              field.style.minHeight = hNeeded + 'px';
            }
          }
          if (count >= text.length) {
            window.__cmuxOnbTypingDone = true;
            window.__cmuxOnbTypeRaf = 0;
            return;
          }
          window.__cmuxOnbTypeRaf = requestAnimationFrame(frame);
        };
        window.__cmuxOnbTypeRaf = requestAnimationFrame(frame);
        return 'started:' + (field.className || '');
        """
        var startedClass = ""
        for _ in 0..<200 {
            guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == webappID else { return }
            if let res = await adapter.callAgentChatScript(startTypeScript, arguments: ["text": prompt], inPaneID: nil, timeoutMs: 350) as? String,
               !res.isEmpty {
                startedClass = res
                break
            }
            await OnboardingClock.pause(milliseconds: 16)
        }
        guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == webappID else { return }
        logBeat1(startedClass.isEmpty ? "composerTimeout" : "start(\(startedClass))")

        if !startedClass.isEmpty {
            let sfxTask = Task {
                for _ in 0..<80 {
                    guard !Task.isCancelled else { break }
                    onKeystroke()
                    await OnboardingClock.pause(milliseconds: 84)
                }
            }
            defer { sfxTask.cancel() }
            let pollScript = "return window.__cmuxOnbTypingDone === true ? (window.__cmuxOnbTypedLen || 0) : -1;"
            var typedLen = -1
            for _ in 0..<90 {
                guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == webappID else {
                    return
                }
                if let n = await adapter.callAgentChatScript(pollScript, arguments: [:], inPaneID: nil, timeoutMs: 250) as? NSNumber,
                   n.intValue >= 0 {
                    typedLen = n.intValue
                    break
                }
                await OnboardingClock.pause(milliseconds: 35)
            }
            sfxTask.cancel()
            guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == webappID else { return }
            logBeat1("typedDone(len=\(typedLen))")

            await OnboardingClock.pause(milliseconds: 140)
            guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == webappID else { return }

            onReturn()
            let clearScript = """
            delete document.documentElement.dataset.onboardingCuTyping;
            if (window.__cmuxOnbTypeRaf) { cancelAnimationFrame(window.__cmuxOnbTypeRaf); window.__cmuxOnbTypeRaf = 0; }
            const typer = document.getElementById('cmux-onb-nt-typer');
            if (typer) {
              const parent = typer.parentElement;
              typer.remove();
              if (parent) {
                parent.style.minHeight = '';
                for (const child of Array.from(parent.children)) {
                  if ('cmuxOnbPrevVis' in child.dataset) {
                    child.style.visibility = child.dataset.cmuxOnbPrevVis || '';
                    delete child.dataset.cmuxOnbPrevVis;
                  }
                }
              }
            }
            \(findFieldJS)
            const field = findVisibleField();
            field?.acpmuxMarkdownField?.reset('');
            return true;
            """
            await runComposerScript(clearScript, args: [:])
        }

        await adapter.lockWorkspaceDisplayName(id: webappID, name: "dark-mode")
        guard !Task.isCancelled, !isClosingForExit, adapter.mountedWorkspaceID() == webappID else { return }
        logBeat1("renamedDarkMode")
        adapter.promoteCurrentNewTabToChat()
        if !adapter.hasActiveAgentChatView(),
           let paneID = adapter.focusedOrFirstPaneID() {
            adapter.openAgentChatReplacingBlankNewTab(inPaneID: paneID)
        }
        splashPreStaged = true
        didSplitBrowserForTour = false
        didSplitTerminalForTour = false
        beat1ReplayStartedDuringZoom = false
        let replayed = await runChatReplayNow(scenario: "webapp")
        if replayed, let onCompleted, !Task.isCancelled, !isClosingForExit {
            if await waitForBeat1ReplayDone(), !Task.isCancelled, !isClosingForExit {
                onCompleted()
            }
        }
    }

    public func scrubSplashToBeat1(phase: Int) {
        if phase <= 0 {
            let wasInBeat1 = scrubDesiredPhase > 0 || scrubBeat1Prepared
            scrubDesiredPhase = phase
            scrubTask?.cancel()
            scrubTask = nil
            scrubBeat1Prepared = false
            if wasInBeat1,
               !isClosingForExit,
               let showcaseID = workspaceIDByName["webapp-bg"],
               adapter.workspaceExists(showcaseID),
               adapter.activeWorkspaceID() != showcaseID {
                Task { [weak self] in
                    guard let self, !self.isClosingForExit else { return }
                    _ = await self.selectWorkspaceAndWait(showcaseID)
                }
            }
            return
        }
        guard !isClosingForExit else { return }

        scrubDesiredPhase = phase
        if scrubBeat1Prepared {
            applyScrubBeat1PhaseNow(phase)
            return
        }

        guard scrubTask == nil else { return }
        scrubTask = Task { [weak self] in
            guard let self else { return }
            defer { self.scrubTask = nil }
            guard !self.isClosingForExit, self.adapter.isAppAndDaemonReady() else { return }
            await self.applyTourDemoSettings()
            guard !Task.isCancelled, !self.isClosingForExit, self.scrubDesiredPhase > 0 else { return }
            self.ensureSidebarVisible()
            if let webappID = await self.ensureDemoWorkspace(name: "webapp", withAgentChat: true) {
                self.applyTourSidebarFilter()
                guard await self.selectWorkspaceAndWait(webappID) else { return }
            }
            guard !Task.isCancelled, !self.isClosingForExit, self.scrubDesiredPhase > 0 else { return }
            _ = await self.runChatReplayNow(scenario: "webapp-scrub")
            guard !Task.isCancelled, !self.isClosingForExit, self.scrubDesiredPhase > 0 else { return }
            self.scrubBeat1Prepared = true
            self.applyScrubBeat1PhaseNow(self.scrubDesiredPhase)
        }
    }

    private func applyScrubBeat1PhaseNow(_ phase: Int) {
        guard !isClosingForExit else { return }
        let ms: Int = switch phase {
        case ...0: -1
        case 1: 120
        case 2: 680
        case 3: 1180
        default: 1700
        }
        let script = "return Boolean(window.__cmuxOnbScrubBeat1 && window.__cmuxOnbScrubBeat1(\(ms)));"
        Task { [weak self] in
            guard let self, !self.isClosingForExit, self.isTrackedDemoWorkspace(self.adapter.mountedWorkspaceID()) else { return }
            _ = await self.adapter.callAgentChatScript(script, arguments: [:], inPaneID: nil, timeoutMs: 400)
        }
    }
}
