import Foundation

/// Consecutive messages of one sender: a burst of the person's bubbles, or one Chief reply.
nonisolated struct LabCluster: Identifiable, Equatable, Sendable {
    var messages: [LabMessage]

    var id: UUID { messages[0].id }
    var role: LabMessageRole { messages[0].role }

    static func group(_ messages: [LabMessage]) -> [LabCluster] {
        var clusters: [LabCluster] = []
        for message in messages {
            if message.role == .user, let last = clusters.last, last.role == .user,
               last.messages[0].burstGroupID == message.burstGroupID {
                clusters[clusters.count - 1].messages.append(message)
            } else {
                clusters.append(LabCluster(messages: [message]))
            }
        }
        return clusters
    }

    private func count(_ state: LabDeliveryState) -> Int {
        messages.count(where: { $0.delivery == state })
    }

    /// The line under the burst: what Chief did with each message.
    var receipt: String {
        let holding = count(.holding)
        if holding > 0 {
            return holding == 1 ? "Holding · starts when you pause" : "Holding \(holding) · starts when you pause"
        }
        var parts = ["Delivered"]
        let folded = count(.folded)
        let replanned = count(.replanned)
        let queued = count(.queued)
        if folded > 0 { parts.append("\(folded) folded in") }
        if replanned > 0 { parts.append("\(replanned) replanned") }
        if queued > 0 { parts.append("\(queued) queued") }
        return parts.joined(separator: " · ")
    }

    /// The thought stream's line under the burst connector.
    var absorbedReceipt: String {
        let holding = count(.holding)
        if holding > 0 {
            return holding == 1 ? "Listening · 1 message" : "Listening · \(holding) messages"
        }
        let queued = count(.queued)
        let absorbed = messages.count - queued
        let head = absorbed == 1 ? "Absorbed 1 message" : "Absorbed \(absorbed) messages"
        return queued > 0 ? "\(head) · \(queued) at the next tool boundary" : head
    }
}

nonisolated enum LabFormat {
    /// "3.1s" under a minute, "1m 05s" from there.
    static func seconds(_ interval: TimeInterval) -> String {
        let value = max(0, interval)
        if value < 60 {
            return String(format: "%.1fs", value)
        }
        let whole = Int(value.rounded(.down))
        return String(format: "%dm %02ds", whole / 60, whole % 60)
    }

    static func calls(_ count: Int) -> String {
        count == 1 ? "1 call" : "\(count) calls"
    }

    static func steps(_ count: Int) -> String {
        count == 1 ? "1 step" : "\(count) steps"
    }
}
