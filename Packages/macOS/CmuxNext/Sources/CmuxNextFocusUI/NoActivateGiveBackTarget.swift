public import AppKit

/// Red side ref only (never merged): the give-back target as the product picks it before the fix, the app that was in
/// front, whatever it shows, so the fix's test compiles and runs against today's rule.
public nonisolated enum NoActivateGiveBackTarget {
    public static func choose(previous: pid_t?, windowOwners: [pid_t], me: pid_t, finder: pid_t?) -> pid_t? {
        previous
    }
}
