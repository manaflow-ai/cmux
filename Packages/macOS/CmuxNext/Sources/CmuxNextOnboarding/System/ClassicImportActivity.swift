public import Observation

/// Shared by the migration runner and sidebar, independent of the confirmation UI.
@MainActor @Observable
public final class ClassicImportActivity {
    public enum Stage: Equatable {
        case preparing
        case restoring(Double)
    }

    public var stage: Stage?

    public init() {}
}
