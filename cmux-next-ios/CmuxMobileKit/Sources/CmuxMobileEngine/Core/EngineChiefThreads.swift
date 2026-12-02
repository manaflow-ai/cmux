#if os(iOS)
import Foundation

/// cmux: a thread a cmux Chief drives carries a tag `cmux.chief=<id>`. Such a thread is never
/// listed on the phone, and its children (subagents, side chats, workflow steps, delegated
/// tasks) follow it. The same rule as the engine's web client
/// (`engine/packages/client-runtime/src/state/threadTagFilter.ts`, `isChiefThread` and
/// `hiddenThreadKeys`); the phone has no user tag filter, so only the Chief rule applies.
public struct EngineThreadVisibility: Codable, Equatable, Hashable, Sendable {
    public static let chiefTagPrefix = "cmux.chief="

    /// A tag, after trimming whitespace, starts with `cmux.chief=` (case-sensitive).
    public var isChief: Bool
    /// The environment of the thread this one takes its visibility from; nil is its own.
    public var parentEnvironmentID: String?
    /// The thread this one takes its visibility from, if any.
    public var parentThreadID: String?

    public init(isChief: Bool = false, parentEnvironmentID: String? = nil, parentThreadID: String? = nil) {
        self.isChief = isChief
        self.parentEnvironmentID = parentEnvironmentID
        self.parentThreadID = parentThreadID
    }

    /// Reads a thread shell's wire object (`tags`, `lineage`, `delegatedFrom`).
    public init(thread raw: JSONValue) {
        let tags = raw["tags"]?.v2Array?.compactMap(\.stringValue) ?? []
        isChief = tags.contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(Self.chiefTagPrefix)
        }
        let lineage = raw["lineage"]
        // `isListedThreadLineage`: subagents, side chats and workflow steps are not listed.
        let listed = lineage?["relationshipToParent"]?.stringValue != "subagent"
            && lineage?["sideChat"]?.boolValue != true
            && lineage?["workflowStep"]?.boolValue != true
        if !listed, let parent = lineage?["parentThreadId"]?.stringValue {
            parentEnvironmentID = nil
            parentThreadID = parent
        } else if let delegated = raw["delegatedFrom"], let thread = delegated["threadId"]?.stringValue {
            parentEnvironmentID = delegated["environmentId"]?.stringValue
            parentThreadID = thread
        } else {
            parentEnvironmentID = nil
            parentThreadID = nil
        }
    }

    /// The keys (`environmentID`, wire thread id) of the threads the rule hides. A child whose
    /// parent is not loaded stays listed, as on the web client while no tag filter is on.
    public static func hiddenKeys(_ threads: [(environmentID: String, wireID: String, visibility: EngineThreadVisibility?)]) -> Set<Key> {
        guard threads.contains(where: { $0.visibility?.isChief == true }) else { return [] }
        var byKey: [Key: EngineThreadVisibility] = [:]
        for thread in threads {
            byKey[Key(environmentID: thread.environmentID, wireID: thread.wireID)] = thread.visibility ?? EngineThreadVisibility()
        }
        var known: [Key: Bool] = [:]
        func isHidden(_ key: Key) -> Bool {
            if let answer = known[key] { return answer }
            guard let facts = byKey[key] else { return false }
            if facts.isChief {
                known[key] = true
                return true
            }
            guard let parentID = facts.parentThreadID else {
                known[key] = false
                return false
            }
            let parent = Key(environmentID: facts.parentEnvironmentID ?? key.environmentID, wireID: parentID)
            guard byKey.keys.contains(parent) else {
                known[key] = false
                return false
            }
            // Seed before following the parent so a malformed cycle ends listed.
            known[key] = false
            let hidden = isHidden(parent)
            known[key] = hidden
            return hidden
        }
        return Set(byKey.keys.filter(isHidden))
    }

    public struct Key: Hashable, Sendable {
        public let environmentID: String
        public let wireID: String
    }
}
#endif
