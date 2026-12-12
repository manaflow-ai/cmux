public import Foundation

extension WorkspaceGroupConfig {
    /// The key and entry for `directory` (nil: none), through `cache` when there is one, else matched now.
    public func entry(for directory: String?, through cache: EntryCache?, home: String = NSHomeDirectory()) -> (key: String, entry: Entry)? {
        if let cache { return cache.entry(for: directory, in: self, home: home) }
        return directory.flatMap { entry(for: $0, home: home) }
    }

    /// ``WorkspaceGroupConfig/entry(for:home:)`` remembered per folder, for the sidebar's structural pass
    /// (RFD 0226 section 5, item 4). The pass asks once per group on every structural change, and each
    /// uncached ask expands and matches every `byCwd` key. With the cache, a folder costs one dictionary
    /// lookup after its first ask; the rule match runs once per distinct folder per config.
    ///
    /// The key is the config itself (a handful of `byCwd` entries, never sized by the row count) and the
    /// home folder: a settings edit that changes `workspaceGroups` gives a different config, which clears
    /// every remembered answer, so a stale entry can never be returned.
    public final class EntryCache {
        /// One remembered answer: the matched key and entry, or nil when no key matches.
        private struct Answer {
            let match: (key: String, entry: Entry)?
        }

        private var config: WorkspaceGroupConfig?
        private var home: String?
        private var answers: [String: Answer] = [:]

        /// How many uncached rule matches ran (each one walks every `byCwd` key). The cost tests read it.
        public private(set) var matchCount = 0

        public init() {}

        /// The key and entry for a group whose anchor is in `directory`, as ``WorkspaceGroupConfig/entry(for:home:)``
        /// gives it for `config`.
        ///
        /// - Parameters:
        ///   - directory: The anchor's folder; nil has no entry and is not remembered.
        ///   - config: The live `workspaceGroups` settings.
        ///   - home: The home folder `~` stands for.
        public func entry(for directory: String?, in config: WorkspaceGroupConfig, home: String = NSHomeDirectory()) -> (key: String, entry: Entry)? {
            guard let directory, !config.byCwd.isEmpty else { return nil }
            if self.config != config || self.home != home {
                self.config = config
                self.home = home
                answers.removeAll(keepingCapacity: true)
            }
            if let answer = answers[directory] { return answer.match }
            matchCount += 1
            let match = config.entry(for: directory, home: home)
            answers[directory] = Answer(match: match)
            return match
        }

        /// The number of folders remembered for the current config.
        public var count: Int { answers.count }
    }
}
