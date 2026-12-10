import QuartzCore

/// The open `CATransaction`'s completion, run on the main actor: the seam where Core Animation's callback comes
/// back to the sidebar's main-actor code.
@MainActor enum CommitCompletion {
    /// Runs `completion` when every animation added in the open transaction has finished or been removed.
    static func set(_ completion: @escaping @MainActor () -> Void) {
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { completion() } } // main-proof: CATransaction.h: the completion block is called on the main thread
    }
}
