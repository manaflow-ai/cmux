import Foundation

extension DevSwitch {
    /// Connect your Mac's picture (Aziz 2026-12-14: the line drawing of a laptop and a phone felt plain). Four
    /// directions to compare, Mirror recommended and the default; Line keeps the drawing as it was. The art in
    /// each: `CmuxMobileOnboarding/ConnectMacArt.swift`; Settings > Developer > Connect Your Mac Art… replays it.
    public static let onboardingMacArt = DevSwitch("onboarding.mac-art", title: "Connect Your Mac Art", default: "mirror", [
        "mirror": "A · Mirror (recommended)", "bridge": "B · Bridge", "beacon": "C · Beacon", "cells": "D · Cells",
        "line": "Line (as it was)",
    ])
}
