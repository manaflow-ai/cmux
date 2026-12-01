internal import CCmuxHomeFFI
import Foundation

/// The hidden chat pages' rules in Rust (cmux-home-rules `chat_pages.hidden_*`): which page stays,
/// and when each freezes or goes. A failure (the linked library without the op, a reply that does not
/// decode) stops a debug build and returns `fallback` in a release one.
enum ChatPagesRules {
    nonisolated static func call<In: Encodable, Out: Decodable>(_ op: String, _ input: In, fallback: @autoclosure () -> Out) -> Out {
        guard let request = try? JSONEncoder().encode(input) else {
            assertionFailure("chat_pages.\(op): request does not encode")
            return fallback()
        }
        var out = CmuxHomeBytes(ptr: nil, len: 0)
        let status: Int32 = "chat_pages.\(op)".withCString { name in
            request.withUnsafeBytes { raw in
                cmux_home_call(name, raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count, &out)
            }
        }
        defer { cmux_home_bytes_free(out) }
        guard status == CMUX_HOME_OK, let pointer = out.ptr,
              let reply = try? JSONDecoder().decode(Out.self, from: Data(bytes: pointer, count: out.len)) else {
            assertionFailure("chat_pages.\(op): status \(status), no reply")
            return fallback()
        }
        return reply
    }

    nonisolated struct Keeps: Encodable {
        var settingEnabled = false
        var excessNewTab = false
        var heldAwake = false
        var may = false
        var pairedFace = false
        var pinned = false
        var includesPinned = false
        var turnsKnown = false
        var busy = false
    }

    /// `HibernationPlanner.Exemption` for the raw value Rust names, nil for none.
    private static func exemption(_ name: String?) -> HibernationPlanner.Exemption? {
        name.flatMap(HibernationPlanner.Exemption.init(rawValue:))
    }

    static func keepsPage(_ facts: Keeps) -> HibernationPlanner.Exemption? {
        exemption(call("hidden_keeps_page", facts, fallback: String?.some("keeps_state")))
    }

    static func keepsAwake(_ facts: Keeps) -> HibernationPlanner.Exemption? {
        exemption(call("hidden_keeps_awake", facts, fallback: String?.some("disabled")))
    }

    nonisolated struct ThresholdRequest: Encodable {
        var idleWait: Double
        var idleReleaseUnderWarning: Double
        var minimumHidden: Double
        var pressure: String
        var settingThreshold: Double?
    }

    nonisolated struct Threshold: Decodable { var idle: Double; var chat: Double }

    static func threshold(_ request: ThresholdRequest) -> Threshold {
        call("hidden_chat_threshold", request, fallback: Threshold(idle: request.idleWait, chat: request.idleWait))
    }

    nonisolated struct ReleasePage: Encodable {
        var key: String
        var hiddenFor: Double
        var retryIn: Double?
        var workspaceDue: Bool
        var archived: Bool
        var excessNewTab: Bool
        var keptOnScreen: Bool
    }

    nonisolated struct ReleaseRequest: Encodable {
        var pages: [ReleasePage]
        var chatThreshold: Double
        var minimumHidden: Double
        var warmHidden: Int
        var onScreenRecheck: Double
    }

    nonisolated struct ReleasePlan: Decodable {
        var release: [String]
        var clearRetry: [String]
        var next: Double?
    }

    static func planRelease(_ request: ReleaseRequest) -> ReleasePlan {
        call("hidden_plan_release", request, fallback: ReleasePlan(release: [], clearRetry: [], next: nil))
    }

    nonisolated struct BeginRequest: Encodable {
        var hidden: Double
        var forWorkspace: Bool
        var newTab: Bool
        var archived: Bool
        var settingThreshold: Double?
        var minimumHidden: Double
        var discardsAutomatically: Bool
        var pressure: String
    }

    nonisolated struct Begun: Decodable { var hiddenFor: Int; var cause: String; var requiresFrame: Bool }

    static func beginRelease(_ request: BeginRequest) -> Begun {
        call("hidden_begin_release", request, fallback: Begun(hiddenFor: Int(request.hidden), cause: "timeout", requiresFrame: false))
    }

    nonisolated struct FreezePage: Encodable {
        var id: String
        var hiddenFor: Double
        var awakeFor: Double?
        var keptOnScreen: Bool
        var controlMissing: Bool
    }

    nonisolated struct FreezeRequest: Encodable {
        var pages: [FreezePage]
        var threshold: Double
        var onScreenRecheck: Double
    }

    nonisolated struct FreezePlan: Decodable { var freeze: [String]; var next: Double? }

    static func planFreeze(_ request: FreezeRequest) -> FreezePlan {
        call("hidden_plan_freeze", request, fallback: FreezePlan(freeze: [], next: nil))
    }
}
