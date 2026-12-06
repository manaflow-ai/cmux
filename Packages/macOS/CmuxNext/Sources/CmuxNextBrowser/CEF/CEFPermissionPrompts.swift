import Foundation

/// Chromium permission requests cmux asks about in the prompt bar
/// (location, camera, microphone, clipboard, notifications; PERMISSION_PROMPT,
/// `CEFShim/src/shim_permissions.mm`), decided
/// with the shared store like WebKit's (`SitePermissionRequest`). Chromium
/// remembers Allow and Block itself as well.
struct CEFPermissionPrompts {
    /// `CEF_PERMISSION_TYPE_CLIPBOARD`.
    static let clipboard: Int64 = 1 << 4
    /// `CEF_PERMISSION_TYPE_GEOLOCATION`.
    static let geolocation: Int64 = 1 << 8
    /// `CEF_PERMISSION_TYPE_CAMERA_STREAM`, `_CAMERA_PAN_TILT_ZOOM`, `_MIC_STREAM`.
    static let camera: Int64 = 1 << 2
    static let cameraPanTiltZoom: Int64 = 1 << 1
    static let microphone: Int64 = 1 << 12
    /// `CEF_PERMISSION_TYPE_NOTIFICATIONS`: asked alone; an allowed site's notifications show as
    /// cmux banners (`BrowserWebNotificationScript`).
    static let notifications: Int64 = 1 << 15
    /// Chromium Local Network Access (`CEF_PERMISSION_TYPE_LOCAL_NETWORK_ACCESS[_DEPRECATED]`,
    /// `_LOCAL_NETWORK`, `_LOOPBACK_NETWORK`).
    static let localNetworkAccess: Int64 = 1 << 25
    static let localNetwork: Int64 = 1 << 26
    static let loopbackNetwork: Int64 = 1 << 27

    /// Not a CEF bit: the shim sends it for getDisplayMedia() (`kPermissionDisplayCapture`).
    static let displayCapture: Int64 = 1 << 30

    /// The prompt-bar question for a request's bits (`kHostPermissions` in
    /// `permission_prompt_policy.h`); nil for a set the bar does not ask.
    /// Chromium groups a page's camera and microphone into one request,
    /// and pan-tilt-zoom comes with the camera.
    static func kind(of permissions: Int64) -> BrowserPermissionKind? {
        if permissions == clipboard { return .clipboard }
        if permissions == geolocation { return .location }
        if permissions == displayCapture { return .screenShare }
        if permissions == notifications { return .notifications }
        let lnaMask = localNetworkAccess | localNetwork | loopbackNetwork
        if permissions != 0, permissions & ~lnaMask == 0 {
            return (permissions & loopbackNetwork) != 0 && (permissions & localNetwork) == 0 ? .loopbackNetwork : .localNetwork
        }
        guard permissions != 0, permissions & ~(camera | cameraPanTiltZoom | microphone) == 0 else { return nil }
        let wantsCamera = permissions & (camera | cameraPanTiltZoom) != 0
        let wantsMicrophone = permissions & microphone != 0
        switch (wantsCamera, wantsMicrophone) {
        case (true, true): return .cameraAndMicrophone
        case (true, false): return .camera
        default: return .microphone
        }
    }

    /// Tokens Chromium still waits on: a question whose request Chromium
    /// ended while the store loaded never reaches the bar.
    private static var waiting: Set<Int32> = []

    let tab: CEFTab

    func handle(_ event: CEFShimEvent) {
        switch event {
        case .permissionPrompt(_, let token, let permissions, let origin):
            ask(token: token, permissions: permissions, origin: origin)
        case .permissionDismissed(_, let token):
            // Chromium shows one prompt per tab at a time; its question is gone.
            guard Self.waiting.remove(token) != nil else { return }
            tab.runtime.stores.pageCapture.forget(token: token)
            for prompt in tab.pendingPrompts where prompt.kind.isChromiumPermission { prompt.respond(.cancel) }
        case .passwordPrompt(_, let promptID, let json):
            CEFPasswordPrompts(tab: tab).arrived(promptID: promptID, json: json)
        default:
            break
        }
    }

    private func ask(token: Int32, permissions: Int64, origin: String) {
        let runtime = tab.runtime
        guard let kind = Self.kind(of: permissions), let site = URL(string: origin).flatMap(PageInfoSite.origin(of:)) else {
            runtime.permissionContinue(token, .dismiss)
            return
        }
        tab.pageInfoActivity.recordRequest(kind.siteKinds)
        Self.waiting.insert(token)
        let tab = tab
        let gate = BrowserSystemCaptureGate.shared
        let notify: BrowserSystemCaptureGate.Notify = { [weak tab] notice, answer in
            guard let tab else { return answer(.cancel) }
            tab.enqueuePrompt(notice, origin: site, completion: answer)
        }
        if kind == .screenShare {
            let inCmux = { [weak tab] in
                guard let tab, Self.waiting.contains(token) else { return }
                // Chromium captures in cmux's process: with Screen Recording off the capture fails
                // after an Allow (#66672), so macOS is asked first and the page refused until it is on.
                guard gate.allowsScreenShare(pending: tab.pendingPrompts, notify: notify) else {
                    Self.waiting.remove(token)
                    runtime.permissionContinue(token, .deny)
                    return
                }
                // Sharing the screen is asked every time and never remembered for the site.
                tab.enqueuePrompt(.permission(kind), origin: site) { response in
                    Self.waiting.remove(token)
                    runtime.permissionContinue(token, response == .allowOnce || response == .allow ? .grant : .deny)
                }
            }
            let capture = runtime.stores.pageCapture
            guard capture.isSupported else { return inCmux() }
            // The Screen Sharing helper captures, under its own grant: cmux never asks macOS or restarts for it.
            capture.share(token: token, site: site, tab: tab, inCmux: inCmux) { granted in
                guard Self.waiting.remove(token) != nil else { return }
                // A granted request was continued by the shim with the person's pick.
                if !granted { runtime.permissionContinue(token, .deny) }
            }
            return
        }
        let ask: @MainActor (BrowserPromptKind, String, @escaping (BrowserPromptResponse) -> Void) -> Void = { kind, origin, answer in
            guard Self.waiting.contains(token) else { return answer(.cancel) }
            tab.enqueuePrompt(kind, origin: origin, completion: answer)
        }
        SitePermissionRequest(kind: kind, origin: site, store: tab.sitePermissions).decide(ask: ask) { [weak tab] outcome in
            guard outcome == .grant, let tab else {
                Self.waiting.remove(token)
                runtime.permissionContinue(token, outcome)
                return
            }
            // The Screen Sharing helper reads the location, under its own grant: its worker runs before Chromium hears
            // the Allow (CEFPageCapture+Location.swift), and cmux never asks macOS for its own.
            if kind == .location, runtime.stores.pageCapture.servesLocation {
                runtime.stores.pageCapture.allowLocation(site: site, tab: tab) {
                    guard Self.waiting.remove(token) != nil else { return false }
                    return runtime.permissionContinue(token, .grant)
                }
                return
            }
            // A camera or microphone the site may use still needs macOS's grant for cmux.
            gate.prepareDevices(for: kind, pending: { [weak tab] in tab?.pendingPrompts ?? [] }, notify: notify) {
                Self.waiting.remove(token)
                runtime.permissionContinue(token, outcome)
            }
        }
    }
}

private extension BrowserPromptKind {
    /// A question `CEFPermissionPrompts` puts in the bar for Chromium.
    var isChromiumPermission: Bool {
        switch self {
        case .permission(.location), .permission(.camera), .permission(.microphone), .permission(.cameraAndMicrophone), .permission(.screenShare),
             .permission(.clipboard), .permission(.notifications), .permission(.localNetwork), .permission(.loopbackNetwork),
             .screenShareSources, .helperCaptureOff(_, .ask), .helperCaptureOff(_, .needed),
             .helperCaptureOff(_, .stillOff): true
        default: false
        }
    }
}
