#if os(iOS)
import CmuxMobileLinkFFI
import Foundation

/// What a transcript means, as `cmux-voice-command` (Rust) answered it.
enum VoiceMeaning: Hashable, Sendable {
    case run(VoiceRequest, rest: String?)
    case choose([VoiceRequest])
    /// Voice never does this; the word heard ("delete").
    case refused(String)
    case unknown
    case empty
}

/// Sends the transcript and what the screen offers to the shared matcher and reads its answer.
struct VoiceUnderstanding: Sendable {
    /// The matcher (`voice_command_resolve`): transcript and catalog JSON in, outcome JSON out.
    var resolve: @Sendable (String, String) -> String = { voiceCommandResolve(transcript: $0, catalogJson: $1) }

    func meaning(of transcript: String, offers: VoiceOffers) -> VoiceMeaning {
        guard let catalog = try? JSONEncoder().encode(Catalog(offers)),
              let answer = try? JSONDecoder().decode(Answer.self, from: Data(resolve(transcript, String(decoding: catalog, as: UTF8.self)).utf8))
        else { return .unknown }
        switch answer.kind {
        case "run":
            guard let request = request(answer.action, answer.arguments, offers) else { return .unknown }
            return .run(request, rest: answer.rest)
        case "choose":
            let requests = (answer.candidates ?? []).compactMap { request($0.action, $0.arguments, offers) }
            // A choice is between names: two commands without one would be two blank rows.
            return requests.isEmpty || requests.contains { $0.target == nil } ? .unknown : .choose(requests)
        case "refused": return .refused(answer.word ?? "")
        case "empty": return .empty
        default: return .unknown
        }
    }

    /// The command an answer names, only when the screen offered it: the allowlist is checked on the way
    /// back too, so an answer outside it is no command.
    private func request(_ action: String?, _ arguments: [String: Argument]?, _ offers: VoiceOffers) -> VoiceRequest? {
        guard let command = action.flatMap(VoiceCommand.init(rawValue:)), offers.commands.contains(command) else { return nil }
        var request = VoiceRequest(command)
        for (slot, argument) in arguments ?? [:] {
            switch argument.type {
            case "number": request.number = argument.value?.number
            case "text": request.text = argument.value?.text
            default:
                guard let named = VoiceSlot(rawValue: slot).flatMap({ offers.named[$0] })?.first(where: { $0.id == argument.id }) else { return nil }
                if slot == VoiceSlot.workspace.rawValue, command == .openTabElsewhere { request.workspace = named } else { request.target = named }
            }
        }
        return request
    }

    private struct Catalog: Encodable {
        struct Action: Encodable {
            var id: String
            var phrases: [String]
            var priority: Int
        }
        var actions: [Action]
        var entities: [String: [VoiceNamed]]

        init(_ offers: VoiceOffers) {
            actions = VoiceCommand.allCases.filter(offers.commands.contains).map {
                Action(id: $0.rawValue, phrases: $0.phrases, priority: $0.priority)
            }
            entities = Dictionary(uniqueKeysWithValues: offers.named.map { ($0.key.rawValue, $0.value) })
        }
    }

    private struct Argument: Decodable {
        struct Value: Decodable {
            var number: Int?
            var text: String?
            init(from decoder: any Decoder) throws {
                let container = try decoder.singleValueContainer()
                number = try? container.decode(Int.self)
                text = try? container.decode(String.self)
            }
        }
        var type: String
        var id: String?
        var value: Value?
    }

    private struct Candidate: Decodable {
        var action: String?
        var arguments: [String: Argument]?
    }

    private struct Answer: Decodable {
        var kind: String
        var action: String?
        var arguments: [String: Argument]?
        var rest: String?
        var candidates: [Candidate]?
        var word: String?
    }
}
#endif
