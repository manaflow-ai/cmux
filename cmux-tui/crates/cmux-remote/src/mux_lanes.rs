#![cfg_attr(not(feature = "workspace"), allow(dead_code))]

use std::borrow::Cow;
use std::collections::{HashMap, VecDeque};
use std::sync::{Mutex, PoisonError};

use cmux_remote_protocol::Lane;
use serde::Deserialize;
use sha2::{Digest, Sha256};

const MAX_TRACKED_REQUESTS: usize = 4096;

#[derive(Default)]
pub(crate) struct MuxLaneTracker {
    state: Mutex<MuxLaneState>,
    /// RFD 0164 A6 (no dead view), on by default ([`crate::mux_resume_order::SNAPSHOT_RESUME_ENV`]):
    /// a snapshot viewer's READY rides the control lane, so the screen the
    /// daemon has now reaches the phone before the bulk lane's replay of the
    /// output missed during a drop. The receiving side
    /// ([`crate::mux_resume_order::SnapshotResumeOrder`]) restores the order
    /// the bulk lane gave: it drops replayed output the READY already holds
    /// and holds history pages until their READY arrives.
    snapshot_resume: bool,
}

#[derive(Default)]
struct MuxLaneState {
    requests: HashMap<MuxId, TrackedResponse>,
    order: VecDeque<(MuxId, u64)>,
    next_token: u64,
}

#[derive(Clone, Copy)]
struct TrackedResponse {
    disposition: ResponseDisposition,
    token: u64,
}

#[derive(Clone, Copy)]
enum ResponseDisposition {
    Forward(Lane),
    Suppress,
}

// Keep the reply table bounded in bytes as well as entries: a peer's string
// id can be as large as its request line. Hash the decoded string, so escaped
// and literal spellings match, while numbers keep their allocation-free path.
#[derive(Clone, Copy, Eq, Hash, PartialEq)]
enum MuxId {
    Number(u64),
    Negative(i64),
    Text([u8; 32]),
}

impl<'de> Deserialize<'de> for MuxId {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        struct IdVisitor;

        impl serde::de::Visitor<'_> for IdVisitor {
            type Value = MuxId;

            fn expecting(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                formatter.write_str("an integer or string mux request id")
            }

            fn visit_u64<E: serde::de::Error>(self, value: u64) -> Result<MuxId, E> {
                Ok(MuxId::Number(value))
            }

            fn visit_i64<E: serde::de::Error>(self, value: i64) -> Result<MuxId, E> {
                Ok(match u64::try_from(value) {
                    Ok(value) => MuxId::Number(value),
                    Err(_) => MuxId::Negative(value),
                })
            }

            fn visit_str<E: serde::de::Error>(self, value: &str) -> Result<MuxId, E> {
                Ok(MuxId::Text(Sha256::digest(value.as_bytes()).into()))
            }
        }

        deserializer.deserialize_any(IdVisitor)
    }
}

struct MuxName<'a>(Cow<'a, str>);

impl MuxName<'_> {
    fn as_str(&self) -> &str {
        self.0.as_ref()
    }
}

impl<'de: 'a, 'a> Deserialize<'de> for MuxName<'a> {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        struct MuxNameVisitor<'a>(std::marker::PhantomData<&'a ()>);

        impl<'de: 'a, 'a> serde::de::Visitor<'de> for MuxNameVisitor<'a> {
            type Value = MuxName<'a>;

            fn expecting(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                formatter.write_str("a mux protocol name")
            }

            fn visit_borrowed_str<E>(self, value: &'de str) -> Result<Self::Value, E>
            where
                E: serde::de::Error,
            {
                Ok(MuxName(Cow::Borrowed(value)))
            }

            fn visit_str<E>(self, value: &str) -> Result<Self::Value, E>
            where
                E: serde::de::Error,
            {
                Ok(MuxName(Cow::Owned(value.to_owned())))
            }

            fn visit_string<E>(self, value: String) -> Result<Self::Value, E>
            where
                E: serde::de::Error,
            {
                Ok(MuxName(Cow::Owned(value)))
            }
        }

        deserializer.deserialize_str(MuxNameVisitor(std::marker::PhantomData))
    }
}

#[derive(Deserialize)]
struct MuxEnvelope<'a> {
    id: Option<MuxId>,
    #[serde(borrow)]
    event: Option<MuxName<'a>>,
    #[serde(borrow)]
    scope: Option<MuxName<'a>>,
    #[serde(borrow)]
    phase: Option<MuxName<'a>>,
}

fn parse_envelope(line: &[u8]) -> Result<MuxEnvelope<'_>, serde_json::Error> {
    serde_json::from_slice(line)
}

struct LenientId(Option<MuxId>);

impl<'de> Deserialize<'de> for LenientId {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        struct LenientIdVisitor;

        impl<'de> serde::de::Visitor<'de> for LenientIdVisitor {
            type Value = LenientId;

            fn expecting(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                formatter.write_str("any JSON value for an optional mux request id")
            }

            fn visit_u64<E: serde::de::Error>(self, value: u64) -> Result<LenientId, E> {
                Ok(LenientId(Some(MuxId::Number(value))))
            }

            fn visit_i64<E: serde::de::Error>(self, value: i64) -> Result<LenientId, E> {
                Ok(LenientId(Some(match u64::try_from(value) {
                    Ok(value) => MuxId::Number(value),
                    Err(_) => MuxId::Negative(value),
                })))
            }

            fn visit_str<E: serde::de::Error>(self, value: &str) -> Result<LenientId, E> {
                Ok(LenientId(Some(MuxId::Text(Sha256::digest(value.as_bytes()).into()))))
            }

            fn visit_bool<E: serde::de::Error>(self, _: bool) -> Result<LenientId, E> {
                Ok(LenientId(None))
            }

            fn visit_f64<E: serde::de::Error>(self, _: f64) -> Result<LenientId, E> {
                Ok(LenientId(None))
            }

            fn visit_unit<E: serde::de::Error>(self) -> Result<LenientId, E> {
                Ok(LenientId(None))
            }

            fn visit_none<E: serde::de::Error>(self) -> Result<LenientId, E> {
                Ok(LenientId(None))
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<LenientId, A::Error> {
                while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                Ok(LenientId(None))
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<LenientId, A::Error> {
                while map.next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?.is_some() {}
                Ok(LenientId(None))
            }
        }

        deserializer.deserialize_any(LenientIdVisitor)
    }
}

/// A field read as text; any other type reads as absent.
#[derive(Default)]
pub(crate) struct LenientName<'a>(Option<MuxName<'a>>);

impl LenientName<'_> {
    pub(crate) fn as_str(&self) -> Option<&str> {
        self.0.as_ref().map(MuxName::as_str)
    }
}

impl<'de: 'a, 'a> Deserialize<'de> for LenientName<'a> {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        struct LenientNameVisitor<'a>(std::marker::PhantomData<&'a ()>);

        impl<'de: 'a, 'a> serde::de::Visitor<'de> for LenientNameVisitor<'a> {
            type Value = LenientName<'a>;

            fn expecting(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                formatter.write_str("any JSON value for an optional mux field name")
            }

            fn visit_borrowed_str<E: serde::de::Error>(
                self,
                value: &'de str,
            ) -> Result<LenientName<'a>, E> {
                Ok(LenientName(Some(MuxName(Cow::Borrowed(value)))))
            }

            fn visit_str<E: serde::de::Error>(self, value: &str) -> Result<LenientName<'a>, E> {
                Ok(LenientName(Some(MuxName(Cow::Owned(value.to_owned())))))
            }

            fn visit_string<E: serde::de::Error>(
                self,
                value: String,
            ) -> Result<LenientName<'a>, E> {
                Ok(LenientName(Some(MuxName(Cow::Owned(value)))))
            }

            fn visit_bool<E: serde::de::Error>(self, _: bool) -> Result<LenientName<'a>, E> {
                Ok(LenientName(None))
            }

            fn visit_i64<E: serde::de::Error>(self, _: i64) -> Result<LenientName<'a>, E> {
                Ok(LenientName(None))
            }

            fn visit_u64<E: serde::de::Error>(self, _: u64) -> Result<LenientName<'a>, E> {
                Ok(LenientName(None))
            }

            fn visit_f64<E: serde::de::Error>(self, _: f64) -> Result<LenientName<'a>, E> {
                Ok(LenientName(None))
            }

            fn visit_unit<E: serde::de::Error>(self) -> Result<LenientName<'a>, E> {
                Ok(LenientName(None))
            }

            fn visit_none<E: serde::de::Error>(self) -> Result<LenientName<'a>, E> {
                Ok(LenientName(None))
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<LenientName<'a>, A::Error> {
                while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                Ok(LenientName(None))
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<LenientName<'a>, A::Error> {
                while map.next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?.is_some() {}
                Ok(LenientName(None))
            }
        }

        deserializer.deserialize_any(LenientNameVisitor(std::marker::PhantomData))
    }
}

/// Single-pass tolerant scan of a client JSON line for lane routing, reply
/// tracking, and capability stripping. Ignores unrelated/non-string fields and
/// tolerates duplicate keys so parser differences with v1 `Request` or v2
/// `RequestEnvelope` cannot bypass stripping.
#[derive(Default)]
struct ClientLineScan<'a> {
    id: Option<MuxId>,
    cmd: Option<MuxName<'a>>,
    mode: Option<MuxName<'a>>,
    op: Option<MuxName<'a>>,
    saw_set_client_info: bool,
    saw_client_metadata_update: bool,
}

impl<'de: 'a, 'a> Deserialize<'de> for ClientLineScan<'a> {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        struct ClientLineVisitor<'a>(std::marker::PhantomData<&'a ()>);

        impl<'de: 'a, 'a> serde::de::Visitor<'de> for ClientLineVisitor<'a> {
            type Value = ClientLineScan<'a>;

            fn expecting(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                formatter.write_str("a mux client JSON object")
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<ClientLineScan<'a>, A::Error> {
                let mut scan = ClientLineScan::default();
                while let Some(key) = map.next_key::<MuxName<'de>>()? {
                    match key.as_str() {
                        "id" => scan.id = map.next_value::<LenientId>()?.0,
                        "cmd" => {
                            let value = map.next_value::<LenientName<'de>>()?.0;
                            if value.as_ref().map(MuxName::as_str) == Some("set-client-info") {
                                scan.saw_set_client_info = true;
                            }
                            scan.cmd = value;
                        }
                        "operation" => {
                            let value = map.next_value::<LenientName<'de>>()?.0;
                            if value.as_ref().map(MuxName::as_str) == Some("client.metadata.update")
                            {
                                scan.saw_client_metadata_update = true;
                            }
                        }
                        "mode" => scan.mode = map.next_value::<LenientName<'de>>()?.0,
                        "op" => scan.op = map.next_value::<LenientName<'de>>()?.0,
                        _ => {
                            map.next_value::<serde::de::IgnoredAny>()?;
                        }
                    }
                }
                Ok(scan)
            }
        }

        deserializer.deserialize_map(ClientLineVisitor(std::marker::PhantomData))
    }
}

fn scan_client_line(line: &[u8]) -> Result<ClientLineScan<'_>, serde_json::Error> {
    serde_json::from_slice(line)
}

/// Capabilities that switch the daemon's Unix socket away from `\n`-delimited
/// JSON lines. `Service::MuxControl` reads both ends with `read_until(b'\n')`
/// (`mux_codec.rs`), so any binary frame without `\n` (such as `attach-frames-v1`
/// `0xFF` OUTPUT frames, cmux#64680) stalls in the bridge until a later line
/// flushes it.
const NON_LINE_FRAMED_CAPABILITIES: &[&str] = &["attach-frames-v1"];

fn strip_capabilities_array(capabilities: &mut Vec<serde_json::Value>) -> bool {
    let before = capabilities.len();
    capabilities.retain(|cap| {
        !cap.as_str().is_some_and(|name| NON_LINE_FRAMED_CAPABILITIES.contains(&name))
    });
    capabilities.len() != before
}

/// Strips capabilities that cannot traverse `\n`-delimited `Service::MuxControl`
/// from v1 `set-client-info` (`capabilities`) and v2 `client.metadata.update`
/// (`params.capabilities`). Lines without any stripped capability are returned
/// borrowed without re-encoding.
fn strip_non_line_capabilities_for(
    line: &[u8],
    strip_top: bool,
    strip_params: bool,
) -> Cow<'_, [u8]> {
    if !strip_top && !strip_params {
        return Cow::Borrowed(line);
    }
    let Ok(mut value) = serde_json::from_slice::<serde_json::Value>(line) else {
        return Cow::Borrowed(line);
    };
    let Some(object) = value.as_object_mut() else {
        return Cow::Borrowed(line);
    };
    let mut changed = false;
    if strip_top
        && let Some(capabilities) =
            object.get_mut("capabilities").and_then(serde_json::Value::as_array_mut)
    {
        changed |= strip_capabilities_array(capabilities);
    }
    if strip_params
        && let Some(capabilities) = object
            .get_mut("params")
            .and_then(serde_json::Value::as_object_mut)
            .and_then(|params| params.get_mut("capabilities"))
            .and_then(serde_json::Value::as_array_mut)
    {
        changed |= strip_capabilities_array(capabilities);
    }
    if !changed {
        return Cow::Borrowed(line);
    }
    let Ok(mut encoded) = serde_json::to_vec(&value) else {
        return Cow::Borrowed(line);
    };
    if line.ends_with(b"\n") {
        encoded.push(b'\n');
    }
    Cow::Owned(encoded)
}

impl MuxLaneTracker {
    pub(crate) fn with_snapshot_resume(snapshot_resume: bool) -> Self {
        Self { snapshot_resume, ..Self::default() }
    }

    #[cfg(test)]
    pub(crate) fn observe_request(&self, line: &[u8], lane: Lane) {
        let Ok(scan) = scan_client_line(line) else { return };
        if let Some(id) = scan.id {
            self.track(id, ResponseDisposition::Forward(lane));
        }
    }

    /// Scans, tracks reply routing, and strips non-line-framed capabilities in
    /// one pass on the `Service::MuxControl` server path. Handles embedded `\n`
    /// segments if a peer packs multiple JSONL lines into one `CMXL` payload.
    pub(crate) fn prepare_and_observe_request<'a>(
        &self,
        payload: &'a [u8],
        lane: Lane,
    ) -> Cow<'a, [u8]> {
        let has_embedded_newline = payload.strip_suffix(b"\n").unwrap_or(payload).contains(&b'\n');
        if !has_embedded_newline {
            return self.prepare_and_observe_single_line(payload, lane);
        }
        let mut rewritten: Option<Vec<u8>> = None;
        let mut offset = 0_usize;
        for segment in payload.split_inclusive(|&byte| byte == b'\n') {
            let prepared = self.prepare_and_observe_single_line(segment, lane);
            if let Cow::Owned(owned) = prepared {
                let buffer = rewritten.get_or_insert_with(|| {
                    let mut buf = Vec::with_capacity(payload.len());
                    // offset sums the segments already passed, so it never runs past the payload.
                    buf.extend_from_slice(payload.get(..offset).unwrap_or(payload));
                    buf
                });
                buffer.extend_from_slice(&owned);
            } else if let Some(buffer) = rewritten.as_mut() {
                buffer.extend_from_slice(segment);
            }
            offset += segment.len();
        }
        match rewritten {
            Some(buffer) => Cow::Owned(buffer),
            None => Cow::Borrowed(payload),
        }
    }

    fn prepare_and_observe_single_line<'a>(&self, line: &'a [u8], lane: Lane) -> Cow<'a, [u8]> {
        let Ok(scan) = scan_client_line(line) else {
            return Cow::Borrowed(line);
        };
        if let Some(id) = scan.id {
            self.track(id, ResponseDisposition::Forward(lane));
        }
        strip_non_line_capabilities_for(
            line,
            scan.saw_set_client_info,
            scan.saw_client_metadata_update,
        )
    }

    pub(crate) fn suppress_response(&self, id: u64) {
        self.track(MuxId::Number(id), ResponseDisposition::Suppress);
    }

    pub(crate) fn classify_server_line(&self, line: &[u8]) -> Option<Lane> {
        let Ok(envelope) = parse_envelope(line) else {
            return Some(Lane::Control);
        };
        if let Some(event) = envelope.event.as_ref().map(MuxName::as_str) {
            return Some(match event {
                // A snapshot viewer's READY and history pages (`snapshot`) and
                // its idle drift check (`digest`) are cut at one generation
                // and offset of the same byte stream as `output`. On another
                // lane, output tagged with the new generation can overtake its
                // READY, pass the app's generation check, and then be wiped
                // when the READY lands: bytes printed just after a reconnect
                // vanish. One ordered lane keeps the cut and the bytes after
                // it in host order.
                "snapshot"
                    if self.snapshot_resume
                        && envelope.phase.as_ref().map(MuxName::as_str) == Some("ready") =>
                {
                    Lane::Control
                }
                "snapshot" | "digest" => Lane::Bulk,
                // `resized` is not a bare ack: it carries the screen replay
                // and pending sequence cut at the new grid, so it is a cut of
                // the same byte stream as `output` and must stay in its lane
                // (the `resize-surface` reply itself follows its request on
                // Interactive). `detached` ends that stream: on another lane
                // it could overtake the surface's last output.
                "output" | "vt-state" | "render-state" | "render-delta" | "frame"
                | "browser-state" | "resized" | "colors-changed" | "scroll-changed"
                | "detached" => Lane::Bulk,
                // Forwarded loopback bytes and their stream lifecycle stay in
                // one ordered lane, away from keystrokes and control replies.
                name if name.starts_with("loopback-") => Lane::Bulk,
                // Agent session records and the attachment's close follow
                // the attach reply in one ordered lane (they can be large).
                name if name.starts_with("agent-session-") => Lane::Bulk,
                "overflow" if envelope.scope.as_ref().map(MuxName::as_str) == Some("surface") => {
                    Lane::Bulk
                }
                _ => Lane::Control,
            });
        }
        match envelope
            .id
            .and_then(|id| {
                self.state.lock().unwrap_or_else(PoisonError::into_inner).requests.remove(&id)
            })
            .map(|tracked| tracked.disposition)
        {
            Some(ResponseDisposition::Forward(lane)) => Some(lane),
            Some(ResponseDisposition::Suppress) => None,
            None => Some(Lane::Control),
        }
    }

    fn track(&self, id: MuxId, disposition: ResponseDisposition) {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        if state.next_token == u64::MAX {
            state.requests.clear();
            state.order.clear();
            state.next_token = 0;
        }
        state.next_token += 1;
        let token = state.next_token;
        state.requests.insert(id, TrackedResponse { disposition, token });
        state.order.push_back((id, token));

        while state.order.len() > MAX_TRACKED_REQUESTS {
            let Some((old_id, old_token)) = state.order.pop_front() else { break };
            if state.requests.get(&old_id).is_some_and(|tracked| tracked.token == old_token) {
                state.requests.remove(&old_id);
            }
        }
    }
}

/// Scans one client line once to strip non-line-framed capabilities and pick
/// its `Service::MuxControl` lane.
pub(crate) fn prepare_client_line(line: &[u8]) -> (Cow<'_, [u8]>, Lane) {
    let Ok(scan) = scan_client_line(line) else {
        return (Cow::Borrowed(line), Lane::Control);
    };
    let lane = lane_for_scan(&scan);
    let sanitized = strip_non_line_capabilities_for(
        line,
        scan.saw_set_client_info,
        scan.saw_client_metadata_update,
    );
    (sanitized, lane)
}

#[cfg(test)]
pub(crate) fn classify_client_line(line: &[u8]) -> Lane {
    let Ok(scan) = scan_client_line(line) else { return Lane::Control };
    lane_for_scan(&scan)
}

fn lane_for_scan(scan: &ClientLineScan<'_>) -> Lane {
    match scan.cmd.as_ref().map(MuxName::as_str) {
        Some("paste-image") if scan.op.as_ref().map(MuxName::as_str) == Some("commit") => {
            Lane::Interactive
        }
        // Image transactions acknowledge every chunk before commit, so they can
        // use bulk backpressure without delaying interactive keys or reordering paste.
        Some("attach-surface" | "read-screen" | "read-scrollback" | "vt-state" | "paste-image") => {
            Lane::Bulk
        }
        Some("copy") if scan.mode.as_ref().map(MuxName::as_str) == Some("scrollback") => Lane::Bulk,
        // `loopback-forward-v1`: open, data, credit and close of one stream
        // must stay ordered, and forwarded bytes must never queue ahead of
        // PTY input, so every loopback command uses the bulk lane.
        Some(name) if name.starts_with("loopback-") => Lane::Bulk,
        // `agent-session-attach-v1`: the attach reply, the replay pages and
        // the live records of one attachment stay in one ordered lane, so a
        // record never overtakes the reply it follows.
        Some(name) if name.starts_with("agent-session-") => Lane::Bulk,
        // `agent-transfer-v1`: bundle pages of up to 4 MiB never queue ahead
        // of PTY input.
        Some(name) if name.starts_with("agent-transfer-") => Lane::Bulk,
        // Read-only lookups never wait behind PTY input or a slow mutation
        // commit; a stalled Interactive lane must not make a live terminal
        // look missing to the client resolving it.
        Some(
            "identify" | "ping" | "list-clients" | "list-workspaces" | "export-layout" | "wait-for"
            | "ids" | "list-agents" | "pane-neighbor" | "process-info" | "terminal-ports"
            | "terminal-resources" | "subscribe" | "resolve-terminal",
        ) => Lane::Control,
        // A projection's dial (`projection-v1`): its line, then its manifest and the Mac's
        // answers as non-JSON lines, which go on the control lane; the line goes with them so
        // the manifest never overtakes it.
        Some("projection.serve") => Lane::Control,
        Some(name) if is_interactive_command(name) => Lane::Interactive,
        // Everything else, including any command added later, waits behind
        // keystrokes: a large or unknown command never queues ahead of PTY input.
        Some(_) => Lane::Control,
        None => Lane::Control,
    }
}

/// Commands that carry what a person is doing right now: keys and pointer
/// input, the resize and focus that follow them, and the layout and close
/// changes that must not overtake input already sent to the same surface.
/// Exact names, so a new command lands on Control until someone puts it here.
fn is_interactive_command(name: &str) -> bool {
    matches!(
        name,
        // Keystrokes, pasted text and replies the terminal is waiting on.
        "send"
            | "send-key"
            | "terminal-clipboard-reply"
            // Browser pane input.
            | "browser-key"
            | "browser-key-press"
            | "browser-insert-text"
            | "browser-mouse"
            | "browser-mouse-guarded"
            | "browser-wheel"
            | "browser-wheel-guarded"
            // Size and scroll.
            | "resize-surface"
            | "resize-attached-view"
            | "release-attached-view-size"
            | "release-surface-size"
            | "set-client-sizing"
            | "set-size-policy"
            | "set-size-counts"
            | "note-size-activity"
            | "set-viewport-pane-width"
            | "scroll-surface"
            // Focus and selection.
            | "client-focus"
            | "report-focus"
            | "focus-pane"
            | "focus-direction"
            | "select-tab"
            | "select-screen"
            | "select-workspace"
            | "zoom-pane"
            // Layout and close: a close or split never overtakes keys sent
            // to the surface it changes.
            | "split"
            | "new-pane"
            | "new-pane-right"
            | "swap-pane"
            | "float-pane"
            | "set-split-ratio"
            | "set-ratio"
            | "set-layout-sizes"
            | "set-row-heights"
            | "undo-layout"
            | "close-surface"
            | "close-pane"
            | "close-terminal"
            | "close-tabs"
    )
}

#[cfg(test)]
#[path = "mux_lanes_tests.rs"]
mod tests;
