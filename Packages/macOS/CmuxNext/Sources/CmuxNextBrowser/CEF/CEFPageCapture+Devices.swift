import AppKit
import CmuxNextCompat
import Foundation

/// Pages' cameras and microphones in the Screen Sharing helper (plans/cmux-next/browser-permissions-shared-helper.md
/// §7.3, §7.4), when ``CEFPageCapture/servesDevices``: cmux's question is unchanged ("meet.example.com wants to use
/// your camera."), and its Allow (or cmux's site setting answering for the person) reaches Chromium once the helper's
/// worker runs. The shim records the tab's allowance then, and each camera or microphone Chromium opens for that page
/// starts in the worker under its own single-use consent (`CEFShim/src/shim_devices.mm`). macOS asks for and charges
/// the helper's own Camera and Microphone access, never cmux's, and a grant made later reaches the running worker with
/// no restart of anything.
///
/// The bar tells the person when the helper cannot open a device (``BrowserPromptKind/helperDeviceOff``): access off
/// for the helper (with System Settings one click away), or a helper that did not start. The page itself gets
/// Chromium's own answer (NotReadableError, or its track ends).
extension CEFPageCapture {
    /// `site` was allowed `device` in `tab`. Starts the worker (or finds it running), then `proceed`s, which continues
    /// Chromium's request (the shim applies the Allow once and records the tab's allowance first) and returns whether
    /// Chromium still waited on it. A helper that did not start is told in the bar; Chromium still gets the Allow,
    /// applied once, and the page's device fails to start.
    func allowDevices(_ device: BrowserHelperDevice, site: String, tab: CEFTab, proceed: @escaping () -> Bool) {
        // task-owner: one page's allowed camera or microphone; ends once Chromium has the answer
        Task {
            let running = await startWorker()
            let waited = proceed()
            if !running, waited { tellDeviceOff(device, reason: .notRunning, tab: tab, site: site) }
        }
    }

    /// The shim's `device_off` line: the worker answered a device's start `needs_grant` (macOS keeps the helper's
    /// access off), or no worker ran when the page opened it. A worker is started for the page's next try then.
    func deviceOff(_ body: [String: Any]) {
        guard let browser = (body["browser"] as? NSNumber)?.int32Value, let tab = CEFRuntime.shared.tabsByBrowser[browser],
              let origin = body["origin"] as? String else { return }
        let kind = body["kind"] as? String
        guard let device = BrowserHelperDevice(camera: kind == "camera", microphone: kind == "microphone") else { return }
        let site = URL(string: origin).flatMap(PageInfoSite.origin(of:)) ?? origin
        let notRunning = body["reason"] as? String == "not_running"
        tellDeviceOff(device, reason: notRunning ? .notRunning : .denied, tab: tab, site: site)
        // task-owner: a worker for the allowed page's next try; ends when it answers or cannot start
        if notRunning { Task { _ = await startWorker() } }
    }

    /// The bar's notice that the helper cannot open `device` for `site`. One per tab and reason: a second device
    /// joins the notice showing (camera and microphone). Open System Settings shows the Camera list (Microphone for
    /// the microphone alone); nothing waits on the answer.
    private func tellDeviceOff(_ device: BrowserHelperDevice, reason: BrowserHelperDeviceOff, tab: CEFTab, site: String) {
        guard let helper else { return }
        let shown = tab.pendingPrompts.first { prompt in
            guard !prompt.isResolved, prompt.origin == site, case .helperDeviceOff(_, _, reason) = prompt.kind else { return false }
            return true
        }
        let showing: BrowserHelperDevice? = if let shown, case .helperDeviceOff(_, let named, _) = shown.kind { named } else { nil }
        let notice = showing.flatMap {
            BrowserHelperDevice(camera: $0.hasCamera || device.hasCamera, microphone: $0.hasMicrophone || device.hasMicrophone)
        } ?? device
        // The notice showing already names this device.
        if let showing, notice == showing { return }
        let what = String(describing: notice), why = String(describing: reason)
        logger.notice("a page's \(what, privacy: .public) is off in the helper: \(why, privacy: .public)")
        tab.enqueuePrompt(.helperDeviceOff(helper: helper.name, device: notice, reason: reason), origin: site) { response in
            guard response == .accept, reason == .denied, let url = notice.settingsURL else { return }
            _ = NSWorkspace.shared.openInForeground(url)
        }
        // The narrower notice goes after the wider one is queued, so the bar never shows the page's next question
        // between; its answer does nothing.
        shown?.respond(.cancel)
    }
}
