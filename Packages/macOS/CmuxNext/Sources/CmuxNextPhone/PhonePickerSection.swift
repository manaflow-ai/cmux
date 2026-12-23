import Foundation

/// The phone tab's picker, grouped (owner 2026-12-14: three "iPhone · iOS … · Device" lines and a simulator named
/// after a task read as one list of look-alikes): real phones first under "Devices", then simulators and emulators
/// under "Simulators", each line naming the model when the phone's own name doesn't.
struct PhonePickerSection: Equatable {
    /// Nil when only one kind of phone is listed (a header over a single group says nothing).
    let header: String?
    let devices: [PhoneDevice]

    static func sections(_ devices: [PhoneDevice]) -> [PhonePickerSection] {
        let isReal = { (device: PhoneDevice) in device.mode == .device || device.mode == .androidDevice }
        let real = devices.filter(isReal)
        let other = devices.filter { !isReal($0) }
        guard !real.isEmpty, !other.isEmpty else { return [PhonePickerSection(header: nil, devices: real + other)] }
        return [PhonePickerSection(header: PhoneStrings.realPhones, devices: real),
                PhonePickerSection(header: PhoneStrings.simulators, devices: other)]
    }
}

extension PhoneDevice {
    /// "iPhone 16 Plus · iOS 27.2" for a phone still called "iPhone", "Aziz · iPhone 17 Pro Max · iOS 26.4.2" for a
    /// named one, and the name alone when it already says the model.
    var pickerTitle: String {
        let generic = name == "iPhone" || name == "iPad" || model.hasPrefix(name)
        let label: [String] = if name == model || name.localizedCaseInsensitiveContains(model) {
            [name]
        } else if generic {
            [model]
        } else {
            [name, model]
        }
        return (label + [osVersion]).joined(separator: " · ")
    }
}
