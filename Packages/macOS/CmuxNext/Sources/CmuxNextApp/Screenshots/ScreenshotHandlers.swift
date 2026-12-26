import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextApps
import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextScreenshots
import Foundation

/// `window.screenshot`, `pane.screenshot` and `tab.screenshot`: a PNG of one
/// of this app's windows, a pane, or a tab's content, for agents that cannot
/// see the screen (`cmux window screenshot [--target win_…] [--out PATH|-]`,
/// the same verbs over MCP, the palette and the Copy menus).
///
/// The image is the app's own window as on screen (``AppWindowImage``): no
/// Screen Recording grant, no focus or selection change, no activation, and
/// it works for a background or covered window. A pane or tab is cropped from
/// its window. A browser tab that no window shows (another workspace, a tab
/// behind the selected one) is rendered by its page engine in the background
/// instead. A capture that cannot give pixels fails with
/// `screenshot.unavailable` and the reason, never a blank image.
///
/// The run's `result` holds `path` (or `png_base64` for `out: "-"` when the
/// PNG fits one answer), `width` and `height` (pixels), `scale` (pixels per
/// point) and `method` (`window` or `page`). A person's run (palette, menu)
/// also copies the image.
///
/// An agent's or a script's run (anything the control socket carries, whatever
/// origin it claims) gets the window with every browser page area, chat, Home
/// view and app page not known to be safe masked in gray
/// (``AppWindowImage/maskedCapture(_:)``, ``ScreenshotMask``), and `masked`,
/// how many areas the image covers, with `masked_areas`, what the grey areas in
/// the image are (`home`, `chat`, `browser`, ...: ``ScreenshotMask/areaName(_:)``),
/// so an agent never reads a privacy mask as a blank pane, and `masked_app_panes`, each app pane
/// left grey with why (``AppPaneCapture``: only a local development app its caller opened shows). Page pixels reach automation
/// only through the browser host's guarded capture (`cmux browser page
/// screenshot`), so a browser tab no window shows is refused to it.
enum ScreenshotHandlers {
    /// The capture gave no image; the message says why.
    static let unavailableCode = "screenshot.unavailable"
    /// The PNG could not be written where `out` names.
    static let writeFailedCode = "screenshot.write_failed"

    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        registry.bind("window.screenshot", run: { invocation in
            let output = try ScreenshotOutput(invocation)
            guard let window = try context.window(invocation).window else { throw ActionFailure(message: ScreenshotStrings.notOnScreen) }
            start(output: output, invocation: invocation, context: context) {
                try await shown(window, crop: nil, for: invocation, services: context.services)
            }
        })
        registry.bind("pane.screenshot", run: { invocation in
            let output = try ScreenshotOutput(invocation)
            // The scope refuses a target that names nothing or no window shows.
            guard let pane = context.scope(invocation).pane else {
                if invocation.target == nil { throw ActionFailure(message: MiscHandlerStrings.noPane) }
                return
            }
            guard let window = pane.view.window, pane.isVisible, !pane.view.isHiddenOrHasHiddenAncestor else {
                throw ActionFailure(message: ScreenshotStrings.paneNotShown)
            }
            let view = pane.view
            start(output: output, invocation: invocation, context: context) {
                try await shown(window, crop: view, for: invocation, services: context.services)
            }
        })
        registry.bind("tab.screenshot", run: { invocation in
            let output = try ScreenshotOutput(invocation)
            let (tab, controller) = try resolveTab(invocation, services: context.services)
            if let controller, let window = controller.view.window, controller.isVisible, controller.currentTabKey == tab.id,
               !controller.view.contentHost.isHiddenOrHasHiddenAncestor {
                let view = controller.view.contentHost
                start(output: output, invocation: invocation, context: context) {
                    try await shown(window, crop: view, for: invocation, services: context.services)
                }
                return
            }
            // No window shows it: only a page engine renders off screen.
            guard tab.kind == .browser else {
                throw ActionFailure(message: tab.kind == .pty ? ScreenshotStrings.terminalNotShown : ScreenshotStrings.tabNotShown)
            }
            // Off screen a browser tab is all page, which a masked capture would cover whole.
            guard invocation.isPersonsOwnRun else { throw ActionFailure(message: ScreenshotStrings.pageNeedsGuardedCapture) }
            start(output: output, invocation: invocation, context: context) {
                try await offscreenPage(tab, services: context.services)
            }
        })
    }

    /// The tab the run names (target or `tab` argument, in any workspace),
    /// else the focused pane's selected tab, with the controller that shows
    /// its pane, if any.
    private static func resolveTab(_ invocation: ActionInvocation, services: AppServices) throws -> (TabModel, PaneController?) {
        if let target = invocation.target ?? invocation["tab"]?.targetValue, target.kind == .tab {
            guard let (tab, pane) = services.locateTab(target.id) else {
                throw ActionFailure(message: RefusalStrings.noTab(target.id), isNotFound: true)
            }
            return (tab, services.paneController(for: pane))
        }
        guard let pane = services.windows.active?.focusedPane else { throw ActionFailure(message: MiscHandlerStrings.noPane) }
        guard let id = pane.stripModel.selectedID, let tab = pane.tab(id) else {
            throw ActionFailure(message: RefusalStrings.focusedPaneHasNoTab)
        }
        return (tab, pane)
    }

    /// One capture: the image, its scale (pixels per point), how it was made and, for
    /// automation, how many areas it masks (nil: a person's raw capture).
    struct Capture {
        let image: CGImage
        let scale: Double
        let method: String
        /// How many areas it masks, and the app panes it leaves grey and why (``AppPaneCapture/field``); nil: a person's raw capture.
        var masked: Int?, maskedAppPanes: ActionResultValue?
        /// What the image's masked areas are, each name once, sorted (nil: a person's raw capture).
        var maskedAreas: [String]?

        /// The run's result fields besides the PNG: size, scale, method and, for a masked capture,
        /// `masked` and `masked_areas`.
        var fields: [String: ActionResultValue] {
            var result: [String: ActionResultValue] = [
                "width": .int(image.width), "height": .int(image.height), "scale": .double(scale), "method": .string(method),
            ]
            if let masked { result["masked"] = .int(masked); result["masked_app_panes"] = maskedAppPanes }
            if let maskedAreas { result["masked_areas"] = .array(maskedAreas.map { .string($0) }) }
            return result
        }
    }

    /// `window` as on screen, cropped to `crop`'s frame when given: raw for a person's own run,
    /// masked for any other (``ActionInvocation/isPersonsOwnRun``).
    static func shown(_ window: NSWindow, crop view: NSView?, for invocation: ActionInvocation, services: AppServices) async throws -> Capture {
        let shot: (image: CGImage, masked: Int?, areas: [ScreenshotMask.Area]?)
        // An agent's own local development app pane shows; every other app pane stays grey, named with why.
        let panes = invocation.isPersonsOwnRun ? nil : AppPaneCapture(window, crop: view.map { $0.convert($0.bounds, to: nil) }, pane: AppPanePage.pane(of:)) { [apps = services.apps] in apps.appPaneOwners.hidden(apps.client.app($0), from: invocation) }
        if let panes {
            let result = try await AppWindowImage.maskedCapture(window, showing: panes.shown)
            shot = (result.image, result.masked, result.areas)
        } else {
            shot = (try await AppWindowImage(services: services).capture(window), nil, nil)
        }
        let full = shot.image, count = shot.masked
        let size = window.frame.size
        let scale = size.width > 0 ? Double(full.width) / size.width : Double(window.backingScaleFactor)
        guard let view else {
            return Capture(image: full, scale: scale, method: "window", masked: count, maskedAppPanes: panes?.field,
                           maskedAreas: shot.areas.map { ScreenshotMask.Area.names($0, in: nil) })
        }
        // The view may have left the window while the capture ran.
        let rect = view.convert(view.bounds, to: nil)
        guard view.window === window,
              let cropped = full.cropped(toWindowRect: rect, windowSize: size) else {
            throw ActionWorkFailure(code: unavailableCode, reason: ScreenshotStrings.outsideWindow)
        }
        return Capture(image: cropped, scale: scale, method: "window", masked: count, maskedAppPanes: panes?.field,
                       maskedAreas: shot.areas.map { ScreenshotMask.Area.names($0, in: rect) })
    }

    /// A browser tab no window shows, rendered by its engine in the
    /// background: a hibernated page wakes and a Chromium page that never
    /// had a browser gets one, without focus or selection changes
    /// (`AppBrowserPage`).
    private static func offscreenPage(_ tab: TabModel, services: AppServices) async throws -> Capture {
        var made = (services.cache.existingBrowser(tab.id) ?? services.cache.browser(for: tab))?.tab
        if made == nil { made = await AppBrowserPage.awaitPage(tab.id, services: services, within: AppBrowserPage.actionWait) }
        guard let made else { throw ActionWorkFailure(code: unavailableCode, reason: ScreenshotStrings.pageFailed("no page")) }
        services.cache.hibernation?.noteAgentUse(tab.id)
        guard let page = await AppBrowserPage.awakePage(tab.id, page: made, cache: services.cache, within: AppBrowserPage.actionWait) else {
            throw ActionWorkFailure(code: unavailableCode, reason: BrowserPageStrings.wakeFailed)
        }
        do {
            try await AppBrowserPage.ensureBrowser(page)
            let image = try await page.snapshot()
            let width = page.contentView.bounds.width
            return Capture(image: image, scale: width > 0 ? Double(image.width) / width : 1, method: "page")
        } catch {
            throw ActionWorkFailure(code: unavailableCode, reason: ScreenshotStrings.pageFailed(String(describing: error)))
        }
    }

    /// Starts the capture and reports it as the run's result
    /// (`ActionRegistry.track(result:)`). A person's run copies the image
    /// and shows a failure in the refusal toast.
    private static func start(output: ScreenshotOutput, invocation: ActionInvocation, context: AppActionContext,
                              capture: @escaping @MainActor () async throws -> Capture) {
        let services = context.services
        let byPerson = invocation.isPersonsOwnRun
        // task-owner: the action run; a capturing caller awaits it through the registry.
        let task: ActionResultWork = Task { @MainActor in
            do {
                return .success(try await deliver(try await capture(), output: output, copies: byPerson))
            } catch let failure as ActionWorkFailure {
                return .failure(failure)
            } catch let failure as WindowScreenshotFailure {
                return .failure(ActionWorkFailure(code: unavailableCode, reason: ScreenshotStrings.reason(failure)))
            } catch let failure as ScreenshotMask.Failure {
                return .failure(ActionWorkFailure(code: unavailableCode, reason: ScreenshotStrings.reason(failure)))
            } catch {
                return .failure(ActionWorkFailure(code: unavailableCode, reason: String(describing: error)))
            }
        }
        context.registry.track(result: task)
        guard byPerson else { return }
        // task-owner: shows a person's failed capture once; ends with the capture.
        Task { @MainActor in
            if case .failure(let failure) = await task.value, let notice = failure.notice(title: nil) {
                services.refusalHUD.show(notice, in: services.windows.active?.window)
            }
        }
    }

    /// Encodes and writes `capture` where `output` says.
    private static func deliver(_ capture: Capture, output: ScreenshotOutput, copies: Bool) async throws -> [String: ActionResultValue] {
        let image = capture.image
        let encoded = await encode(image)
        guard !encoded.blank else { throw ActionWorkFailure(code: unavailableCode, reason: ScreenshotStrings.blank) }
        guard let png = encoded.png else { throw ActionWorkFailure(code: unavailableCode, reason: BrowserPageStrings.encodeFailed) }
        var result = capture.fields
        do {
            switch output {
            case .inline where png.count <= AppBrowserPage.inlinePNGLimit:
                // Up to 4 MiB of PNG grows to 5.3 MiB of text: off the main actor.
                result["png_base64"] = .string(await AppBrowserPage.base64(png))
            case .inline, .temporary:
                result["path"] = .string(try await saveTemporary(png))
            case .file(let url):
                try await write(png, to: url)
                result["path"] = .string(url.path)
            }
        } catch {
            throw ActionWorkFailure(code: writeFailedCode, reason: BrowserPageStrings.saveFailed(error.localizedDescription))
        }
        if copies {
            // Written with cmux as its source, so a paste of it wears cmux's icon.
            AttachmentSource.write([NSImage(cgImage: image, size: .zero)], to: NSPasteboard.general)
        }
        return result
    }

    /// The blank check (a 64 x 64 redraw) and the PNG encoding, off the main actor: a Retina
    /// window is several megapixels. `png` is nil for a blank image or a failed encoding.
    @concurrent
    nonisolated private static func encode(_ image: CGImage) async -> (blank: Bool, png: Data?) {
        if image.isFullyTransparent { return (true, nil) }
        return (false, image.pngData())
    }

    @concurrent
    nonisolated private static func write(_ png: Data, to url: URL) async throws {
        try AttachmentSource.writeOwn(png, to: url) // made, written and marked as cmux's
    }

    /// Writes to `$TMPDIR/cmux-screenshots/`, pruned as browser screenshots are.
    @concurrent
    nonisolated private static func saveTemporary(_ png: Data) async throws -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-screenshots", isDirectory: true)
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let file = directory.appendingPathComponent("screenshot-\(stamp)-\(UUID().uuidString.prefix(8)).png")
        try AttachmentSource.writeOwn(png, to: file)
        AppBrowserPage.prune(directory, keeping: AppBrowserPage.keptScreenshots,
                             newerThan: Date().addingTimeInterval(-AppBrowserPage.screenshotLifetime))
        return file.path
    }
}
