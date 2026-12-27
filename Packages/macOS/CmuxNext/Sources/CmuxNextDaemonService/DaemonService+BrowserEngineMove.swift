public import CmuxNextCompat
public import CmuxNextDaemon

extension DaemonService {
    /// This daemon moves a browser tab's engine in place (`frontend-browser-tab-engine-v1`): this Mac's only.
    public var movesBrowserEnginesInPlace: Bool { isLocal && supports(DaemonCapability.frontendBrowserTabEngine.rawValue) }

    /// Moves `tab`'s record to `engine` in place; false for no tab or a refusal (logged).
    public func moveBrowserTab(_ tab: TabModel?, to engine: BrowserEngine) async -> Bool {
        guard let surface = tab?.surface else { return false }
        return await request("set-frontend-browser-tab-engine") { try await $0.request(SetFrontendBrowserTabEngineRequest(surface: surface, engine: engine)) } != nil
    }
}
