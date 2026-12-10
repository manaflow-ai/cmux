import Foundation

extension ImmersiveOnboardingHostImpl {
    func resolveAndStartBrowserCursor(
        surface: String,
        startChoreography: Bool,
        onClick: (@MainActor () -> Void)? = nil,
        onCompleted: (@MainActor () -> Void)? = nil
    ) {
        stopCursorDemo()
        cursorTask = Task { [weak self] in
            guard let self else { return }
            var resolvedTabID: String?
            for _ in 0..<25 {
                guard !Task.isCancelled, !self.isClosingForExit else { return }
                if let tabID = self.adapter.findBrowserTabID(forSurface: surface) {
                    resolvedTabID = tabID
                    break
                }
                await OnboardingClock.pause(milliseconds: 100)
            }
            guard !Task.isCancelled, !self.isClosingForExit, let tabID = resolvedTabID else { return }
            self.tourBrowserTabID = tabID
            if startChoreography {
                self.startBrowserCursorChoreography(targetTabID: tabID, onClick: onClick, onCompleted: onCompleted)
            }
        }
    }

    func startBrowserCursorChoreography(
        targetTabID: String,
        onClick: (@MainActor () -> Void)? = nil,
        onCompleted: (@MainActor () -> Void)? = nil
    ) {
        stopCursorDemo()
        cursorTask = Task { [weak self] in
            guard let self else { return }

            await OnboardingClock.pause(milliseconds: 220)
            var themeDarkCenter: (x: Double, y: Double)?
            for _ in 0..<45 {
                guard !Task.isCancelled, !self.isClosingForExit else { return }
                if let pt = await self.queryElementCenter("themeDark", in: targetTabID) {
                    themeDarkCenter = pt
                    break
                }
                await OnboardingClock.pause(milliseconds: 50)
            }
            guard !Task.isCancelled, !self.isClosingForExit, let darkBtn = themeDarkCenter else { return }
            await self.runPageStep("window.__cuReset && window.__cuReset();", in: targetTabID)

            let vp = await self.queryViewportSize(in: targetTabID) ?? (w: 560, h: 360)
            let startPos = (x: max(56, vp.w * 0.40), y: max(64, min(vp.h * 0.42, vp.h - 76)))

            self.sendCursorStep(action: "resume", target: targetTabID, x: startPos.x, y: startPos.y)
            self.sendCursorStep(action: "move", target: targetTabID, x: startPos.x, y: startPos.y)
            await OnboardingClock.pause(milliseconds: 140)
            guard !Task.isCancelled else { return }

            self.sendCursorStep(action: "move", target: targetTabID, x: darkBtn.x, y: darkBtn.y)
            await OnboardingClock.pause(milliseconds: 460)
            guard !Task.isCancelled else { return }

            onClick?()
            self.sendCursorStep(action: "click", target: targetTabID, x: darkBtn.x, y: darkBtn.y)
            await self.runPageStep("window.__cuSelectDark && window.__cuSelectDark();", in: targetTabID)
            await OnboardingClock.pause(milliseconds: 560)
            guard !Task.isCancelled else { return }

            if let tabTokens = await self.queryElementCenter("tabTokens", in: targetTabID) {
                self.sendCursorStep(action: "move", target: targetTabID, x: tabTokens.x, y: tabTokens.y)
                await OnboardingClock.pause(milliseconds: 460)
                guard !Task.isCancelled else { return }

                onClick?()
                self.sendCursorStep(action: "click", target: targetTabID, x: tabTokens.x, y: tabTokens.y)
                await self.runPageStep("window.__cuSelectTab && window.__cuSelectTab('tokens');", in: targetTabID)
                await OnboardingClock.pause(milliseconds: 460)
                guard !Task.isCancelled else { return }
            }

            let scrollAnchor = (x: max(84, vp.w * 0.54), y: max(96, min(vp.h * 0.44, vp.h - 92)))
            self.sendCursorStep(action: "move", target: targetTabID, x: scrollAnchor.x, y: scrollAnchor.y)
            await OnboardingClock.pause(milliseconds: 380)
            guard !Task.isCancelled else { return }

            await self.runPageStep("window.__cuSmoothScroll && window.__cuSmoothScroll(999, 760);", in: targetTabID)
            await OnboardingClock.pause(milliseconds: 840)
            guard !Task.isCancelled else { return }

            if let rowHeader = await self.queryElementCenter("rowHeader", in: targetTabID) {
                let targetPt = (x: rowHeader.x, y: min(rowHeader.y, vp.h - 36))
                self.sendCursorStep(action: "move", target: targetTabID, x: targetPt.x, y: targetPt.y)
                await OnboardingClock.pause(milliseconds: 420)
                guard !Task.isCancelled else { return }

                onClick?()
                self.sendCursorStep(action: "click", target: targetTabID, x: targetPt.x, y: targetPt.y)
                await self.runPageStep("window.__cuExpandHeader && window.__cuExpandHeader();", in: targetTabID)
                await OnboardingClock.pause(milliseconds: 460)
                guard !Task.isCancelled else { return }
            }

            if let rowFocus = await self.queryElementCenter("rowFocus", in: targetTabID) {
                let targetPt = (x: rowFocus.x, y: min(rowFocus.y, vp.h - 36))
                self.sendCursorStep(action: "move", target: targetTabID, x: targetPt.x, y: targetPt.y)
                await OnboardingClock.pause(milliseconds: 230)
                guard !Task.isCancelled else { return }

                onClick?()
                self.sendCursorStep(action: "click", target: targetTabID, x: targetPt.x, y: targetPt.y)
                await self.runPageStep("window.__cuToggleFocus && window.__cuToggleFocus();", in: targetTabID)
                await OnboardingClock.pause(milliseconds: 180)
                guard !Task.isCancelled else { return }
            }

            if let rowMotion = await self.queryElementCenter("rowMotion", in: targetTabID) {
                let targetPt = (x: rowMotion.x, y: min(rowMotion.y, vp.h - 36))
                self.sendCursorStep(action: "move", target: targetTabID, x: targetPt.x, y: targetPt.y)
                await OnboardingClock.pause(milliseconds: 200)
                guard !Task.isCancelled else { return }

                onClick?()
                self.sendCursorStep(action: "click", target: targetTabID, x: targetPt.x, y: targetPt.y)
                await self.runPageStep("window.__cuToggleMotion && window.__cuToggleMotion();", in: targetTabID)
                await OnboardingClock.pause(milliseconds: 250)
                guard !Task.isCancelled else { return }
            }

            if let verify = await self.queryElementCenter("verifyBtn", in: targetTabID) {
                let targetPt = (x: verify.x, y: min(verify.y, vp.h - 24))
                self.sendCursorStep(action: "move", target: targetTabID, x: targetPt.x, y: targetPt.y)
                await OnboardingClock.pause(milliseconds: 440)
                guard !Task.isCancelled else { return }

                onClick?()
                self.sendCursorStep(action: "click", target: targetTabID, x: targetPt.x, y: targetPt.y)
                await self.runPageStep("window.__cuPressVerify && window.__cuPressVerify();", in: targetTabID)
                await OnboardingClock.pause(milliseconds: 320)
                guard !Task.isCancelled else { return }

                let restPt = (x: max(92, targetPt.x - 108), y: max(76, targetPt.y - 46))
                self.sendCursorStep(action: "move", target: targetTabID, x: restPt.x, y: restPt.y)
                await OnboardingClock.pause(milliseconds: 320)
                guard !Task.isCancelled else { return }

                self.adapter.markCursorCompletedAndFadeOut(session: self.cursorSession)
                onCompleted?()
                await OnboardingClock.pause(milliseconds: 1380)
                guard !Task.isCancelled else { return }

                self.sendCursorStep(action: "end", target: targetTabID, x: nil, y: nil)
            }
        }
    }

    private func queryViewportSize(in targetTabID: String) async -> (w: Double, h: Double)? {
        guard let pt = await adapter.evaluateBrowserPoint(
            "({ w: window.innerWidth, h: window.innerHeight })",
            inTabID: targetTabID,
            xKey: "w",
            yKey: "h"
        ), pt.0 > 40, pt.1 > 40 else {
            return nil
        }
        return (pt.0, pt.1)
    }

    private func queryElementCenter(_ elementID: String, in targetTabID: String) async -> (x: Double, y: Double)? {
        let script = """
        (() => {
          const el = document.getElementById('\(elementID)');
          if (!el) return null;
          const r = el.getBoundingClientRect();
          if (r.width <= 0 || r.height <= 0) return null;
          return { x: r.left + r.width / 2, y: r.top + r.height / 2 };
        })()
        """
        guard let pt = await adapter.evaluateBrowserPoint(script, inTabID: targetTabID, xKey: "x", yKey: "y") else {
            return nil
        }
        return (pt.0, pt.1)
    }

    private func runPageStep(_ script: String, in targetTabID: String) async {
        await adapter.runBrowserScript(script, inTabID: targetTabID)
    }

    func stopCursorDemo() {
        cursorTask?.cancel()
        cursorTask = nil
        if let target = tourBrowserTabID {
            sendCursorStep(action: "end", target: target, x: nil, y: nil)
        }
    }

    func sendCursorStep(action: String, target: String, x: Double?, y: Double?) {
        adapter.sendCursorStep(action: action, session: cursorSession, target: target, x: x, y: y)
    }
}
