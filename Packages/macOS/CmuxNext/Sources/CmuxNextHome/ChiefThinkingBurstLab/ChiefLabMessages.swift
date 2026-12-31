import Foundation

nonisolated enum LabDeliveryState: Equatable, Sendable {
    /// Coalesce: held until the person pauses.
    case holding
    case delivered
    /// Sent during a turn: read at the next tool boundary.
    case queued
    case folded
    case replanned
}

nonisolated enum LabMessageRole: Equatable, Sendable {
    case user
    case chief
}

nonisolated struct LabMessage: Identifiable, Equatable, Sendable {
    let id: UUID
    let role: LabMessageRole
    var text: String
    let timestamp: Date
    let burstGroupID: UUID?
    var delivery: LabDeliveryState?
    /// The turn's thinking and tool trace, kept on Chief's reply.
    var completedTrace: LabTurnTrace?

    init(
        id: UUID = UUID(),
        role: LabMessageRole,
        text: String,
        timestamp: Date = Date(),
        burstGroupID: UUID? = nil,
        delivery: LabDeliveryState? = nil,
        completedTrace: LabTurnTrace? = nil
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.timestamp = timestamp
        self.burstGroupID = burstGroupID
        self.delivery = delivery
        self.completedTrace = completedTrace
    }
}
