import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation

/// Reads the frames the transport hands the React page (DEBUG prototype, `CMUX_METAL_TRANSCRIPT=1`) for one chat's
/// records, off the main thread and in the order they came, and turns them into Metal transcript changes for the main
/// actor. The page asks acpmux for what it shows (`_acpmux/attach`, `_acpmux/events` pages, then live `_acpmux/event`,
/// `_acpmux/chunk` and `session/update`), so the Metal view draws the same records with no connection of its own.
///
/// A record older than the newest one held (a history page read after live records, or scroll-back) rebuilds the
/// items from every record held, in seq order.
actor AgentPaneMetalFeed {
    enum Change: Sendable {
        /// `kept`: the item whose disclosure the reader pressed, whose row stays where it is on screen.
        case ops([AgentPaneMetalRecords.Op], kept: String? = nil)
        case reset([TranscriptItem], images: [(String, String)])
    }

    /// What the reader takes, in order: a batch of the page's frames (with the chat's harness id, when the transport
    /// knows it), or the reader pressing a row's disclosure.
    enum Input: Sendable {
        case frames([String], session: String?, harness: String?)
        case toggle(String)
        /// A seed's chat (``expect(_:)``), and its kept tail read off the main thread (``seed(_:session:harness:)``).
        case expect(String)
        case seed(String, session: String, harness: String?)
        /// Resumed once every input before it was taken (``settled()``).
        case settled(CheckedContinuation<Void, Never>)
    }

    /// The inputs in arrival order: one reader drains them, so batches never overtake each other.
    private let batches: AsyncStream<Input>.Continuation
    /// A change, and the newest seq taken once it applies (an injected record goes after it, ``AgentPaneMetalInject``).
    private let apply: @Sendable (Change, Int) -> Void
    private var session: String?
    private var records: [Int: [String: Any]] = [:]
    private var newest = 0
    private var model = AgentPaneMetalRecords()
    /// `_acpmux/chunk` refs (acpmux chunk_deltas.rs): the whole chunk record each one repeats, and its seq and time.
    private var templates: [Int: [String: Any]] = [:]
    /// Another chat was switched to and none of its rows drew yet: the view keeps the last chat's until they do, or
    /// until a page of its records says it has none (a new chat).
    private var switching = false
    private var answered = false
    /// A reply in this batch changed which harnesses have a login command.
    private var loginsChanged = false
    /// The harnesses with a login in the newest health rows, and in the newest catalog.
    private var healthLogins: Set<String> = [], catalogLogins: Set<String> = []

    init(apply: @escaping @Sendable (Change, Int) -> Void) {
        self.apply = apply
        // concurrency-allow: lossless by design (a dropped batch would lose chat records); each batch is one the
        // transport already holds for the page, so this queue grows no faster than the page's own.
        let (stream, batches) = AsyncStream.makeStream(of: Input.self)
        self.batches = batches
        Task { [weak self] in
            for await input in stream {
                switch input {
                case .frames(let frames, let session, let harness):
                    await self?.process(frames, session: session, harness: harness)
                case .toggle(let id): await self?.flip(id)
                case .expect(let session): await self?.expecting(session)
                case .seed(let frame, let session, let harness): await self?.seeded(frame, session: session, harness: harness)
                case .settled(let done): done.resume()
                }
            }
        }
    }

    deinit { batches.finish() }

    nonisolated func take(_ frames: [String], session: String?, harness: String? = nil) {
        batches.yield(.frames(frames, session: session, harness: harness))
    }

    /// The chat a seed began for: its kept tail, read off the main thread, is taken only while no later seed came.
    nonisolated func expect(_ session: String) { batches.yield(.expect(session)) }

    /// Chat `session`'s kept tail as a page of records, unless another chat was seeded since it was asked for.
    nonisolated func seed(_ frame: String, session: String, harness: String?) {
        batches.yield(.seed(frame, session: session, harness: harness))
    }

    private var expected: String?
    private func expecting(_ session: String) { expected = session }
    private func seeded(_ frame: String, session: String, harness: String?) {
        guard expected == session else { return }
        process([frame], session: session, harness: harness)
    }

    /// Returns once every input given before this call was taken and its change applied.
    nonisolated func settled() async {
        await withCheckedContinuation { batches.yield(.settled($0)) }
    }

    /// A fold, tool row or edit card `id` opens or closes, after every frame already taken.
    nonisolated func toggle(_ id: String) { batches.yield(.toggle(id)) }

    private func flip(_ id: String) {
        let ops = model.toggle(id)
        // A flag's id names its item after the colon (`wrap:<id>`, `file:<id>`), before the card in it.
        let kept = model.items.contains { $0.id == id } ? id : id.split(separator: ":", maxSplits: 1).last
            .map { String($0.prefix { $0 != Character(MacAgentPaneMarks.field) }) }
        if !ops.isEmpty { apply(.ops(ops, kept: kept), newest) }
    }

    private func process(_ frames: [String], session: String?, harness: String?) {
        // A batch from before the pane knows its chat (`sessionId` nil while the page boots) is the same chat, not
        // another: resetting on it blanked the seeded view on a cold launch (verify 215a408f cold-launch).
        let session = session ?? self.session
        // Another chat: its records replace this one's in one reset once read, never an empty view first.
        if session != self.session {
            reset(session)
            switching = true
            answered = false
        }
        loginsChanged = false
        let before = newest
        var rebuild = switching
        // The chat's harness as the page names it (`summary.harness`), for a failure card's words.
        if let harness { model.harness = harness }
        var ops: [AgentPaneMetalRecords.Op] = []
        for frame in frames {
            for record in frameRecords(frame) where (record["sessionId"] as? String).map({ $0 == session }) ?? true {
                guard let seq = record["seq"] as? Int, records[seq] == nil else { continue }
                records[seq] = record
                if seq > newest, !rebuild {
                    newest = seq
                    let taken = model.take(record)
                    if taken.contains(where: { if case .rebuild = $0 { true } else { false } }) { rebuild = true }
                    ops += taken
                } else {
                    newest = max(newest, seq)
                    rebuild = true
                }
            }
        }
        if loginsChanged, !records.isEmpty { rebuild = true }
        if rebuild {
            let logins = model.logins
            model = AgentPaneMetalRecords(opened: model.opened, harness: model.harness, dayWords: model.dayWords)
            model.logins = logins
            var images: [(String, String)] = []
            for (_, record) in records.sorted(by: { $0.key < $1.key }) {
                for case .image(let id, let data) in model.take(record) { images.append((id, data)) }
            }
            // The verifier's cold launch (215a408f): the window opened on another chat, the pane then switched to
            // the reader's; an empty reset in between drew the Metal half blank for 0.7 s.
            guard !(switching && model.items.isEmpty && !answered) else { return }
            switching = false
            apply(.reset(model.items, images: images), newest)
        } else if !ops.isEmpty || newest != before {
            // A record that draws nothing (a usage or mode update) still moves the newest seq: an injected record
            // goes after it, not onto its seq, which the page and this feed both skip (verify on 558bb23 r-tool:
            // the table turn's prompt and start were dropped, so "Ran ps -e" hung 179 under the last footer).
            apply(.ops(ops), newest)
        }
    }

    /// Forgets the chat's records for `session`'s; the caller applies the rebuilt items (one reset, no blank).
    private func reset(_ session: String?) {
        self.session = session
        records = [:]
        templates = [:]
        newest = 0
        // Another chat's harness is not this one's: it comes with this chat's first batch (the tail's summary, the
        // transport) or its records (verify on 7ca739a: a switch drew "The agent's credentials" a frame early).
        let logins = model.logins
        model = AgentPaneMetalRecords(harness: nil, dayWords: model.dayWords)
        model.logins = logins
    }

    /// A kept tail's packed run of text chunks (webviews `tailCache.ts` `packStreamed`: one record at the run's last
    /// seq, its texts joined, `chunks` `[seq, at, UTF-16 length]` each) as the records it packed, so the page's own
    /// copies of them later are the same seqs, not new ones.
    private static func unpacked(_ record: [String: Any]) -> [[String: Any]] {
        guard let chunks = record["chunks"] as? [[Any]],
              var msg = record["msg"] as? [String: Any], var params = msg["params"] as? [String: Any],
              var update = params["update"] as? [String: Any], var content = update["content"] as? [String: Any],
              let text = content["text"] as? String else { return [record] }
        let units = Array(text.utf16)
        var at = 0
        var out: [[String: Any]] = []
        for chunk in chunks {
            guard chunk.count == 3, let seq = (chunk[0] as? NSNumber)?.intValue, let length = (chunk[2] as? NSNumber)?.intValue
            else { return [record] }
            let end = min(units.count, at + length)
            content["text"] = String(decoding: units[at..<end], as: UTF16.self)
            update["content"] = content
            params["update"] = update
            msg["params"] = params
            var one = record
            one.removeValue(forKey: "chunks")
            one["seq"] = seq
            one["at"] = chunk[1]
            one["msg"] = msg
            out.append(one)
            at = end
        }
        return out
    }

    /// The session records one page frame carries.
    private func frameRecords(_ frame: String) -> [[String: Any]] {
        // A page of no records (a new chat's history) carries no seq. A harness list or health reply carries neither:
        // it is read for its login commands (verify on 7ca739a: the health reply never passed this filter, so a
        // refused credential's card had no Sign in again).
        guard frame.contains("\"seq\"") || frame.contains("\"events\"") || frame.contains("\"harnesses\""),
              let object = try? JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any] else { return [] }
        let params = object["params"] as? [String: Any] ?? [:]
        switch object["method"] as? String {
        case "_acpmux/event":
            var record = params
            if let ref = record.removeValue(forKey: "chunkRef") as? Int { templates[ref] = record }
            return [record]
        case "_acpmux/chunk":
            guard let ref = params["ref"] as? Int, var record = templates[ref], let seq = params["seq"] as? Int,
                  let text = params["text"] as? String else { return [] }
            record["seq"] = seq
            var msg = record["msg"] as? [String: Any] ?? [:]
            var inner = msg["params"] as? [String: Any] ?? [:]
            var update = inner["update"] as? [String: Any] ?? [:]
            var content = update["content"] as? [String: Any] ?? [:]
            content["text"] = text
            update["content"] = content
            inner["update"] = update
            msg["params"] = inner
            record["msg"] = msg
            templates[ref] = record
            return [record]
        case "session/update":
            let meta = (params["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
            guard let seq = meta?["seq"] as? Int, let update = params["update"] as? [String: Any] else { return [] }
            return [["sessionId": params["sessionId"] ?? NSNull(), "seq": seq, "dir": "in",
                     "kind": update["sessionUpdate"] ?? "",
                     "msg": ["method": "session/update",
                             "params": ["update": update, "_meta": params["_meta"] ?? NSNull()] as [String: Any]] as [String: Any]]]
        case nil:
            // A reply to the page's `_acpmux/events` or `_acpmux/attach`: a page of the chat's records.
            let result = object["result"] as? [String: Any]
            if let agent = result?["agent"] as? String { model.harness = agent }
            if result?["events"] != nil { answered = true }
            // `_acpmux/harnesses` and `_acpmux/harness/health` replies: which harnesses have a login to run. A
            // change rebuilds, so a failure card already drawn gains or loses its Sign in again.
            // Health rows (`_acpmux/harness/health`: `harnesses`, every row, with `login`) and the catalog's entries
            // (`_acpmux/harnesses`: `catalog.harnesses`, with `auth.login`; its own `harnesses` is a map without one).
            // Each reply is the whole list, so it replaces what the last one said: React's `chatLoginCommand` reads
            // the newest health row, else the profile (verify at 534fcb5: a health check with no login took Sign in
            // again and Retry off React's card while Metal kept them).
            let catalog = (result?["catalog"] as? [String: Any])?["harnesses"] as? [[String: Any]]
            let health = result?["harnesses"] as? [[String: Any]]
            if health != nil || catalog != nil {
                func withLogin(_ entries: [[String: Any]]) -> Set<String> {
                    Set(entries.compactMap { entry in
                        let login = entry["login"] as? String ?? (entry["auth"] as? [String: Any])?["login"] as? String
                        return login?.trimmingCharacters(in: .whitespaces).isEmpty == false ? entry["id"] as? String : nil
                    })
                }
                if let health { healthLogins = withLogin(health) }
                if let catalog { catalogLogins = withLogin(catalog) }
                let logins = healthLogins.union(catalogLogins)
                if logins != model.logins { model.logins = logins; loginsChanged = true }
            }
            return (result?["events"] as? [[String: Any]] ?? []).flatMap(Self.unpacked)
        default:
            return []
        }
    }
}
