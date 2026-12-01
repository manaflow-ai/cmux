import CmuxNextCloud
import Foundation

// The move card's bridging steps (Leo, 2026-12-01: "we ought to do that as the bridging steps"): the work that carries a chat
// across reports its own progress into the running step, and Rust's `moves/place/bridge.rs` keeps one row per phase.
extension CloudPlaceFlows {
    /// A progress line of the work that carries the chat across (the folder copy's, `cmux link seed push`), inside the running
    /// `step`: the card draws it as that step's bridging steps (Rust's `place::bridge`). The reader hands on at most four a second.
    public func bridge(_ session: String?, _ step: String, _ progress: SeedProgress) {
        guard let session, let encoded = try? JSONEncoder().encode(progress),
              // main-actor-ok: one progress line, a dozen scalars, at most four a second.
              let line = try? JSONSerialization.jsonObject(with: encoded) else { return }
        _ = report(session, ["event": "bridge", "step": step, "progress": line, "atMs": nowMs])
    }
}
