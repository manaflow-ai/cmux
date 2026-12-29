import Foundation

/// The queued gesture retains the write until all preceding input has run.
struct TerminalPasteRetry {
    let write: TerminalAccessibilityText.Insertion
    let changeCount: Int
}

/// Only immutable evidence leaves the sequencer with a registered request.
struct TerminalPasteReceipt: Sendable {
    let delivery: TerminalAccessibilityText.Delivery?
    let changeCount: Int
}

extension TerminalClipboardInputSequencer {
    typealias ReservedOverflowHandler = @MainActor @Sendable () -> Void

    struct ReservedAdmission: Sendable {
        let epoch: UInt64
        let order: UInt64
        let overflowHandler: ReservedOverflowHandler
        var receipt: TerminalPasteReceipt?
    }

    enum OverflowAction {
        case active(() -> Void)
        case reserved(ReservedOverflowHandler)

        @MainActor
        func perform() {
            switch self {
            case .active(let handler):
                handler()
            case .reserved(let handler):
                handler()
            }
        }
    }

    struct OrderedOverflowHandler {
        let order: UInt64
        let action: OverflowAction
    }

    struct ReservedAdmissionState: Sendable {
        var nextOrder: UInt64 = 0
        var admissionsByID: [RequestID: ReservedAdmission] = [:]
        var overflowCancellationDepthByEpoch: [UInt64: Int] = [:]

        mutating func attach(_ receipt: TerminalPasteReceipt, since order: UInt64) {
            // Leave chained or ambiguous reads alone. Cancellation removes
            // the reservation, so a later reuse of the native ID starts clean.
            guard nextOrder == order &+ 1,
                  let id = admissionsByID.first(where: { $0.value.order == order })?.key,
                  admissionsByID[id]?.receipt == nil else { return }
            admissionsByID[id]?.receipt = receipt
        }
    }

    struct BufferedEvent {
        let event: Event
        let discardWhenFull: Bool
        let estimatedCost: Int
    }

    struct EpochBuffer {
        var events: [BufferedEvent] = []
        var nextEventIndex = 0
        var pendingCost = 0

        var pendingCount: Int {
            events.count - nextEventIndex
        }
    }

    struct ActiveRequest {
        let epoch: UInt64
        let defersInput: Bool
        let reservationOrder: UInt64?
        let onOverflow: () -> Void
        var readyCompletion: (() -> Void)?
    }
}
