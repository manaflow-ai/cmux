import Foundation

extension DevSwitch {
    /// The age range iOS shares (CmuxMobileShell `AgeRangeSystem`): the real one, or a stand-in for each answer.
    public static let ageSignal = DevSwitch("age.signal", title: "Age Range", default: "system", [
        "system": "From iOS", "not-eligible": "No law applies", "under-13": "Under 13", "13-15": "13 to 15",
        "16-17": "16 to 17", "18-plus": "18 or older", "declined": "Declined", "unknown": "Unknown", "error": "Error",
    ])
}
