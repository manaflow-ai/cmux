import CmuxNextHomeModel

// The Computer tab's screen note, from Rust's `chief_settings.computerNote`.
extension HomeChiefComputerSection {
    /// The note on the screen and its sleeping face for `state`. Rust's `chief_settings.computerNote`.
    static func note(for state: HomeChiefComputer.State, hasImage: Bool, feedLive: Bool) -> NoteReply {
        let wire: String = switch state {
        case .live: "live"
        case .unavailable: "unavailable"
        case .asleep: "asleep"
        case .waking: "waking"
        }
        let request = NoteRequest(state: wire, hasImage: hasImage, feedLive: feedLive, strings: .init(
            connecting: HomeEngineStrings.computerConnecting, unavailable: HomeEngineStrings.computerUnavailable,
            asleep: HomeEngineStrings.computerAsleep, waking: HomeEngineStrings.computerWaking))
        return (try? HomeRules.call("chief_settings.computerNote", request))
            ?? NoteReply(note: nil, sleepFace: state == .asleep || state == .waking, awake: state == .waking)
    }

    fileprivate nonisolated struct NoteRequest: Encodable {
        struct Strings: Encodable {
            var connecting: String
            var unavailable: String
            var asleep: String
            var waking: String
        }
        var state: String
        var hasImage: Bool
        var feedLive: Bool
        var strings: Strings
    }

    nonisolated struct NoteReply: Decodable {
        var note: String?
        var sleepFace: Bool
        var awake: Bool
    }
}
