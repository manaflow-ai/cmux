import CmuxNextErrorCapture
public import WebKit

/// Installs page console error capture on a `WKUserContentController` for callers outside `CmuxNextPages`.
public nonisolated struct PageConsoleErrorCapture {
    public nonisolated init() {}

    @MainActor
    public static func install(page: String, in controller: WKUserContentController) {
        ConsoleErrorCapture(page: page).install(in: controller)
    }
}
