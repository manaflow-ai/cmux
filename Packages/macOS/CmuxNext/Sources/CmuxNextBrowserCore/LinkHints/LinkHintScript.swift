public import CmuxNextCompat
import Foundation

public typealias LinkHintSession = CmuxNextCompat.LinkHintSession
public typealias LinkHintTarget = CmuxNextCompat.LinkHintTarget
public typealias LinkHintPendingKeys = CmuxNextCompat.LinkHintPendingKeys
public typealias LinkHintSeenKeys = CmuxNextCompat.LinkHintSeenKeys
public typealias LinkHintReplays = CmuxNextCompat.LinkHintReplays

public nonisolated extension LinkHintSession {
    /// ``focusScript``'s answer (whether a text field has the keyboard), or targets.
    private struct Answer: Decodable {
        var editing: Bool?
        var targets: [LinkHintTarget]?
    }

    /// The answer of ``focusScript``, or of ``collectScript`` (targets only: not editing).
    private static func answer(from value: BrowserJSValue) -> Answer? {
        guard case .string(let json) = value else { return nil }
        let data = Data(json.utf8)
        return (try? JSONCoders.decode(Answer.self, from: data)) ?? (try? JSONCoders.decode([LinkHintTarget].self, from: data)).map { Answer(editing: nil, targets: $0) }
    }

    /// Whether the page said a text field has the keyboard.
    package static func editing(from value: BrowserJSValue) -> Bool { answer(from: value)?.editing == true }

    /// The targets the collect script returned; empty when it returned
    /// anything else.
    package static func targets(from value: BrowserJSValue) -> [LinkHintTarget] { answer(from: value)?.targets ?? [] }
}
