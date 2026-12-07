import Foundation

/// Result returned after the backend accepted account deletion.
public enum AccountDeletionResult: Equatable, Sendable {
    /// The account Worker accepted the deletion (`deletionScheduled`): the account is blocked at once and deleted
    /// in the seconds after the answer, the Stack user first. The app signs out as for a completed deletion.
    case scheduled
    /// Stack and cmux cleanup completed.
    case completed
    /// Stack account deletion completed, but the backend reported follow-up cmux cleanup needs support attention.
    case completedWithIncompleteServerCleanup
}
