import Foundation

// The Computer Use step's page state, split out to keep OnboardingPageState.swift under its size ceiling.
nonisolated extension OnboardingPageState {
    struct GrantRow: Encodable, Equatable {
        let pane: String
        let control: String
        let icon: Image?

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(pane, forKey: .pane)
            try c.encode(control, forKey: .control)
            try c.encodeNullable(icon, forKey: .icon)
        }

        private enum Keys: String, CodingKey { case pane, control, icon }
    }

    struct ComputerUse: Encodable, Equatable {
        let helperIcon: Image?
        let rows: [GrantRow]
        let allGranted: Bool
        let note: String?
        let showsRestart: Bool
        let comebacks: Int
        let finished: Bool
        let confirmsCapture: Bool
        /// The running app's channel name for install and update notes.
        let appName: String

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encodeNullable(helperIcon, forKey: .helperIcon)
            try c.encode(rows, forKey: .rows)
            try c.encode(allGranted, forKey: .allGranted)
            try c.encodeNullable(note, forKey: .note)
            try c.encode(showsRestart, forKey: .showsRestart)
            try c.encode(comebacks, forKey: .comebacks)
            try c.encode(finished, forKey: .finished)
            try c.encode(confirmsCapture, forKey: .confirmsCapture)
            try c.encode(appName, forKey: .appName)
        }

        private enum Keys: String, CodingKey {
            case helperIcon, rows, allGranted, note, showsRestart, comebacks, finished, confirmsCapture, appName
        }
    }
}
