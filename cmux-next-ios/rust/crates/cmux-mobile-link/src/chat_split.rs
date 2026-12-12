//! The chats on two acpmux connections: a shared one for every chat, and one for the chats on
//! screen (PROTOCOL.md "Lanes", `chat`). The phone's client still talks to one connection;
//! this module says which of the two each of its messages goes to, and what else must be said
//! when a chat moves between them.
//!
//! Why two: acpmux answers a connection in order, so on one connection a word of the open chat
//! waits behind whatever was written before it (another chat's rows, a megabyte reply). On a
//! connection of its own, on the link's `chat` lane, nothing but the open chat is ahead of it.
//!
//! # Handover
//!
//! acpmux numbers a session's records (`seq`), an `_acpmux/attach {sessionId, afterSeq}` on any
//! connection answers every record after `afterSeq` and then sends each new one, in order, and
//! the phone applies a record only when its `seq` is above the last one it applied. So a chat
//! moves without a lost, doubled or reordered record like this:
//!
//! 1. The chat opens: the client's own `_cmux/open_chats {sessionIds}` (the hint it sends the
//!    Mac's host when a chat gains its first reader or loses its last) names it, and the router
//!    reads that hint as it passes ([`Router::set_active`]). A chat that attaches after the hint
//!    is on the right connection at once. One that attached before it is named by
//!    [`Router::take_stranded`], and the client attaches it again from the last record it
//!    applied (what it already does after a lagged connection). [`Router::client`] sends that attach to the chats-on-screen connection and,
//!    behind it, an `_acpmux/detach` of the same session to the shared one.
//! 2. Until the detach lands, both connections carry the chat's records. Each is in order and
//!    without gaps from where it started, and the new one starts at or before the next record
//!    the phone needs, so "apply only `seq` above the last" yields each record once, in order
//!    ([`Cursor`], the rule as code, checked against random interleavings in the tests).
//! 3. The chat leaves the screen: `set_active` without it sends the detach to the
//!    chats-on-screen connection; the client attaches again and that attach goes to the shared
//!    connection, from the last record applied, as in step 1.
//!
//! A request for a session goes to the connection the session is on when it is sent; its answer
//! comes back on that connection whatever moved since, and the client matches answers by id, so
//! a move never strands a request. Requests this module adds (the `initialize` of the second
//! connection, the detaches) have string ids starting [`OWN_ID`]; the client's are numbers, so
//! their answers match nothing there and are dropped by it.
//!
//! Without the second connection (an older build of this crate on the other side changes
//! nothing here: any Mac serves a second `acpmux` channel) every message goes to the shared one.

use std::collections::BTreeSet;

use serde_json::{Value, json};

/// The connection a message goes to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum To {
    /// Every chat's connection, on the main stream.
    Shared,
    /// The chats-on-screen connection, on the `chat` lane.
    Own,
    /// The connection for large answers (a prompt's image), on the `body` lane.
    Body,
}

/// The prefix of the ids of requests this module sends by itself.
pub const OWN_ID: &str = "cmux-split-";

const ATTACH: &str = "_acpmux/attach";
const DETACH: &str = "_acpmux/detach";
const INITIALIZE: &str = "initialize";
/// The client's hint of which chats are open (cmux-mobile-host answers it; `acpmux_row_pace.rs`).
const OPEN_CHATS: &str = "_cmux/open_chats";
/// The reads whose answers are large bodies: an image a prompt sent, whole, as base64.
const BODY_READS: [&str; 1] = ["_acpmux/attachment"];

/// Which connection each client message goes to. Pure: the caller does the sending.
#[derive(Debug, Default)]
pub struct Router {
    /// The sessions on screen.
    active: BTreeSet<String>,
    /// The chats-on-screen connection is open.
    own: bool,
    /// The client's `initialize` params, said again on the second connection.
    initialize: Option<Value>,
    /// Sessions attached on the chats-on-screen connection.
    attached_own: BTreeSet<String>,
    /// The connection for large answers is open.
    body: bool,
    /// Sessions attached on the shared connection.
    attached_shared: BTreeSet<String>,
    /// Sessions detached from the chats-on-screen connection because they left the screen,
    /// until the client attaches them again (on the shared one) or is told to.
    moved_back: BTreeSet<String>,
    next_id: u64,
}

impl Router {
    pub fn new() -> Self {
        Self::default()
    }

    fn own_request(&mut self, method: &str, params: Value) -> Vec<u8> {
        self.next_id += 1;
        let id = format!("{OWN_ID}{}", self.next_id);
        json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}).to_string().into_bytes()
    }

    /// The chats-on-screen connection opened: it is initialized as the shared one was.
    pub fn own_opened(&mut self) -> Vec<(To, Vec<u8>)> {
        self.own = true;
        self.attached_own.clear();
        match self.initialize.clone() {
            Some(params) => vec![(To::Own, self.own_request(INITIALIZE, params))],
            None => Vec::new(),
        }
    }

    /// The chats-on-screen connection closed: everything goes to the shared one again. The
    /// client attaches its chats again as after any lagged connection.
    pub fn own_closed(&mut self) {
        self.own = false;
        self.attached_own.clear();
    }

    /// The connection for large answers opened: it is initialized as the shared one was.
    pub fn body_opened(&mut self) -> Vec<(To, Vec<u8>)> {
        self.body = true;
        match self.initialize.clone() {
            Some(params) => vec![(To::Body, self.own_request(INITIALIZE, params))],
            None => Vec::new(),
        }
    }

    /// The connection for large answers closed: those reads go to the shared one again. A
    /// read that was on its way fails there as on any closed connection, and the caller asks
    /// again.
    pub fn body_closed(&mut self) {
        self.body = false;
    }

    /// Whether large answers have a connection of their own.
    pub fn has_body(&self) -> bool {
        self.body
    }

    /// Whether the chats-on-screen connection is in use.
    pub fn has_own(&self) -> bool {
        self.own
    }

    /// The sessions on screen now. A session that left is detached from the chats-on-screen
    /// connection; the client attaches the sessions that moved again (module docs).
    pub fn set_active<I, S>(&mut self, sessions: I) -> Vec<(To, Vec<u8>)>
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        let next: BTreeSet<String> = sessions.into_iter().map(Into::into).collect();
        let left: Vec<String> = self.attached_own.difference(&next).cloned().collect();
        self.moved_back.extend(left.iter().cloned());
        self.active = next;
        let mut out = Vec::new();
        for session in left {
            self.attached_own.remove(&session);
            if self.own {
                out.push((To::Own, self.own_request(DETACH, json!({"sessionId": session}))));
            }
        }
        out
    }

    /// The sessions on the wrong connection now (each once): on screen but attached on the
    /// shared connection (they attached before the hint, or before the other connection
    /// opened), or off screen and detached from the other. The client attaches each again,
    /// which moves it.
    pub fn take_stranded(&mut self) -> Vec<String> {
        let mut moved = std::mem::take(&mut self.moved_back);
        if self.own {
            let stranded: Vec<String> = self.active.intersection(&self.attached_shared).cloned().collect();
            for session in stranded {
                // Named once: its next attach goes to its own connection.
                self.attached_shared.remove(&session);
                moved.insert(session);
            }
        }
        moved.into_iter().collect()
    }

    /// Whether `session` is on screen and its messages go to the chats-on-screen connection.
    pub fn is_own(&self, session: &str) -> bool {
        self.own && self.active.contains(session)
    }

    /// One whole message of the client's, with where it goes; an attach of a session on screen
    /// is followed by the detach of that session from the shared connection.
    pub fn client(&mut self, message: &[u8]) -> Vec<(To, Vec<u8>)> {
        let Ok(value) = serde_json::from_slice::<Value>(message) else {
            return vec![(To::Shared, message.to_vec())];
        };
        let method = value.get("method").and_then(Value::as_str).unwrap_or_default();
        if method == INITIALIZE {
            let params = value.get("params").cloned().unwrap_or_else(|| json!({}));
            self.initialize = Some(params.clone());
            let mut out = vec![(To::Shared, message.to_vec())];
            if self.own {
                out.push((To::Own, self.own_request(INITIALIZE, params.clone())));
            }
            if self.body {
                out.push((To::Body, self.own_request(INITIALIZE, params)));
            }
            return out;
        }
        if method == OPEN_CHATS {
            let sessions: Vec<String> = value
                .get("params")
                .and_then(|params| params.get("sessionIds"))
                .and_then(Value::as_array)
                .map(|ids| ids.iter().filter_map(Value::as_str).map(str::to_owned).collect())
                .unwrap_or_default();
            let mut out = self.set_active(sessions);
            out.push((To::Shared, message.to_vec()));
            return out;
        }
        // A large body never rides a connection that carries a chat's words, on screen or not.
        if self.body && BODY_READS.contains(&method) {
            return vec![(To::Body, message.to_vec())];
        }
        let session = value.get("params").and_then(|params| params.get("sessionId")).and_then(Value::as_str);
        let Some(session) = session.filter(|session| self.is_own(session)).map(str::to_owned) else {
            if let Some(session) = session {
                match method {
                    ATTACH => {
                        self.attached_shared.insert(session.to_owned());
                        self.moved_back.remove(session);
                    }
                    DETACH => {
                        self.attached_shared.remove(session);
                    }
                    _ => {}
                }
            }
            return vec![(To::Shared, message.to_vec())];
        };
        let mut out = vec![(To::Own, message.to_vec())];
        if method == ATTACH {
            self.attached_own.insert(session.clone());
            self.attached_shared.remove(&session);
            self.moved_back.remove(&session);
            out.push((To::Shared, self.own_request(DETACH, json!({"sessionId": session}))));
        }
        out
    }
}

/// The phone's rule for a session's records, as code: apply a record only when its `seq` is
/// above the last one applied. With two connections that each deliver the session's records in
/// order, this is what makes a handover exact.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Cursor {
    last: u64,
}

impl Cursor {
    pub fn at(last: u64) -> Self {
        Self { last }
    }

    /// The last `seq` applied.
    pub fn last(&self) -> u64 {
        self.last
    }

    /// Whether the record numbered `seq` is applied (and then is the last).
    pub fn admit(&mut self, seq: u64) -> bool {
        if seq <= self.last {
            return false;
        }
        self.last = seq;
        true
    }
}

/// The link's data chunk: a frame this long or longer may be one part of a longer message.
const CHUNK: usize = 16 * 1024;
/// The first byte of a compressed message (cmux-mobile-host `link_deflate.rs`).
const DEFLATE_MARKER: u8 = 0x00;
const DEFLATE_HEADER: usize = 9;
/// As the phone's own limit for one message.
const MAX_MESSAGE: usize = 64 << 20;

/// Joins the link's frames of one connection into whole messages, so the messages of two
/// connections can be handed to one reader without a part of one landing inside another.
///
/// A message is text (JSON) or an envelope (`0x00`, text length, deflate length, bytes). The
/// link cuts either into chunks of 16 KiB (an older Mac: 256 KiB). An envelope's header says
/// where it ends. Text ends at a frame shorter than a chunk, or at a full frame that completes
/// a JSON value.
#[derive(Debug, Default)]
pub struct Joiner {
    pending: Vec<u8>,
}

impl Joiner {
    /// The message `frame` completes, if any.
    pub fn push(&mut self, frame: &[u8]) -> Option<Vec<u8>> {
        if self.pending.is_empty() && frame.len() < CHUNK && frame.first() != Some(&DEFLATE_MARKER) {
            return Some(frame.to_vec());
        }
        self.pending.extend_from_slice(frame);
        let done = if self.pending.first() == Some(&DEFLATE_MARKER) {
            match self.pending.get(5..DEFLATE_HEADER).and_then(|bytes| <[u8; 4]>::try_from(bytes).ok()) {
                Some(length) => {
                    let whole =
                        DEFLATE_HEADER + usize::try_from(u32::from_be_bytes(length)).unwrap_or(usize::MAX);
                    self.pending.len() >= whole
                }
                None => false,
            }
        } else {
            frame.len() < CHUNK || self.whole_json()
        };
        (done || self.pending.len() > MAX_MESSAGE).then(|| std::mem::take(&mut self.pending))
    }

    fn whole_json(&self) -> bool {
        let ends = self.pending.iter().rev().find(|byte| !byte.is_ascii_whitespace());
        matches!(ends, Some(b'}' | b']'))
            && serde_json::from_slice::<serde::de::IgnoredAny>(&self.pending).is_ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rpc(id: u64, method: &str, session: Option<&str>) -> Vec<u8> {
        let params =
            session.map_or_else(|| json!({}), |session| json!({"sessionId": session, "afterSeq": 3}));
        json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}).to_string().into_bytes()
    }

    fn parsed(bytes: &[u8]) -> Value {
        serde_json::from_slice(bytes).unwrap()
    }

    #[test]
    fn without_a_second_connection_everything_is_shared() {
        let mut router = Router::new();
        assert!(router.set_active(["a"]).is_empty());
        for message in
            [rpc(1, INITIALIZE, None), rpc(2, ATTACH, Some("a")), rpc(3, "session/prompt", Some("a"))]
        {
            assert_eq!(router.client(&message), vec![(To::Shared, message.clone())]);
        }
    }

    #[test]
    fn the_second_connection_is_initialized_as_the_first_was() {
        let mut router = Router::new();
        let first = rpc(1, INITIALIZE, None);
        assert_eq!(router.client(&first), vec![(To::Shared, first.clone())]);
        let out = router.own_opened();
        let [(To::Own, replay)] = out.as_slice() else { panic!("{out:?}") };
        let replay = parsed(replay);
        assert_eq!(replay["method"], INITIALIZE);
        assert_eq!(replay["params"], parsed(&first)["params"]);
        assert!(replay["id"].as_str().unwrap().starts_with(OWN_ID));
        // An `initialize` after it opened goes to both.
        let again = router.client(&first);
        assert_eq!(again.len(), 2);
        assert_eq!(again.first().map(|(to, _)| *to), Some(To::Shared));
        assert_eq!(again.get(1).map(|(to, _)| *to), Some(To::Own));
    }

    #[test]
    fn a_chat_on_screen_attaches_on_its_own_connection_and_leaves_the_shared_one() {
        let mut router = Router::new();
        router.client(&rpc(1, INITIALIZE, None));
        router.own_opened();
        assert!(router.set_active(["a"]).is_empty());
        let attach = rpc(2, ATTACH, Some("a"));
        let out = router.client(&attach);
        let [(To::Own, first), (To::Shared, second)] = out.as_slice() else { panic!("{out:?}") };
        assert_eq!(first, &attach);
        let detach = parsed(second);
        assert_eq!(detach["method"], DETACH);
        assert_eq!(detach["params"]["sessionId"], "a");
        // Its other requests follow it; another chat's do not.
        let prompt = rpc(3, "session/prompt", Some("a"));
        assert_eq!(router.client(&prompt), vec![(To::Own, prompt.clone())]);
        let other = rpc(4, ATTACH, Some("b"));
        assert_eq!(router.client(&other), vec![(To::Shared, other.clone())]);
        let list = rpc(5, "_acpmux/watch", None);
        assert_eq!(router.client(&list), vec![(To::Shared, list.clone())]);
    }

    #[test]
    fn a_chat_that_leaves_the_screen_is_detached_there_and_attaches_on_the_shared_one() {
        let mut router = Router::new();
        router.own_opened();
        router.set_active(["a", "b"]);
        router.client(&rpc(1, ATTACH, Some("a")));
        router.client(&rpc(2, ATTACH, Some("b")));
        let out = router.set_active(["b"]);
        let [(To::Own, detach)] = out.as_slice() else { panic!("{out:?}") };
        assert_eq!(parsed(detach)["method"], DETACH);
        assert_eq!(parsed(detach)["params"]["sessionId"], "a");
        let again = rpc(3, ATTACH, Some("a"));
        assert_eq!(router.client(&again), vec![(To::Shared, again.clone())]);
        // A chat that was on screen but never attached there has nothing to detach.
        router.set_active(["b", "c"]);
        assert!(router.set_active(["b"]).is_empty());
        // The second connection closing sends everything back.
        router.own_closed();
        let prompt = rpc(4, "session/prompt", Some("b"));
        assert_eq!(router.client(&prompt), vec![(To::Shared, prompt.clone())]);
    }

    #[test]
    fn an_image_read_goes_to_the_connection_for_large_answers() {
        let mut router = Router::new();
        let first = rpc(1, INITIALIZE, None);
        router.client(&first);
        router.own_opened();
        router.set_active(["a"]);
        let read = rpc(2, "_acpmux/attachment", Some("a"));
        // Without that connection it follows its session.
        assert_eq!(router.client(&read), vec![(To::Own, read.clone())]);
        let out = router.body_opened();
        let [(To::Body, replay)] = out.as_slice() else { panic!("{out:?}") };
        assert_eq!(parsed(replay)["method"], INITIALIZE);
        // With it, an image of a chat on screen or off never shares a chat's connection.
        assert_eq!(router.client(&read), vec![(To::Body, read.clone())]);
        let other = rpc(3, "_acpmux/attachment", Some("b"));
        assert_eq!(router.client(&other), vec![(To::Body, other.clone())]);
        let prompt = rpc(4, "session/prompt", Some("a"));
        assert_eq!(router.client(&prompt), vec![(To::Own, prompt.clone())]);
        router.body_closed();
        assert_eq!(router.client(&other), vec![(To::Shared, other.clone())]);
    }

    #[test]
    fn a_chat_that_attached_before_the_second_connection_opened_is_named_once() {
        let mut router = Router::new();
        router.set_active(["a", "b"]);
        router.client(&rpc(1, ATTACH, Some("a")));
        router.client(&rpc(2, ATTACH, Some("c")));
        assert!(router.take_stranded().is_empty(), "nothing to move to yet");
        router.own_opened();
        assert_eq!(router.take_stranded(), vec!["a".to_owned()]);
        assert!(router.take_stranded().is_empty());
        // Attached again, it is on its own connection.
        let again = rpc(3, ATTACH, Some("a"));
        assert_eq!(router.client(&again).first(), Some(&(To::Own, again.clone())));
        assert!(router.take_stranded().is_empty());
    }

    #[test]
    fn the_clients_open_chats_hint_says_which_chats_are_on_screen() {
        let hint = |id: u64, sessions: &[&str]| {
            json!({"jsonrpc": "2.0", "id": id, "method": OPEN_CHATS, "params": {"sessionIds": sessions}})
                .to_string()
                .into_bytes()
        };
        let mut router = Router::new();
        router.own_opened();
        // "a" attached before the hint named it: it is on the shared connection, and named to move.
        router.client(&rpc(1, ATTACH, Some("a")));
        let first = hint(2, &["a"]);
        assert_eq!(router.client(&first), vec![(To::Shared, first.clone())], "the hint goes on to the Mac");
        assert_eq!(router.take_stranded(), vec!["a".to_owned()]);
        let again = rpc(3, ATTACH, Some("a"));
        assert_eq!(router.client(&again).first(), Some(&(To::Own, again.clone())));
        // "b" is named first and attaches after: on its own connection at once, nothing to move.
        let second = hint(4, &["a", "b"]);
        router.client(&second);
        let attach = rpc(5, ATTACH, Some("b"));
        assert_eq!(router.client(&attach).first(), Some(&(To::Own, attach.clone())));
        assert!(router.take_stranded().is_empty());
        // "a" closes: detached from its connection, named to attach on the shared one (once).
        let third = hint(6, &["b"]);
        let out = router.client(&third);
        let [(To::Own, detach), (To::Shared, passed)] = out.as_slice() else { panic!("{out:?}") };
        assert_eq!(parsed(detach)["method"], DETACH);
        assert_eq!(parsed(detach)["params"]["sessionId"], "a");
        assert_eq!(passed, &third);
        assert_eq!(router.take_stranded(), vec!["a".to_owned()]);
        assert!(router.take_stranded().is_empty());
    }

    #[test]
    fn a_message_that_is_not_json_is_shared() {
        let mut router = Router::new();
        router.own_opened();
        router.set_active(["a"]);
        assert_eq!(router.client(b"\x00binary"), vec![(To::Shared, b"\x00binary".to_vec())]);
    }

    /// A tiny random source (xorshift), the same in every run for a seed.
    struct Random(u64);

    impl Random {
        fn next(&mut self, below: u64) -> u64 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            self.0 % below.max(1)
        }
    }

    /// A model of acpmux for one session: a log of records, and per connection the next record
    /// it will deliver (`None`: not attached) and the records already written to the wire but
    /// not yet read by the phone.
    #[derive(Default)]
    struct Model {
        log: u64,
        next: [Option<u64>; 2],
        wire: [std::collections::VecDeque<u64>; 2],
    }

    impl Model {
        fn index(to: To) -> usize {
            match to {
                To::Shared => 0,
                To::Own | To::Body => 1,
            }
        }

        /// The server reads one client message that reached connection `to`.
        fn serve(&mut self, to: To, message: &[u8]) {
            let value = parsed(message);
            let slot = self.next.get_mut(Self::index(to)).unwrap();
            match value["method"].as_str() {
                Some(ATTACH) => *slot = Some(value["params"]["afterSeq"].as_u64().unwrap() + 1),
                Some(DETACH) => *slot = None,
                _ => {}
            }
        }

        /// Each attached connection writes what it has not yet written.
        fn flush(&mut self) {
            for (next, wire) in self.next.iter_mut().zip(self.wire.iter_mut()) {
                if let Some(next) = next {
                    while *next <= self.log {
                        wire.push_back(*next);
                        *next += 1;
                    }
                }
            }
        }
    }

    /// The handover against an oracle: an agent keeps writing records while the chat is moved
    /// on and off the screen at random moments, each connection's client messages and records
    /// are delayed independently, and the phone applies records by [`Cursor`]. Whatever the
    /// interleaving, the phone applies exactly the log, once each, in order.
    #[test]
    fn random_chat_switches_while_streaming_lose_double_and_reorder_nothing() {
        for seed in 1..=2000u64 {
            let mut random = Random(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
            let mut router = Router::new();
            router.client(&rpc(0, INITIALIZE, None));
            router.own_opened();
            let mut model = Model::default();
            // Client messages on their way to each connection, in order per connection.
            let mut uplink: [std::collections::VecDeque<Vec<u8>>; 2] = Default::default();
            let mut cursor = Cursor::default();
            let mut applied: Vec<u64> = Vec::new();
            let mut on_screen = false;
            let attach = |router: &mut Router,
                          cursor: &Cursor,
                          uplink: &mut [std::collections::VecDeque<Vec<u8>>; 2]| {
                let message = json!({"jsonrpc":"2.0","id":1,"method":ATTACH,
                    "params":{"sessionId":"a","afterSeq":cursor.last()}})
                .to_string()
                .into_bytes();
                for (to, bytes) in router.client(&message) {
                    uplink.get_mut(Model::index(to)).unwrap().push_back(bytes);
                }
            };
            attach(&mut router, &cursor, &mut uplink);
            let steps = 200 + random.next(400);
            for step in 0..steps + 200 {
                // The tail: no more records or moves, everything in flight arrives.
                let settling = step >= steps;
                match if settling { 3 + random.next(4) } else { random.next(10) } {
                    // The agent writes a record.
                    0..=2 => model.log += 1,
                    // The chat moves on or off the screen; the client attaches again.
                    3 if !settling => {
                        on_screen = !on_screen;
                        let sessions: Vec<&str> = if on_screen { vec!["a"] } else { Vec::new() };
                        for (to, bytes) in router.set_active(sessions) {
                            uplink.get_mut(Model::index(to)).unwrap().push_back(bytes);
                        }
                        attach(&mut router, &cursor, &mut uplink);
                    }
                    // A client message reaches a connection.
                    3..=5 => {
                        let at = usize::try_from(random.next(2)).unwrap();
                        model.flush();
                        if let Some(message) = uplink.get_mut(at).unwrap().pop_front() {
                            let to = if at == 0 { To::Shared } else { To::Own };
                            // What a connection wrote before a new attach is still on the wire.
                            model.serve(to, &message);
                        }
                    }
                    // The phone reads a record from one connection.
                    _ => {
                        model.flush();
                        let at = usize::try_from(random.next(2)).unwrap();
                        if let Some(seq) = model.wire.get_mut(at).unwrap().pop_front()
                            && cursor.admit(seq)
                        {
                            applied.push(seq);
                        }
                    }
                }
            }
            // Drain: every client message lands, every record written is read.
            for at in 0..2 {
                while let Some(message) = uplink.get_mut(at).unwrap().pop_front() {
                    model.flush();
                    model.serve(if at == 0 { To::Shared } else { To::Own }, &message);
                }
            }
            model.flush();
            let mut rest: Vec<(usize, u64)> = Vec::new();
            for at in 0..2 {
                rest.extend(model.wire.get_mut(at).unwrap().drain(..).map(|seq| (at, seq)));
            }
            // In order per connection, the two interleaved by the seed.
            let mut queues: [std::collections::VecDeque<u64>; 2] = Default::default();
            for (at, seq) in rest {
                queues.get_mut(at).unwrap().push_back(seq);
            }
            while queues.iter().any(|queue| !queue.is_empty()) {
                let at = usize::try_from(random.next(2)).unwrap();
                if let Some(seq) = queues.get_mut(at).unwrap().pop_front()
                    && cursor.admit(seq)
                {
                    applied.push(seq);
                }
            }
            let oracle: Vec<u64> = (1..=model.log).collect();
            assert_eq!(applied, oracle, "seed {seed}: on_screen {on_screen}, next {:?}", model.next);
            // And at the end the chat is attached on exactly one connection: the one it is on.
            let expect = if on_screen { [None, Some(model.log + 1)] } else { [Some(model.log + 1), None] };
            assert_eq!(model.next, expect, "seed {seed}");
        }
    }

    #[test]
    fn frames_join_into_whole_messages() {
        let mut joiner = Joiner::default();
        // A short text message is whole.
        assert_eq!(joiner.push(br#"{"a":1}"#), Some(br#"{"a":1}"#.to_vec()));
        // A long one: full chunks, then a short tail.
        let long = format!(r#"{{"text":"{}"}}"#, "x".repeat(40_000)).into_bytes();
        let mut parts = long.chunks(CHUNK);
        assert_eq!(joiner.push(parts.next().unwrap()), None);
        assert_eq!(joiner.push(parts.next().unwrap()), None);
        assert_eq!(joiner.push(parts.next().unwrap()), Some(long.clone()));
        // One that ends exactly on a chunk: complete when it parses.
        let exact = format!(r#"{{"text":"{}"}}"#, "y".repeat(2 * CHUNK - 11)).into_bytes();
        assert_eq!(exact.len(), 2 * CHUNK);
        let mut parts = exact.chunks(CHUNK);
        assert_eq!(joiner.push(parts.next().unwrap()), None);
        assert_eq!(joiner.push(parts.next().unwrap()), Some(exact.clone()));
        // An envelope ends where its header says, short frames or not.
        let mut envelope = vec![DEFLATE_MARKER];
        envelope.extend_from_slice(&100_000u32.to_be_bytes());
        envelope.extend_from_slice(&20_000u32.to_be_bytes());
        envelope.extend(std::iter::repeat_n(7u8, 20_000));
        let mut parts = envelope.chunks(CHUNK);
        assert_eq!(joiner.push(parts.next().unwrap()), None);
        assert_eq!(joiner.push(parts.next().unwrap()), Some(envelope.clone()));
        let mut small = vec![DEFLATE_MARKER];
        small.extend_from_slice(&50u32.to_be_bytes());
        small.extend_from_slice(&4u32.to_be_bytes());
        small.extend_from_slice(&[1, 2, 3, 4]);
        assert_eq!(joiner.push(&small), Some(small.clone()));
    }
}
