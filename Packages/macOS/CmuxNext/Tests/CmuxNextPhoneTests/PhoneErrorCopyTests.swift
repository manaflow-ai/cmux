import Foundation
import Testing
@testable import CmuxNextPhone

/// People see one short sentence that says what to do; the raw tool output never reaches the phone tab.
@Suite struct PhoneErrorCopyTests {
    /// The owner's screenshot (2026-12-10): devicectl's CoreDevice 4016 on a locked phone.
    static let locked = """
        ERROR: The device is not able to fulfill the requested usage assertion requirements. \
        (com.apple.dt.CoreDeviceError error 4016 (0xFB0))
               RequestedDeviceStates = (
                   unlocked
               )
        """

    @Test func aLockedPhonesScreenshotSaysToUnlockIt() {
        let error = PhoneError.commandFailed(command: "devicectl screenshot", status: 1, stderr: Self.locked)
        let sentence = PhoneErrorCopy.sentence(error)
        #expect(sentence == "Unlock the iPhone and keep it connected to take a screenshot.")
        #expect(!sentence.contains("\n"))
        #expect(error.description.contains("4016"), "agents and logs keep the detail")
    }

    @Test func otherDevicectlFailuresAreOneShortSentence() {
        #expect(PhoneErrorCopy.sentence(PhoneError.commandFailed(command: "devicectl screenshot", status: 1, stderr: "ERROR: timed out\n(...)"))
            == "Couldn’t take a screenshot of the iPhone.")
        #expect(PhoneErrorCopy.sentence(PhoneError.commandFailed(command: "devicectl list", status: 1, stderr: "x"))
            == "Couldn’t reach the iPhone. Check that it’s connected.")
    }

    @Test func everyErrorIsShortAndOneLine() {
        let errors: [PhoneError] = [
            .unknownDevice("sim:X"), .unsupported(mode: .device, what: "touch"),
            .commandFailed(command: "simctl boot", status: 149, stderr: "Unable to boot\nlong\ntrace"),
            .notRecording, .alreadyRecording, .notRunning("emu"), .missingTool(.xcode), .missingTool(.androidSDK),
            .outsideScreen, .unreadable(what: "x"), .driverNotReady(kind: .xctest, why: .needsSetup("Turn on Developer Mode")),
            .iPhoneUseDenied(code: "iphone_use_off", message: "off"), .stoppedByPerson, .timedOut(what: "a tap"),
        ]
        for error in errors {
            let sentence = PhoneErrorCopy.sentence(error)
            #expect(!sentence.isEmpty && !sentence.contains("\n") && sentence.count <= 80, "\(error): \(sentence)")
        }
    }

    /// A helper's refusal or another raw error (multi-line, with the daemon's detail) never reaches the tab as is.
    @Test func helperRefusalsAndRawErrorsAreOneSentence() {
        let raw: [any Error] = [
            BluetoothHostError.parse("remote host refused: failed: bluetoothd refused the HID record\n  domain = CBErrorDomain\n  code = 8"),
            MirroringHostError.parse("permission: Screen Recording permission is not granted to cmux Remote"),
            NSError(domain: "com.apple.dt.CoreDeviceError", code: 4016, userInfo: [NSLocalizedDescriptionKey: Self.locked]),
        ]
        for error in raw {
            let sentence = PhoneErrorCopy.sentence(error)
            #expect(sentence == PhoneStrings.errorGeneric)
            #expect(!sentence.contains("\n") && !sentence.contains("4016") && !sentence.contains("CBErrorDomain"))
        }
        // A driver that is not ready says to set it up, never its helper's text.
        let notReady = PhoneError.driverNotReady(kind: .bluetooth, why: .needsSetup(BluetoothStrings.permission))
        #expect(PhoneErrorCopy.sentence(notReady) == PhoneStrings.errorDriverSetup)
    }

    @Test func unlockWordsAreRecognized() {
        #expect(PhoneErrorCopy.needsUnlock("The device is locked"))
        #expect(PhoneErrorCopy.needsUnlock("com.apple.dt.CoreDeviceError error 4016"))
        #expect(!PhoneErrorCopy.needsUnlock("Connection interrupted"))
    }
}
