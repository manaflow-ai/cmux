/// Cable's setup steps, in the order the person does them (`connection::CableStep`).
public enum IPhoneCableStep: String, Sendable, Hashable, Codable, CaseIterable {
    case xcode, trust, developerMode, developerTools
}
