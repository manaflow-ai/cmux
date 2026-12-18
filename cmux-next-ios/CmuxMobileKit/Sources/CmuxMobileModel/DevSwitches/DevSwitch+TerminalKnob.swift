import Foundation

extension DevSwitch {
    /// How the terminal key row's cursor joystick is drawn (CmuxMobileTerminal `JoystickLook` reads
    /// it): today's dot, or one of six prototypes that read as a knob (Aziz, 2026-12-17: the dot
    /// "looks like a recording button, make it look like a knob").
    public static let terminalKnob = DevSwitch("terminal.knob", title: "Cursor Knob Look", default: "dot", [
        "dot": "Dot (today)", "chevrons": "1 · Rim chevrons", "dial": "2 · Dial notch",
        "knurl": "3 · Grip ridges", "dpad": "4 · Direction pad", "stick": "5 · Thumbstick",
        "bloom": "6 · Bloom on touch",
    ])
}
