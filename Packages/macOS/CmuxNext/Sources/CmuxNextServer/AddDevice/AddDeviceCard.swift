public import AppKit

/// Add Device (plans/cmux-next/add-device-DESIGN.md): the one entry for every new device. One
/// model and one floating card, made once and kept. In the app it presents the unified draggable
/// React sheet (``AddDeviceSheet``) for Add a Device and Pair Another Machine; tests without bundled
/// page resources fall back to ``AddDeviceCardPanel``.
@MainActor
public final class AddDeviceCard {
    public let model: AddDeviceModel
    public let inviteModel: PairInviteModel?
    private let sheet: AddDeviceSheet
    private var panel: AddDeviceCardPanel?

    public init(
        services: AddDeviceServices,
        inviteModel: PairInviteModel? = nil,
        personBacksGesture: (@MainActor (TimeInterval) -> Bool)? = nil
    ) {
        let model = AddDeviceModel(services: services)
        self.model = model
        self.inviteModel = inviteModel
        self.sheet = AddDeviceSheet(
            model: model,
            inviteModel: inviteModel,
            personBacksGesture: personBacksGesture
        )
    }

    /// Opens the card over `window`, on `way` when given. Uses the unified draggable React sheet when
    /// page resources are available (fast first-frame open, lazy network scan), falling back to the
    /// AppKit panel in headless unit tests.
    @discardableResult
    public func open(way: AddDeviceWay? = nil, over window: NSWindow?) -> Task<Void, Never> {
        if sheet.presentHome(way: way, over: window) {
            return Task {
                if way == .network {
                    await model.loadCandidates()
                }
            }
        }
        let panel = panel ?? AddDeviceCardPanel(model: model)
        self.panel = panel
        model.prepareOpen(way: way)
        panel.present(over: window)
        // task-owner: one listing per opening; a newer opening's begin() supersedes it (generation)
        return Task { await model.loadCandidates() }
    }

    /// Opens the unified draggable React sheet directly on Pair Another Machine (Command-First).
    /// Returns false only when page resources or `inviteModel` are unavailable.
    @discardableResult
    public func openPairInvite(over window: NSWindow?) -> Bool {
        guard inviteModel != nil else { return false }
        return sheet.presentPairInvite(over: window)
    }

    public var isShown: Bool { sheet.isShown || panel?.isVisible == true }

    public func close() {
        sheet.dismiss()
        model.closeCard()
        panel?.orderOut(nil)
    }
}
