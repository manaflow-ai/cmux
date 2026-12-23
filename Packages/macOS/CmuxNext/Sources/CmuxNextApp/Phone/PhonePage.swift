import AppKit
import CmuxNextAgentPane
import CmuxNextPhone

nonisolated extension InternalPageID {
    static let phone = InternalPageID(rawValue: "phone")
}

/// The phone tab (plans/cmux-next/phone.md): one ``PhoneTabView`` per tab
/// over the app's one ``PhoneService``. Its route is the phone it shows
/// (`sim:<udid>`), so a reopened or relaunched tab shows the same phone.
@MainActor
final class PhonePageTab: InternalPageProvider {
    /// The app's one phone service (``AppServices/phones``).
    let phones: PhoneService
    private var views: [String: PhoneTabView] = [:]
    private var routes: [String: PhoneDeviceID] = [:]
    /// The phone the next new tab shows (set by `phone.show` before it opens one).
    var nextDevice: PhoneDeviceID?

    init(phones: PhoneService) { self.phones = phones }

    var page: InternalPageID { .phone }
    var title: String { String(localized: "phone.tab.title", defaultValue: "Phone", table: "Phone", bundle: .module.inAppLanguage) }
    var symbol: String { "iphone" }

    func makeView(for key: String, in window: WindowController?) -> NSView {
        let device = routes[key] ?? nextDevice
        nextDevice = nil
        let view = PhoneTabView(service: phones, device: device)
        views[key] = view
        return view
    }

    func route(for key: String) -> String? { views[key].map { $0.route ?? routes[key]?.description } ?? (routes[key] ?? nextDevice)?.description } // a new tab's is asked before its view (openStoreTab): without `phone.show`'s phone, a relaunch shows another

    func restore(_ route: String, for key: String) {
        if let id = PhoneDeviceID(route) { routes[key] = id }
    }

    func tabClosed(_ key: String) {
        views.removeValue(forKey: key)?.close()
        routes.removeValue(forKey: key)
    }

    /// Some open phone tab.
    var anyView: PhoneTabView? { views.values.first }

    /// The phones open tabs show (New Phone Pane picks another one).
    var shownDevices: [PhoneDeviceID] {
        Array(Set(views.values.compactMap { $0.route.flatMap(PhoneDeviceID.init) } + routes.values))
    }

    /// The open tab showing `id`, if any.
    func view(showing id: PhoneDeviceID) -> PhoneTabView? {
        views.values.first { $0.route == id.description }
    }

    /// The key of the open tab showing `id`, if any (New Phone Pane selects it rather than open a second).
    func key(showing id: PhoneDeviceID) -> String? {
        views.first { $0.value.route == id.description }?.key
    }
}

/// A phone tab leaves at once on a switch: its live screen is never kept on screen over the next tab
/// (``PaneContentLeavesAtOnce``); hidden in the switch's transaction, it stops its frames then too.
extension InternalPageView: PaneContentLeavesAtOnce {
    var leavesAtOnce: Bool { content is PhoneTabView }
}
