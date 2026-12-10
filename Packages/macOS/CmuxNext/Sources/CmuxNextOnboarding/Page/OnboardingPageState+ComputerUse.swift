import Foundation

// The Computer Use step's page state (ops.ts `ComputerUseState`), apart from OnboardingPageState.swift so
// that file stays under its size ceiling.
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
        /// The done view: the person's Allow got the last grant on (the window closes by itself).
        let finished: Bool
        /// The Screenshots row's screen capture note (``ComputerUseStepModel/confirmsCapture``).
        let confirmsCapture: Bool
        /// The running app's channel name, for the notes that say which app to install or update
        /// (``OnboardingStrings/channelAppName(_:)``): never "cmux NIGHTLY" to a release user.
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

        private enum Keys: String, CodingKey { case helperIcon, rows, allGranted, note, showsRestart, comebacks, finished, confirmsCapture, appName }
    }
}
