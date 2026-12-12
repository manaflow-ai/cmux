import AppKit
import CmuxCore
import CmuxSettings
import CmuxTerminalCore
import CmuxTestSupport
import CmuxWorkspaces
import Foundation

/// Owns terminal-link policy and routes the resulting action through whichever
/// panel container currently owns the source terminal.
///
/// Only a click in a terminal known to run on this Mac opens a local file; see
/// ``RemoteLinkOpenPolicy/allowsLocalFile(_:localContent:remoteInitiated:)``.
///
/// Local files that leave cmux go through the shared ``FileOpening`` seam
/// (`PreferredEditorService`), the single decision point for "open this file
/// for the user": the preferred editor when configured, the system default
/// otherwise. Non-file URLs go through `externalOpen` (the system browser).
///
/// Opens that leave cmux (Finder, an editor, another app) run through
/// `deferOperation`. Ghostty calls the open-URL action while it holds the
/// surface lock, and a Finder reveal spins a nested event loop: running it
/// inside the callback lets queued main-actor work call back into Ghostty and
/// wait on that lock forever.
@MainActor
struct TerminalLinkOpenCoordinator {
    private let defaults: UserDefaults
    private let externalNavigationHandler: BrowserExternalNavigationHandler
    private let containerResolver: @MainActor (UUID?, UUID?) -> (any TerminalLinkOpenContainer)?
    private let externalOpen: @MainActor @Sendable (URL) -> Bool
    private let fileOpen: any FileOpening
    private let recordsDiagnostics: Bool
    private let deferOperation: @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void
    private let defersOutsideOpens: Bool

    /// Creates a coordinator using the supplied routing collaborators.
    ///
    /// The production preferred-editor service is created at the point of
    /// opening so it always reads the current editor setting.
    ///
    /// - Parameter reportsOutsideOpenResult: Opens outside cmux run inline so
    ///   ``open(_:)`` returns whether they succeeded. Only for callers that are
    ///   not inside a Ghostty callback and must report a real result.
    init(
        defaults: UserDefaults = .standard,
        containerResolver: (@MainActor (UUID?, UUID?) -> (any TerminalLinkOpenContainer)?)? = nil,
        externalOpen: @escaping @MainActor @Sendable (URL) -> Bool = { NSWorkspace.shared.open($0) },
        fileOpen: (any FileOpening)? = nil,
        recordsDiagnostics: Bool = true,
        reportsOutsideOpenResult: Bool = false,
        deferOperation: @escaping @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void = { operation in
            Task { @MainActor in operation() }
        }
    ) {
        let fileOpen = fileOpen ?? PreferredEditorService(defaults: defaults)
        let outsideOpen: @MainActor @Sendable (URL) -> Bool
        if reportsOutsideOpenResult {
            outsideOpen = externalOpen
            self.fileOpen = fileOpen
        } else {
            outsideOpen = { url in
                deferOperation {
                    if !externalOpen(url) { NSSound.beep() }
                }
                return true
            }
            self.fileOpen = DeferredFileOpening(base: fileOpen, deferOperation: deferOperation)
        }
        self.defaults = defaults
        self.recordsDiagnostics = recordsDiagnostics
        self.externalNavigationHandler = BrowserExternalNavigationHandler(
            defaults: defaults,
            openURL: outsideOpen
        )
        self.containerResolver = containerResolver ?? Self.resolveContainer
        self.externalOpen = outsideOpen
        self.deferOperation = deferOperation
        self.defersOutsideOpens = !reportsOutsideOpenResult
    }

    /// Opens a terminal link according to the source terminal and URL policy.
    @discardableResult
    func open(_ request: TerminalLinkOpenRequest) -> Bool {
        log("link.openURL raw=\(request.rawValue)")

        // Remote guests do not provide a user gesture. Stop before any file,
        // browser, or external routing branch so a future branch cannot
        // accidentally turn an automatic request into a local open. Returning
        // false lets the guest print the URL for an explicit user click.
        guard !request.isRemoteInitiated else {
            log("link.openURL refused remote-initiated request before routing")
            return false
        }

        let trimmed = request.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let container = containerResolver(request.sourceWorkspaceId, request.sourcePanelId)
        if !request.isLocalExport, let sourcePanelId = request.sourcePanelId, let container,
           container.terminalLinkIsRemoteTerminal(sourcePanelId),
           RemoteTerminalPathResolver().isFileReference(trimmed),
           container.deferRemoteTerminalFileLinkOpen(sourcePanelId: sourcePanelId, rawValue: trimmed) {
            // A managed SSH path must never resolve to an unrelated file on this Mac.
            return true
        }
        var normalizedOpenURLString = request.rawValue
        let isExplicitLocalFileURL = isExplicitFileURL(trimmed)

        let canResolveLocalFilePath: Bool
        if let sourcePanelId = request.sourcePanelId, let container {
            canResolveLocalFilePath = !container.terminalLinkIsRemoteTerminal(sourcePanelId)
        } else {
            canResolveLocalFilePath = false
        }
        if !trimmed.isEmpty,
           canResolveLocalFilePath, !request.isRemoteInitiated,
           let reference = TerminalPathResolver().resolveOpenURLFileReference(
               trimmed,
               cwd: resolvedWorkingDirectory(request: request, container: container)
           ) {
            // A Markdown file opens in the Markdown viewer even when printed
            // with a line (`notes.md:12`); the viewer has no line to go to.
            let opensInMarkdownViewer = FileRouteSettingsStore(defaults: defaults)
                .shouldRouteMarkdown(path: reference.path)
            if let line = reference.line, !isExplicitLocalFileURL, !opensInMarkdownViewer {
                log(
                    "link.openURL resolvedAsFileLocation=\(reference.path):\(line)" +
                    (reference.column.map { ":\($0)" } ?? "")
                )
                let editor = PreferredEditorService(defaults: defaults)
                let fileURL = URL(fileURLWithPath: reference.path)
                let column = reference.column
                performOutsideOpen {
                    editor.open(fileURL, line: line, column: column)
                }
                return true
            }

            if reference.line == nil, TerminalFolderOpener.isFolder(reference.path) {
                log("link.openURL resolvedAsFolder=\(reference.path)")
                let path = reference.path
                performOutsideOpen { TerminalFolderOpener.open(path) }
                return true
            }

            if reference.line == nil || opensInMarkdownViewer,
               CommandClickFileOpenRouter.shouldRouteInCmux(
                   path: reference.path,
                   defaults: defaults
               ) {
                let fileURL = URL(fileURLWithPath: reference.path)
                log("link.openURL resolvedAsFilePath=\(reference.path)")
                return routeLocalFile(
                    fileURL,
                    request: request,
                    container: container,
                    unavailableReason: "file route unavailable"
                )
            }
            if !isExplicitLocalFileURL {
                normalizedOpenURLString = reference.path
            }
        }

        guard let target = resolveTerminalOpenURLTarget(normalizedOpenURLString) else {
            log("link.openURL resolve failed")
            return false
        }
        guard RemoteLinkOpenPolicy().allowsLocalFile(
            target.url,
            localContent: canResolveLocalFilePath || request.isLocalExport,
            remoteInitiated: request.isRemoteInitiated
        ) else {
            log("link.openURL refused local file from remote or unplaced terminal url=\(target.url)")
            return false
        }

        // A plain local path that named no file above (cwd, git root) opens
        // nothing: no editor launched on a missing file. An explicit
        // `file://` URL keeps its URL-handler route (`file:///a.swift:42`).
        if target.url.isFileURL, !isExplicitLocalFileURL, canResolveLocalFilePath,
           !FileManager.default.fileExists(atPath: target.url.path) {
            log("link.openURL no such file path=\(target.url.path)")
            return false
        }

        #if DEBUG
        if UITestCaptureSink().appendLineIfConfigured(
            envKey: "CMUX_UI_TEST_CAPTURE_OPEN_URL_PATH",
            line: target.url.absoluteString
        ) {
            return true
        }
        #endif

        if TerminalOpenURLFileRoutingPolicy().shouldAttemptCmuxFileRouting(
            rawOpenURLValue: trimmed,
            target: target
        ), CommandClickFileOpenRouter.shouldRouteInCmux(
            path: target.url.path,
            defaults: defaults
        ) {
            return routeLocalFile(
                target.url,
                request: request,
                container: container,
                unavailableReason: "file container unavailable"
            )
        }

        let cloudURL = request.sourcePanelId.flatMap {
            container?.cloudTerminalLinkTarget(url: target.url, sourcePanelId: $0)?.url
        }
        let destinations = RemoteLinkOpenPolicy().destinations(
            for: target.url,
            machineRoute: cloudURL,
            remoteInitiated: request.isRemoteInitiated
        )
        guard let browserURL = destinations.browserURL else {
            // Returning false lets a remote requester print the URL instead.
            log("link.openURL refused remote-initiated non-public url=\(target.url)")
            return false
        }
        switch request.destination {
        case .systemBrowser:
            return openExternally(destinations.externalURL, reason: "requested system browser")
        case .cmuxBrowser:
            break
        case .followsSetting:
            guard BrowserLinkOpenSettings.openTerminalLinksInCmuxBrowser(defaults: defaults) else {
                return openExternally(destinations.externalURL, reason: "cmux browser disabled")
            }
        }
        switch target {
        case .external:
            return openExternally(destinations.externalURL, reason: "external target")
        case .embeddedBrowser:
            return openEmbeddedBrowserURL(
                browserURL,
                externalURL: destinations.externalURL,
                request: request,
                container: container
            )
        }
    }

    private func routeLocalFile(
        _ fileURL: URL,
        request: TerminalLinkOpenRequest,
        container: (any TerminalLinkOpenContainer)?,
        unavailableReason: String
    ) -> Bool {
        guard let sourcePanelId = request.sourcePanelId,
              let container,
              !container.terminalLinkIsRemoteTerminal(sourcePanelId) else {
            return openExternally(fileURL, reason: unavailableReason)
        }

        if let browserURL = TerminalHTMLFileBrowserAction(defaults: defaults)
            .browserURL(for: fileURL) {
            return deferHTMLFileOpen(
                fileURL,
                browserURL: browserURL,
                request: request,
                sourcePanelId: sourcePanelId,
                container: container
            )
        }

        guard container.deferTerminalFileLinkOpen(
            sourcePanelId: sourcePanelId,
            filePath: fileURL.path,
            fallback: { [self] in _ = openExternally(fileURL, reason: "cmux file route fallback") }
        ) else {
            return openExternally(fileURL, reason: unavailableReason)
        }
        return true
    }

    private func deferHTMLFileOpen(
        _ fileURL: URL,
        browserURL: URL,
        request: TerminalLinkOpenRequest,
        sourcePanelId: UUID,
        container: any TerminalLinkOpenContainer
    ) -> Bool {
        log(
            "link.openURL target=localHTML url=\(browserURL) " +
            "container=\(container.terminalLinkContainerDebugName) surfaceId=\(sourcePanelId)"
        )

        deferOperation { [self] in
            let currentContainer = self.containerResolver(
                request.sourceWorkspaceId,
                sourcePanelId
            )
            let externalFallback: @MainActor @Sendable () -> Void = { [self] in
                _ = self.openExternally(fileURL, reason: "html route fallback")
            }

            guard let currentContainer,
                  !currentContainer.terminalLinkIsRemoteTerminal(sourcePanelId),
                  CommandClickFileOpenRouter.shouldRouteInCmux(
                      path: fileURL.path,
                      defaults: self.defaults
                  ) else {
                externalFallback()
                return
            }

            if TerminalHTMLFileBrowserAction(defaults: self.defaults).open(
                fileURL: fileURL,
                sourcePanelId: sourcePanelId,
                container: currentContainer
            ) {
                return
            }

            self.log(
                "link.openURL local HTML browser open failed, using file fallback " +
                "surfaceId=\(sourcePanelId) url=\(browserURL)"
            )
            if currentContainer.deferTerminalFileLinkOpen(
                sourcePanelId: sourcePanelId,
                filePath: fileURL.path,
                fallback: externalFallback
            ) {
                return
            }
            externalFallback()
        }
        return true
    }

    /// Opens `url` in the cmux browser, falling back to `externalURL` in the
    /// system browser. A nil `externalURL` means the link must stay in cmux.
    private func openEmbeddedBrowserURL(
        _ url: URL,
        externalURL: URL?,
        request: TerminalLinkOpenRequest,
        container: (any TerminalLinkOpenContainer)?
    ) -> Bool {
        let externalPatternResult: BrowserExternalNavigationHandler.OpenResult = externalURL == nil
            ? .notConfigured
            : externalNavigationHandler.openConfiguredExternallyResult(url)
        switch externalPatternResult {
        case .opened:
            log(
                "link.openURL opening externally reason=external pattern " +
                "opened=1 url=\(url)"
            )
            return true
        case .failed:
            log(
                "link.openURL opening externally reason=external pattern " +
                "opened=0 url=\(url)"
            )
            return false
        case .notConfigured:
            break
        }
        guard let host = BrowserInsecureHTTPSettings.normalizeHost(url.host ?? "") else {
            return openExternally(externalURL, reason: "invalid host")
        }
        guard BrowserLinkOpenSettings.hostMatchesWhitelist(host, defaults: defaults) else {
            return openExternally(externalURL, reason: "host whitelist miss")
        }
        guard BrowserAvailabilitySettings.isEnabled(defaults: defaults),
              let sourcePanelId = request.sourcePanelId,
              let container else {
            return openExternally(externalURL, reason: "source container unavailable")
        }

        log(
            "link.openURL target=embedded host=\(host) url=\(url) " +
            "container=\(container.terminalLinkContainerDebugName) surfaceId=\(sourcePanelId)"
        )

        if !request.focus {
            return container.openTerminalBrowserLink(url: url, sourcePanelId: sourcePanelId, focus: false)
        }
        deferOperation { [self] in
            let currentContainer = self.containerResolver(request.sourceWorkspaceId, sourcePanelId)
            let openedInBrowser = BrowserAvailabilitySettings.isEnabled(defaults: self.defaults)
                && currentContainer?.openTerminalBrowserLink(url: url, sourcePanelId: sourcePanelId) == true
            if openedInBrowser { return }
            self.log("link.openURL embedded open failed, opening externally host=\(host) surfaceId=\(sourcePanelId) url=\(url)")
            if !self.openExternally(externalURL, reason: "embedded open failed") { NSSound.beep() }
        }
        return true
    }

    private func resolvedWorkingDirectory(
        request: TerminalLinkOpenRequest,
        container: (any TerminalLinkOpenContainer)?
    ) -> String? {
        if let reported = request.workingDirectory?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !reported.isEmpty {
            return reported
        }
        guard let sourcePanelId = request.sourcePanelId else { return nil }
        return container?.terminalLinkWorkingDirectory(for: sourcePanelId)
    }

    private func openExternally(_ url: URL?, reason: String) -> Bool {
        guard let url else {
            log("link.openURL refused external open of remote-initiated url reason=\(reason)")
            return false
        }
        if url.isFileURL {
            log("link.openURL opening file via preferred-editor seam reason=\(reason) url=\(url)")
            fileOpen.open(url)
            return true
        }
        log("link.openURL opening externally reason=\(reason) url=\(url)")
        return externalOpen(url)
    }

    private func performOutsideOpen(_ operation: @escaping @MainActor @Sendable () -> Void) {
        if defersOutsideOpens {
            deferOperation(operation)
        } else {
            operation()
        }
    }

    /// Returns whether a raw link is an explicit local `file` URL.
    private func isExplicitFileURL(_ rawValue: String) -> Bool {
        URL(string: rawValue)?.scheme?.caseInsensitiveCompare("file") == .orderedSame
    }

    private static func resolveContainer(
        sourceWorkspaceId: UUID?,
        sourcePanelId: UUID?
    ) -> (any TerminalLinkOpenContainer)? {
        guard let sourcePanelId else { return nil }
        if let dock = DockSplitStore.liveStores.first(where: { $0.containsPanel(sourcePanelId) }) {
            return dock
        }
        guard let app = AppDelegate.shared else { return nil }
        return app.workspaceContainingPanel(
            panelId: sourcePanelId,
            preferredWorkspaceId: sourceWorkspaceId
        )?.workspace
    }

    private func log(_ message: @autoclosure () -> String) {
        #if DEBUG
        if recordsDiagnostics { cmuxDebugLog(message()) }
        #endif
    }
}

private struct DeferredFileOpening: FileOpening {
    let base: any FileOpening
    let deferOperation: @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void

    func open(_ url: URL) {
        deferOperation { base.open(url) }
    }
}
