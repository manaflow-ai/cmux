import Foundation

// A page's camera and microphone in the Screen Sharing helper (`BrowserPromptKind.helperDeviceOff`;
// CEFPageCapture+Devices). `helper` is the helper's name as System Settings lists it ("cmux NIGHTLY Helper").
extension Strings {
    /// Why the helper cannot open `device` for `origin`, a page cmux allowed it.
    static func helperDeviceOff(helper: String, device: BrowserHelperDevice, reason: BrowserHelperDeviceOff, origin: String) -> String {
        switch reason {
        case .denied: helperDeviceDenied(helper: helper, device: device, origin: origin)
        case .notRunning: helperDeviceNotRunning(helper: helper, device: device, origin: origin)
        }
    }

    private static func helperDeviceDenied(helper: String, device: BrowserHelperDevice, origin: String) -> String {
        switch device {
        case .camera:
            String(localized: "browser.devices.helperCameraDenied",
                   defaultValue: "\(origin) can’t use your camera: Camera access is off for \(helper). Turn on \(helper) in System Settings › Privacy & Security › Camera.",
                   bundle: .localizedModule)
        case .microphone:
            String(localized: "browser.devices.helperMicrophoneDenied",
                   defaultValue: "\(origin) can’t use your microphone: Microphone access is off for \(helper). Turn on \(helper) in System Settings › Privacy & Security › Microphone.",
                   bundle: .localizedModule)
        case .cameraAndMicrophone:
            String(localized: "browser.devices.helperCameraAndMicrophoneDenied",
                   defaultValue: "\(origin) can’t use your camera and microphone: Camera and Microphone access are off for \(helper). Turn on \(helper) under Camera and under Microphone in System Settings › Privacy & Security.",
                   bundle: .localizedModule)
        }
    }

    private static func helperDeviceNotRunning(helper: String, device: BrowserHelperDevice, origin: String) -> String {
        switch device {
        case .camera:
            String(localized: "browser.devices.helperCameraNotRunning", defaultValue: "\(origin) can’t use your camera: \(helper) didn’t start.",
                   bundle: .localizedModule)
        case .microphone:
            String(localized: "browser.devices.helperMicrophoneNotRunning",
                   defaultValue: "\(origin) can’t use your microphone: \(helper) didn’t start.", bundle: .localizedModule)
        case .cameraAndMicrophone:
            String(localized: "browser.devices.helperCameraAndMicrophoneNotRunning",
                   defaultValue: "\(origin) can’t use your camera and microphone: \(helper) didn’t start.", bundle: .localizedModule)
        }
    }
}
