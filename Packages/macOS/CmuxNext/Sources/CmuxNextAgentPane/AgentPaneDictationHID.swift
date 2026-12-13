import Carbon.HIToolbox
import CmuxNextSettings
import CoreGraphics
import Foundation

/// Reliable HID event synthesis for ``AgentPaneDictationHandoff``: isolated `.privateState`
/// `CGEventSource`, device-dependent left/right modifier masks, pre-allocated release events,
/// `defer` cleanup, and latching Caps Lock transitions.
extension AgentPaneDictationHandoff {
    /// Synthesizes a keyboard trigger at `.cghidEventTap` using an isolated `.privateState` source,
    /// device-dependent modifier masks, pre-allocated release events, and `defer` cleanup so
    /// modifiers can never stick down.
    @MainActor
    static func sendKeyboardTrigger(
        _ trigger: Trigger,
        pace: @MainActor (Duration) async -> Void,
    ) async -> Bool {
        let source = CGEventSource(stateID: .privateState)
        switch trigger {
        case .url:
            return false
        case .chord(let keyCode, let modifiers):
            let modSequence: [(AgentPaneDictationShortcut.Modifiers, CGKeyCode, CGEventFlags)] = [
                (.command, CGKeyCode(kVK_Command), flagWithDeviceMask(.maskCommand, leftCommandDeviceMask)),
                (.control, CGKeyCode(kVK_Control), flagWithDeviceMask(.maskControl, leftControlDeviceMask)),
                (.option, CGKeyCode(kVK_Option), flagWithDeviceMask(.maskAlternate, leftOptionDeviceMask)),
                (.shift, CGKeyCode(kVK_Shift), flagWithDeviceMask(.maskShift, leftShiftDeviceMask)),
                (.function, CGKeyCode(kVK_Function), .maskSecondaryFn),
            ].filter { modifiers.contains($0.0) }
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
                return false
            }
            var held = CGEventFlags()
            var modDowns: [CGEvent] = []
            var modUps: [CGEvent] = []
            for (_, modKey, flag) in modSequence {
                held = CGEventFlags(rawValue: held.rawValue | flag.rawValue)
                guard let modDown = CGEvent(keyboardEventSource: source, virtualKey: modKey, keyDown: true) else {
                    return false
                }
                modDown.type = .flagsChanged
                modDown.flags = held
                modDowns.append(modDown)
            }
            var releaseFlags = held
            for (_, modKey, flag) in modSequence.reversed() {
                releaseFlags = CGEventFlags(rawValue: releaseFlags.rawValue & ~flag.rawValue)
                guard let modUp = CGEvent(keyboardEventSource: source, virtualKey: modKey, keyDown: false) else {
                    return false
                }
                modUp.type = .flagsChanged
                modUp.flags = releaseFlags
                modUps.append(modUp)
            }
            down.flags = held
            up.flags = held
            var postedMods = false
            defer {
                if postedMods {
                    for modUp in modUps { modUp.post(tap: .cghidEventTap) }
                }
            }
            for modDown in modDowns { modDown.post(tap: .cghidEventTap) }
            postedMods = true
            await pace(.milliseconds(15))
            down.post(tap: .cghidEventTap)
            await pace(.milliseconds(25))
            up.post(tap: .cghidEventTap)
            await pace(.milliseconds(10))
            return true
        case .bareModifier(let keyCode, let flag):
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
                return false
            }
            down.type = .flagsChanged
            down.flags = flag
            up.type = .flagsChanged
            up.flags = []
            down.post(tap: .cghidEventTap)
            defer { up.post(tap: .cghidEventTap) }
            await pace(.milliseconds(30))
            return true
        case .doubleTapModifier(let keyCode, let flag):
            for tap in 0..<2 {
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
                    return false
                }
                down.type = .flagsChanged
                down.flags = flag
                up.type = .flagsChanged
                up.flags = []
                var released = false
                down.post(tap: .cghidEventTap)
                defer { if !released { up.post(tap: .cghidEventTap) } }
                await pace(.milliseconds(25))
                up.post(tap: .cghidEventTap)
                released = true
                if tap == 0 { await pace(.milliseconds(65)) }
            }
            return true
        case .capsLockToggle:
            let currentlyOn = CGEventSource.flagsState(.hidSystemState).contains(.maskAlphaShift)
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_CapsLock), keyDown: !currentlyOn) else {
                return false
            }
            event.type = .flagsChanged
            event.flags = currentlyOn ? [] : .maskAlphaShift
            event.post(tap: .cghidEventTap)
            return true
        case .capsLockDoubleTap:
            guard let on = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_CapsLock), keyDown: true),
                  let off = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_CapsLock), keyDown: false) else {
                return false
            }
            on.type = .flagsChanged
            on.flags = .maskAlphaShift
            off.type = .flagsChanged
            off.flags = []
            on.post(tap: .cghidEventTap)
            defer { off.post(tap: .cghidEventTap) }
            await pace(.milliseconds(65))
            return true
        }
    }

    /// The virtual key of a key name ``AgentPaneDictationShortcut`` accepts (ANSI positions).
    nonisolated static func keyCode(_ key: String) -> CGKeyCode? {
        let named: [String: Int] = [
            "space": kVK_Space, "return": kVK_Return, "tab": kVK_Tab,
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
            "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
            "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
            "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7,
            "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12, "f13": kVK_F13,
            "f14": kVK_F14, "f15": kVK_F15, "f16": kVK_F16, "f17": kVK_F17, "f18": kVK_F18, "f19": kVK_F19,
        ]
        return named[key].map { CGKeyCode($0) }
    }
}
