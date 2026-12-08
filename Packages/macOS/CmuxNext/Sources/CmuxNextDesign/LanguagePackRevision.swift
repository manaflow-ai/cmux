public import Observation

/// Counts language pack activations (`AppLanguageApplier`): the same language code now reads its
/// strings from a newly downloaded pack, so a document loaded before it asks for its locale table
/// again. The page host's pages get that call from `PageRegistry`; the agent pane's old host
/// (`agent.pageHost` off, the default) is no registered page and follows this instead.
@MainActor
@Observable
public final class LanguagePackRevision {
    public static let shared = LanguagePackRevision()

    /// Bumped once per activation; only its changes matter.
    public var count = 0

    public init() {}
}
