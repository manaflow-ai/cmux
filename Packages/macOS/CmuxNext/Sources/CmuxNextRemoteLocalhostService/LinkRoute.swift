public import Foundation

/// Where a web link opens (``MachineLinks/route(_:source:holder:)``): on the computer of the program that printed it.
public nonisolated struct LinkRoute: Equatable, Sendable {
    public nonisolated enum Plan: Equatable, Sendable {
        /// A plain tab of the clicked pane's tree, the person's engine: that tree's computer is the link's. `record`: the
        /// machine id the new tab keeps as its computer (a terminal's or chat's link), nil for none.
        case holder(record: String?)
        /// A tab bound to daemon machine `machine` (``MachineLinks/open(_:machine:from:background:)``).
        case bind(String)
        /// No tab: the text says why (the computer is not connected, its localhost cannot be reached here).
        case refuse(String)
    }

    /// The address to open: a remote program's bind host (`0.0.0.0`, `[::]`) reads as `localhost`.
    public var url: URL
    /// The engine the tab must use, nil for the person's default: a remote loopback page needs Chromium.
    public var engine: String?
    public var plan: Plan
    /// The machine id whose localhost the tab reaches; nil when refused.
    public var machine: String?
    /// A tab beside the pane that shows the same page on the same computer (`machine`) is selected instead of a new one.
    public var reuses: Bool

    public init(url: URL, engine: String? = nil, plan: Plan, machine: String?, reuses: Bool = false) {
        self.url = url
        self.engine = engine
        self.plan = plan
        self.machine = machine
        self.reuses = reuses
    }

    static func refuse(_ url: URL, _ text: String) -> LinkRoute {
        LinkRoute(url: url, plan: .refuse(text), machine: nil)
    }
}
