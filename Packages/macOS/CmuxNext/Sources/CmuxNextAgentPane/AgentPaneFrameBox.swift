import Foundation
import CmuxNextCompat

/// The decided frame, under its own lock (``AgentPaneTransport/FrameBox``). The main actor never reads it;
/// the off-main stages of its step get only what the lock hands out: the encoded text, or a yes or no.
nonisolated final class AgentPaneFrameBox: Sendable {
    private let frame: Mutex<[String: Any]>
    /// How many times the box parsed JSON text after it was made (RFD 0191 step 4: the page
    /// frame is parsed once, before the box; only the path check's rewrite parses again).
    private let parses = Atomic<Int>(0)

    init(_ object: sending [String: Any]) { frame = Mutex(object) }

    /// The parses counted in ``parses``, for tests and benches.
    var parseCount: Int { parses.load(ordering: .relaxed) }

    /// The frame's fresh serialization, with `id` set when given; nil when it does not encode.
    func encoded(id: Int?) -> String? {
        frame.withLock { object in
            var copy = object
            if let id { copy["id"] = id }
            return AcpmuxRequestIds.encode(copy)
        }
    }

    /// Replaces the frame with the parse of `text`; false when `text` is not one JSON object.
    func replace(withJSON text: String) -> Bool {
        parses.add(1, ordering: .relaxed)
        return frame.withLock { object in
            guard let parsed = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return false }
            object = parsed
            return true
        }
    }

    /// `body` over a param of the frame that is not null (a question's `answers` or
    /// `annotations`, a group's `revision`), read in place under the lock: no encode and re-parse.
    func withParam<R: Sendable>(_ key: String, _ body: @Sendable (Any?) -> R) -> R {
        frame.withLock { object in
            let value = (object["params"] as? [String: Any])?[key]
            return body(value.flatMap { $0 is NSNull ? nil : $0 })
        }
    }

    /// `body` over the frame itself, changed in place under the lock (the prompt relay's
    /// promptId): no encode and re-parse. `body` must not touch this box.
    func withFrame<R: Sendable>(_ body: @Sendable (inout [String: Any]) -> R) -> R {
        frame.withLock { object in body(&object) }
    }

    /// Frees a large frame here, off the main thread.
    func free() { frame.withLock { $0 = [:] } }

    /// A string param of the frame (after the folder check made folders canonical).
    func param(_ key: String) -> String? {
        frame.withLock { (($0["params"] as? [String: Any])?[key] as? String) }
    }

    /// Adds the decision proof (`_meta.acpmux`) of a relayed allow: the person's
    /// (`personDecision`), or this Mac's signed one-time allow for a peer's prompt
    /// (`approverDecision`, acpmux `hub/mac_approvers.rs`).
    func setDecision(nonce: String, proof: some Sendable, field: String = "personDecision") {
        setAcpmuxMeta(["decisionNonce": nonce, field: proof])
    }

    /// Whether the frame's `_meta.acpmux` has `key`.
    func hasAcpmuxMeta(_ key: String) -> Bool {
        frame.withLock { ((($0["params"] as? [String: Any])?["_meta"] as? [String: Any])?["acpmux"] as? [String: Any])?[key] != nil }
    }

    /// Sets `key` of the frame's `_meta.acpmux`.
    func setAcpmuxMeta(_ key: String, _ value: some Sendable) { setAcpmuxMeta([key: value]) }

    private func setAcpmuxMeta(_ values: [String: any Sendable]) {
        frame.withLock { object in
            var params = object["params"] as? [String: Any] ?? [:]
            var meta = params["_meta"] as? [String: Any] ?? [:]
            var acpmux = meta["acpmux"] as? [String: Any] ?? [:]
            for (key, value) in values { acpmux[key] = value }
            meta["acpmux"] = acpmux
            params["_meta"] = meta
            object["params"] = params
        }
    }

    /// Sets a string param of the frame.
    func setParam(_ key: String, _ value: String) {
        frame.withLock { object in
            var params = object["params"] as? [String: Any] ?? [:]
            params[key] = value
            object["params"] = params
        }
    }
}
