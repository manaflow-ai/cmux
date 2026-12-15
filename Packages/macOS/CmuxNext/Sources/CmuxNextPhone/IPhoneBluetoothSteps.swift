import Foundation

/// iPhone Use's setup as a short checklist (owner 2026-12-14: one line alone left people unsure what comes after it):
/// every step in the order the person does them, each done, the one to do now, or still to come; AssistiveTouch last,
/// which cmux can't read, so it shows as a check for the person. Settings > iPhone Use draws it under the status line;
/// the phone tab keeps its one line and opens Settings > iPhone Use for the rest. Still no window and no wizard.
extension IPhoneBluetoothStatus {
    public enum Step: String, Sendable, CaseIterable {
        case trust, macBluetooth, allowBluetooth, pair, developerMode, assistiveTouch
    }

    public enum StepState: String, Sendable {
        /// Done (read from the phone, the cable or this Mac).
        case done
        /// The one to do now.
        case current
        /// Comes after the current one.
        case todo
        /// cmux can't read it (AssistiveTouch): the person checks it.
        case unknown
    }

    public struct StepRow: Sendable, Hashable {
        public let step: Step
        public let state: StepState
        public let title: String
        public let detail: String
    }

    /// The index of the step the person does now; `steps.count - 1` (only AssistiveTouch left) when ready; nil
    /// while checking. A Bluetooth problem with no step of its own sits on Allow Bluetooth, after Trust and Bluetooth.
    var currentStepIndex: Int? {
        guard let next else { return Step.allCases.count - 1 }
        switch next {
        case .connectPhone, .trust: return 0
        case .macBluetoothOff: return 1
        case .allowBluetooth, .allowingBluetooth, .unavailable: return 2
        case .pair: return 3
        case .developerMode: return 4
        case .checking: return nil
        }
    }

    /// The checklist, each step with its state, title and one how-to line (localized).
    public var steps: [StepRow] {
        let current = currentStepIndex
        return Step.allCases.enumerated().map { index, step in
            let state: StepState
            if step == .assistiveTouch {
                state = isReady ? .unknown : .todo
            } else if let current, index < current {
                state = .done
            } else if index == current, !isUnavailable {
                state = .current
            } else {
                state = .todo
            }
            return StepRow(step: step, state: state, title: IPhoneBluetoothStatusStrings.title(step),
                           detail: IPhoneBluetoothStatusStrings.detail(step, macName: macName))
        }
    }

    private var isUnavailable: Bool {
        if case .unavailable? = next { return true }
        return false
    }
}
