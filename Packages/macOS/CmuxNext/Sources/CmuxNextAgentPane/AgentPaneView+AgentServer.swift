public import AppKit
public import CmuxNextDesign
import Foundation
import os
public import WebKit

/// Connects `AgentPaneView` directly to the local `AgentServerHost` web UI
/// (`http://127.0.0.1:<port>/?cmuxEmbed=1#token=<desktopBootstrapToken>`) and
/// injects cmux's live `WebTheme` `--cmux-app-*` CSS variables and dark/light
/// mode class into the loaded page.
extension AgentPaneView {
    private static let agentServerLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.agent-server")

    /// Builds a script that injects cmux's live `WebTheme` `--cmux-app-*` CSS
    /// custom properties and synchronizes the document's `dark`/`light` class.
    public static func agentServerThemeScript(for tokens: ThemeTokens, surface: SurfaceKind = .agentPane) -> String {
        let webTheme = AgentPaneTheme.webTheme(tokens, surface: surface)
        let mode = tokens.isDark ? "dark" : "light"
        let isDarkLiteral = tokens.isDark ? "true" : "false"
        return """
        (function() {
          \(webTheme.applyScript)
          var root = document.documentElement;
          if (!root) return;
          root.classList.toggle('dark', \(isDarkLiteral));
          root.classList.toggle('light', !\(isDarkLiteral));
          root.dataset.cmuxTheme = '\(mode)';
          root.style.colorScheme = '\(mode)';
        })();
        """
    }

    /// Installs the initial document-start theme script and loads the local
    /// `AgentServerHost` trajectory-only chat pane directly in `webView`.
    public func connectToAgentServer(_ host: AgentServerHost = .shared) {
        agentServerConnectTask?.cancel()
        pairIPhoneHost = host
        agentServerModeActive = true

        if !agentServerThemeScriptInstalled {
            let tokens = themeTokens
            let bootstrapTheme = Self.agentServerThemeScript(for: tokens, surface: surfaceKind)
            webView.configuration.userContentController.addUserScript(
                WKUserScript(
                    source: bootstrapTheme,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true,
                    in: .page
                )
            )
            agentServerThemeScriptInstalled = true
        }

        agentServerConnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await host.ensureRunning()
                try Task.checkCancellation()
                let seedCwd = await self.model.seed?.peek()?.cwd
                let cwd = seedCwd ?? self.model.chosenFolder ?? self.model.pickedFolder ?? self.model.workspaceRoots?().first
                let threadId = self.model.sessionId
                guard !self.model.pageClosed, let url = host.embedURL(cwd: cwd, threadId: threadId) else { return }
                Self.agentServerLogger.info("loading agent-server trajectory pane at 127.0.0.1:\(url.port ?? 0)")
                self.webView.load(URLRequest(url: url))
            } catch is CancellationError {
                return
            } catch {
                Self.agentServerLogger.error("unable to connect AgentPaneView to agent-server: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Re-applies cmux's live `WebTheme` variables and dark/light class to an
    /// already-loaded `agent-server` document.
    public func applyAgentServerTheme() {
        let script = Self.agentServerThemeScript(for: themeTokens, surface: surfaceKind)
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    /// Creates a clean neutral toolbar/header button that opens the Pair iPhone QR popover.
    public func makePairIPhoneButton(host: AgentServerHost = .shared) -> NSButton {
        pairIPhoneHost = host
        let button = NSButton()
        button.title = "Pair iPhone"
        if let symbol = NSImage(systemSymbolName: "qrcode", accessibilityDescription: "Pair iPhone") {
            button.image = symbol
            button.imagePosition = .imageLeading
        }
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.target = self
        button.action = #selector(presentPairIPhonePopover(_:))
        return button
    }

    @objc public func presentPairIPhonePopover(_ sender: Any?) {
        let anchor = (sender as? NSView) ?? self
        PairIPhonePopover.present(relativeTo: anchor, host: pairIPhoneHost)
    }
}
