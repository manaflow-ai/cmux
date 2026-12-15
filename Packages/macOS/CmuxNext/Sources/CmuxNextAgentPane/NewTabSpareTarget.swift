import Foundation

/// What a parked New Tab spare was prepared for. A concrete Equatable value: the pool reads it on the main thread at every pane
/// layout change, and an `[AnyHashable]` made three existential casts (`swift_conformsToProtocol`) per read, 2 s on a loaded Mac
/// (hang-watch 9d495dc2b4, hq#58235).
public struct NewTabSpareTarget: Equatable, Sendable {
    public let pane: ObjectIdentifier
    public let tab: String?
    public let choicesRevision: Int

    public init(pane: ObjectIdentifier, tab: String?, choicesRevision: Int) {
        self.pane = pane
        self.tab = tab
        self.choicesRevision = choicesRevision
    }
}
