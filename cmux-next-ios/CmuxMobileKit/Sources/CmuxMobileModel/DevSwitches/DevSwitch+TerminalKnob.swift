import Foundation

extension DevSwitch {
    /// How the terminal key row's cursor joystick is drawn (CmuxMobileTerminal `JoystickLook` reads
    /// it): six prototypes that read as a knob, and the old dot (Aziz, 2026-12-17: the dot "looks like
    /// a recording button, make it look like a knob"). Bloom on touch ships: his pick of the six.
    public static let terminalKnob = DevSwitch("terminal.knob", title: "Cursor Knob Look", default: "bloom", [
        "dot": "Dot (before)", "chevrons": "1 · Rim chevrons", "dial": "2 · Dial notch",
        "knurl": "3 · Grip ridges", "dpad": "4 · Direction pad", "stick": "5 · Thumbstick",
        "bloom": "6 · Bloom on touch (shipped)",
    ])
}
