import CmuxNextBrowser

/// What the app re-reads each time it becomes active (AppDelegate's one `didBecomeActive` loop): the person may be
/// back from System Settings, a payment page or another app.
@MainActor
enum AppActivation {
    static func ran(_ services: AppServices) async {
        services.windows.enterRestoredFullScreens()
        services.browserStores.pageCapture.appBecameActive() // a page's screen share waiting on the helper's grant reads it again
        await services.paidPlanReturned() // an upgrade's payment page sends the person back here
        await services.joinConsent.refresh() // a consent refusal acpmux recorded meanwhile; reads nothing with Labs off
        CloudStartChat.warmSpare(services) // intent, never awaited: the next activation runs at once
    }
}
