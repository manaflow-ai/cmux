import Foundation

/// A machine's name as the chat page shows it: control characters dropped, at most 255 bytes, trimmed; nil when nothing is left.
public nonisolated struct AgentMachineDisplayName {
    public nonisolated init() {}
    public static func clean(_ name: String) -> String? {
        var result = ""
        for character in name where !character.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            guard result.utf8.count + String(character).utf8.count <= 255 else { break }
            result.append(character)
        }
        let trimmed = result.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }
}
