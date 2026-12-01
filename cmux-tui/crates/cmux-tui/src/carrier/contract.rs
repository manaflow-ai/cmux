//! The stdio contract of `cmux carrier dial` and `serve` and its pure rules:
//! the reply and ready lines, the exit codes, the step a failure names, the one deadline, and the
//! route log line. No I/O here.

use std::time::Duration;

use serde_json::json;

/// The deadline when `--deadline-ms` is not given: ticket, relay, park and
/// handshake all fit in it.
pub(super) const DEFAULT_DEADLINE: Duration = Duration::from_secs(180);
/// The longest `--deadline-ms` accepted.
pub(super) const MAX_DEADLINE_MS: u64 = 600_000;
/// The usage `error_code` (exit 64).
pub(super) const BAD_REQUEST: &str = "bad_request";
/// The longest `error_detail`, in bytes.
const MAX_DETAIL_BYTES: usize = 300;

/// The step of a dial. A failure names the step it did not get past.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(super) enum Step {
    /// The carrier ticket and grant from cmux-platform.
    Ticket,
    /// The relay's control socket.
    Relay,
    /// The relay holds the Connect until the machine's daemon registers.
    Parked,
    /// The Noise handshake and the daemon's admission of the grant.
    Handshake,
    /// The daemon refused the service the dial asked for (`--service
    /// desktop` on a session that is not the machine owner's, or a machine
    /// that serves no desktop).
    Service,
}

impl Step {
    pub(super) fn error_code(self) -> &'static str {
        match self {
            Self::Ticket => "ticket",
            Self::Relay => "relay",
            Self::Parked => "parked_timeout",
            Self::Handshake => "handshake",
            Self::Service => "service_refused",
        }
    }

    pub(super) fn exit_code(self) -> i32 {
        match self {
            Self::Ticket => 2,
            Self::Relay => 3,
            Self::Parked => 4,
            Self::Handshake => 5,
            Self::Service => 6,
        }
    }
}

/// The `error_code` of a `serve` whose listener failed for good after it
/// was ready.
pub(super) const SOCKET: &str = "socket";
/// Its exit code.
pub(super) const SOCKET_EXIT: i32 = 6;

/// Why one attempt failed: the step, a short reason, and whether another
/// attempt inside the deadline may succeed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Failure {
    pub step: Step,
    pub detail: String,
    pub retryable: bool,
    /// The daemon no longer has the attempt's session (its session host
    /// restarted): the next attempt opens a fresh session
    /// ([`super::client::dial`] allows [`MAX_FRESH_SESSIONS`]).
    pub fresh_session: bool,
}

/// How many times one dial opens a fresh session because the daemon lost
/// the one it was given: once per restart, bounded so a daemon that keeps
/// restarting cannot keep a dial redialing.
pub(super) const MAX_FRESH_SESSIONS: u32 = 2;

/// One dial's budget of fresh sessions ([`MAX_FRESH_SESSIONS`]), shared by
/// every step that may ask for one (the mux-control attempt and the
/// desktop open), so a dial never opens more than that in total.
#[derive(Default)]
pub(super) struct FreshSessions(std::sync::atomic::AtomicU32);

impl FreshSessions {
    /// Spends one fresh session; false when the dial has none left.
    pub(super) fn take(&self) -> bool {
        use std::sync::atomic::Ordering;
        self.0
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |spent| {
                (spent < MAX_FRESH_SESSIONS).then_some(spent + 1)
            })
            .is_ok()
    }
}

impl Failure {
    pub(super) fn retry(step: Step, detail: impl Into<String>) -> Self {
        Self { step, detail: detail.into(), retryable: true, fresh_session: false }
    }

    pub(super) fn fatal(step: Step, detail: impl Into<String>) -> Self {
        Self { step, detail: detail.into(), retryable: false, fresh_session: false }
    }

    /// The daemon answered that it no longer has the session.
    pub(super) fn session_gone(step: Step, detail: impl Into<String>) -> Self {
        Self { step, detail: detail.into(), retryable: true, fresh_session: true }
    }

    /// The deadline passed while the attempt was at `step`.
    pub(super) fn deadline(step: Step) -> Self {
        Self::fatal(step, "the deadline passed")
    }
}

/// Classify a failed `OpenedMuxControl::open` on a newly dialed session.
/// `mux_control.role_unavailable` means the VM's session daemon was momentarily
/// busy or restarting when the role stamp ran, so retrying within the dial
/// deadline recovers instead of wedging the machine in `stage: failed`.
/// `mux_control.role_not_taken` and grant refusals stay fatal.
pub(super) fn mux_open_failure(error: &cmux_remote::bridge::BridgeError, gone: bool) -> Failure {
    let detail = format!("the daemon did not open its mux control stream: {error}");
    if gone {
        return Failure::session_gone(Step::Handshake, detail);
    }
    let role_unavailable = match error {
        cmux_remote::bridge::BridgeError::Rejected(why) => {
            why.starts_with("mux_control.role_unavailable")
        }
        _ => false,
    };
    if role_unavailable {
        Failure::retry(Step::Handshake, detail)
    } else {
        Failure::fatal(Step::Handshake, detail)
    }
}

/// The person's role on the machine, as the carrier grant's `vmk` claim
/// says it: `owner` for the machine's creator, `team` for a teammate.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Vmk {
    Owner,
    Team,
}

impl Vmk {
    pub(super) fn parse(text: &str) -> Option<Self> {
        match text {
            "owner" => Some(Self::Owner),
            "team" => Some(Self::Team),
            _ => None,
        }
    }

    pub(super) fn name(self) -> &'static str {
        match self {
            Self::Owner => "owner",
            Self::Team => "team",
        }
    }
}

/// The reply line of a connected dial: the daemon stream follows on stdin
/// and stdout. `path_state` is `relay`, the only path a carrier takes.
/// `vmk` is the grant's, left out when the grant has none.
pub(super) fn connected_line(vmk: Option<Vmk>) -> String {
    ok_line(&[("path_state", "relay")], vmk)
}

/// `{"ok":true, <fields>…, "route":"carrier", "vmk"?:…}` as one line.
fn ok_line(fields: &[(&str, &str)], vmk: Option<Vmk>) -> String {
    let mut value = serde_json::Map::new();
    value.insert("ok".into(), json!(true));
    for (key, text) in fields {
        value.insert((*key).into(), json!(text));
    }
    value.insert("route".into(), json!("carrier"));
    if let Some(vmk) = vmk {
        value.insert("vmk".into(), json!(vmk.name()));
    }
    cmux_link::dial::line(&serde_json::Value::Object(value))
}

/// The longest stdin line `carrier serve` reads, in bytes.
pub(super) const MAX_STDIN_LINE: usize = 16 * 1024;

/// What one stdin line of `carrier serve` asks.
pub(super) enum StdinLine {
    /// Blank: nothing.
    Blank,
    /// `{"access_token":"…"}`: later dials use this credential.
    Token(zeroize::Zeroizing<String>),
    /// `{"carrier_answer":{relay, slot, ticket, expires_at, grant,
    /// daemon_key?}}`: the next dial's first attempt uses it.
    Answer(Box<super::answer::CarrierAnswer>),
    /// Anything else, and why.
    Invalid(&'static str),
}

impl PartialEq for StdinLine {
    fn eq(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Blank, Self::Blank) => true,
            (Self::Token(a), Self::Token(b)) => a == b,
            (Self::Invalid(a), Self::Invalid(b)) => a == b,
            _ => false,
        }
    }
}

impl std::fmt::Debug for StdinLine {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Blank => f.write_str("Blank"),
            Self::Token(_) => f.write_str("Token(..)"),
            Self::Answer(answer) => f.debug_tuple("Answer").field(answer).finish(),
            Self::Invalid(why) => f.debug_tuple("Invalid").field(why).finish(),
        }
    }
}

/// A handed-over carrier answer (`{"carrier_answer":{…}}`), checked as the
/// platform's answer is, with a grant.
pub(super) fn answer_line(bytes: &[u8]) -> Result<super::answer::CarrierAnswer, &'static str> {
    let Ok(serde_json::Value::Object(object)) = serde_json::from_slice(bytes) else {
        return Err("the answer line is one JSON object, {\"carrier_answer\":{…}}");
    };
    let value = object.get("carrier_answer").ok_or("the answer line has no carrier_answer")?;
    match super::answer::parse_answer(value) {
        Ok(answer) if answer.grant.is_some() => Ok(answer),
        Ok(_) => Err("carrier_answer has no grant"),
        Err(_) => Err("carrier_answer is not a valid carrier answer"),
    }
}

/// Reads one stdin line (without its newline). The token is 1 to 8192
/// visible ASCII bytes; other keys are ignored. A line with
/// `carrier_answer` is a handed-over answer ([`answer_line`]).
pub(super) fn stdin_line(bytes: &[u8]) -> StdinLine {
    if bytes.iter().all(u8::is_ascii_whitespace) {
        return StdinLine::Blank;
    }
    let Ok(serde_json::Value::Object(object)) = serde_json::from_slice(bytes) else {
        return StdinLine::Invalid(
            "a stdin line is one JSON object, {\"access_token\":\"…\"} or {\"carrier_answer\":{…}}",
        );
    };
    if object.contains_key("carrier_answer") {
        return match answer_line(bytes) {
            Ok(answer) => StdinLine::Answer(Box::new(answer)),
            Err(why) => StdinLine::Invalid(why),
        };
    }
    match object.get("access_token").and_then(serde_json::Value::as_str).map(str::trim) {
        Some(token)
            if !token.is_empty()
                && token.len() <= 8192
                && token.bytes().all(|b| (0x21..=0x7e).contains(&b)) =>
        {
            StdinLine::Token(zeroize::Zeroizing::new(token.to_owned()))
        }
        _ => StdinLine::Invalid("access_token is not 1 to 8192 visible ASCII bytes"),
    }
}

/// The line `carrier serve` writes for each connection whose dial
/// connected: `{"ok":true,"route":"carrier","vmk"?:…}`, `vmk` as in
/// [`connected_line`].
pub(super) fn served_line(vmk: Option<Vmk>) -> String {
    ok_line(&[], vmk)
}

/// The ready line of `carrier serve`, once it listens at `socket`.
pub(super) fn serving_line(socket: &str) -> String {
    cmux_link::dial::line(&json!({ "ok": true, "socket": socket, "route": "carrier" }))
}

/// The reply line of a failed dial.
pub(super) fn failure_line(error_code: &str, detail: Option<&str>) -> String {
    let mut value = serde_json::Map::new();
    value.insert("ok".into(), json!(false));
    value.insert("error_code".into(), json!(error_code));
    if let Some(detail) = detail.and_then(clip_detail) {
        value.insert("error_detail".into(), json!(detail));
    }
    value.insert("route".into(), json!("carrier"));
    cmux_link::dial::line(&serde_json::Value::Object(value))
}

/// One display line of at most [`MAX_DETAIL_BYTES`], control characters
/// dropped. It never holds `cloud.connect`, the route lines' own marker.
pub(super) fn clip_detail(text: &str) -> Option<String> {
    let text = text.replace("cloud.connect", "cloud connect");
    let mut kept = String::new();
    for c in text.chars().filter(|c| !c.is_control()) {
        if kept.len() + c.len_utf8() > MAX_DETAIL_BYTES {
            break;
        }
        kept.push(c);
    }
    let kept = kept.trim();
    (!kept.is_empty()).then(|| kept.to_owned())
}

/// What a route log line counts.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Phase {
    /// The dial's first attempt.
    Connect,
    /// A later attempt of the same dial, after a backoff.
    Reconnect,
    /// The established session's carrier reattach.
    Resume,
    /// A failed search for an established session's next route
    /// (`CarrierRoutes::next_group`): the session's next resume runs on the
    /// carrier it had, so this line says why no other one took over.
    Discover,
}

impl Phase {
    fn name(self) -> &'static str {
        match self {
            Self::Connect => "connect",
            Self::Reconnect => "reconnect",
            Self::Resume => "resume",
            Self::Discover => "discover",
        }
    }

    /// The phase of a dial's `attempt` (1 for the first).
    pub(super) fn of_attempt(attempt: u32) -> Self {
        if attempt <= 1 { Self::Connect } else { Self::Reconnect }
    }
}

/// The route log line, one per attempt, on stderr after the reply line (the
/// Cloud app server keeps the dial's stderr in the `cmux/cloud` app log):
/// `cloud.connect route=carrier machine=<vm_id> phase=<connect|reconnect|resume> outcome=<ok|error_code> ms=<n>`,
/// and for a failed attempt ` detail=<code>` after `ms`, when [`detail_code`]
/// names one. `detail` is the failure's own text, never written here.
pub(super) fn route_line(
    machine: &str,
    phase: Phase,
    outcome: Option<Step>,
    detail: Option<&str>,
    elapsed: Duration,
) -> String {
    let detail = outcome
        .and(detail)
        .and_then(detail_code)
        .map_or_else(String::new, |code| format!(" detail={code}"));
    format!(
        "cloud.connect route=carrier machine={machine} phase={} outcome={} ms={}{detail}\n",
        phase.name(),
        outcome.map_or("ok", Step::error_code),
        elapsed.as_millis()
    )
}

/// The longest route-line detail code.
const MAX_DETAIL_CODE: usize = 24;

/// The tunnel hop `cmux wg dial` names in ssh's stderr, and its code.
const WG_HOPS: [(&str, &str); 2] = [
    ("no wireguard handshake with the vm", "wg_no_handshake"),
    // No "handshake": a cut stderr tail can end at "after the WireGuard".
    ("tcp connect timed out after the wireguard", "wg_connect_timeout"),
];

/// A carrier key the platform refused until the VM's mesh access rules
/// admit devices (cmux-platform#2780), and its code: not a bare 503, nor the
/// WireGuard hop's timeout a key handed out early would end in.
const MESH_PENDING: (&str, &str) = (super::answer::SSH_MESH_PENDING, "ssh_mesh_pending");

/// Why an attempt failed, as one short code of `[a-z0-9_]` (at most
/// [`MAX_DETAIL_CODE`]): the relay's WebSocket close code (`1013`), an HTTP
/// status (`http_503`), the relay's error code (`slot_busy`), or a fixed
/// word for a local failure. Anything else is `other`; no text at all is
/// `None`. Only these codes leave the failure text, so no ticket, grant or
/// token can.
pub(super) fn detail_code(detail: &str) -> Option<String> {
    let detail = detail.trim();
    if detail.is_empty() {
        return None;
    }
    let lower = detail.to_ascii_lowercase();
    let digits_after = |marker: &str| -> Option<String> {
        let (_, rest) = lower.split_once(marker)?;
        let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
        (!digits.is_empty() && digits.len() <= 5).then_some(digits)
    };
    if let Some(code) = digits_after("(close ") {
        return Some(code);
    }
    if lower.contains(MESH_PENDING.0) {
        return Some(MESH_PENDING.1.into());
    }
    // ssh exits 255 for any failure of its own; when `cmux wg dial` (its
    // ProxyCommand) said which tunnel hop failed (`provider::socks::
    // hub_reply_reason`, in ssh's stderr), that hop is the code instead.
    for (marker, word) in WG_HOPS {
        if lower.contains(marker) {
            return Some(word.into());
        }
    }
    // How an ssh run exited when its link ended (`the ssh link ended (ssh
    // exit 255)`): 255 is ssh's own failure, any other the remote command's.
    if let Some(code) = digits_after("(ssh exit ") {
        return Some(format!("exit_{code}"));
    }
    if let Some(signal) = digits_after("(ssh signal ") {
        return Some(format!("signal_{signal}"));
    }
    if let Some(status) = digits_after("http status ").or_else(|| digits_after("answered ")) {
        return Some(format!("http_{status}"));
    }
    if let Some((_, rest)) = lower.split_once("(relay code ") {
        let code: String = rest
            .chars()
            .take_while(|c| *c != ')')
            .map(|c| if c == '-' { '_' } else { c })
            .collect();
        let token = !code.is_empty()
            && code.len() <= MAX_DETAIL_CODE
            && code.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_');
        return Some(if token { code } else { "other".into() });
    }
    let word = [
        // The session's own resume errors (`ConnectionError`, `SessionError`):
        // a resume that ends on one names it, not `other`.
        ("reconnect deadline expired", "resume_deadline"),
        ("stale connection generation", "stale_generation"),
        ("connection generation changed", "generation_changed"),
        ("generation exhausted", "generation_exhausted"),
        ("no longer has the requested logical session", "session_gone"),
        ("too many connected clients", "daemon_full"),
        ("replay buffer is full", "replay_full"),
        ("delivery window is full", "window_full"),
        ("outbound queue is full", "queue_full"),
        ("sequence gap", "sequence_gap"),
        ("frame belongs to another session", "wrong_session"),
        ("outbound scheduler closed", "scheduler_closed"),
        ("invalid session frame", "invalid_frame"),
        ("ssh bootstrap failed", "ssh_bootstrap"),
        ("does not support", "unsupported_auth"),
        ("no reconnect routes", "no_routes"),
        ("no such route", "no_route"),
        ("no transport provider handles", "no_provider"),
        ("ssh connection group is closed", "ssh_group_closed"),
        ("could not start ssh", "ssh_spawn"),
        ("closed the link before its welcome", "no_welcome"),
        ("closed the link before link-ready", "no_link_ready"),
        ("link closed during handshake", "handshake_closed"),
        ("link is closed", "link_closed"),
        ("did not finish within", "open_timeout"),
        ("network changed", "network_changed"),
        ("link protocol failed", "link_protocol"),
        ("noise handshake", "noise"),
        ("authorization failed", "unauthorized"),
        ("connection is closed", "closed"),
        ("connection refused", "connect_refused"),
        ("tls error", "tls"),
        ("deadline passed", "deadline"),
        ("timed out", "timeout"),
        ("authentication was rejected", "rejected"),
        ("rejected the authenticated", "rejected"),
        ("websocket closed", "closed"),
        ("connection closed", "closed"),
        ("read failed", "closed"),
        ("i/o error", "io"),
        ("daemon key", "daemon_key"),
    ]
    .into_iter()
    .find(|(marker, _)| lower.contains(marker))
    .map_or("other", |(_, word)| word);
    Some(word.into())
}

/// How long each step of one attempt took. A step the attempt never
/// started is zero; the step it was in when it failed (or the deadline cut
/// it) runs to the moment the line is written.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) struct PhaseTimes {
    /// The carrier answer: asked of cmux-platform, or taken from a handed-over one.
    pub ticket: Duration,
    /// The relay provider's control socket.
    pub relay: Duration,
    /// The first lane's Connect until the relay allocates it (it parks
    /// until the machine's daemon registers) and the circuit joins.
    pub parked: Duration,
    /// From the first allocated lane to the session up: the Noise handshake,
    /// the grant's admission and the other lanes.
    pub handshake: Duration,
    /// The mux control stream's open on the session.
    pub mux: Duration,
    /// Physical lane links opened.
    pub lanes: u32,
}

/// What a phases line counts: a dial's attempt, or (in `serve`) a socket
/// connection carried on the session an earlier connection dialed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum PhasesOf {
    Attempt(Phase),
    /// A stream on the held session: no ticket, relay or handshake.
    Stream,
}

/// The per-step line, appended only to the connect log beside each route
/// line (never on stderr, whose lines `dial` and `serve` pin):
/// `carrier.phases machine=<vm_id> phase=<connect|reconnect|stream> carrier=relay:<i> outcome=<ok|error_code> ticket_ms=<n> relay_ms=<n> parked_ms=<n> handshake_ms=<n> mux_ms=<n> lanes=<n> ms=<n> net=<wifi|wired|cell|other|unknown> region=<relay host|unknown>`.
/// `net` and `region` (RFD 0223 row 1, Mac-side connect by network and region) come last, so
/// readers that take the earlier fields by key read the line as before. `net` is this machine's
/// primary interface kind ([`super::net_kind`]); `region` is the relay host the answer named
/// (`relay+do://<host>`; the Durable Object's colo is not in the answer), or `unknown`.
/// `carrier` is the relay's index in the answer's relay list (one relay
/// today, so `relay:0`). It holds no `cloud.connect`, so readers of the
/// route line (cmuxterm-hq's start matrix fails any `cloud.connect` line of
/// another shape) never see it.
pub(super) fn phases_line(
    machine: &str,
    of: PhasesOf,
    outcome: Option<Step>,
    times: PhaseTimes,
    elapsed: Duration,
    relay: Option<&str>,
) -> String {
    phases_line_on(machine, of, outcome, times, elapsed, super::net_kind::current(), relay)
}

/// [`phases_line`] with the `net` tag given (tests).
pub(super) fn phases_line_on(
    machine: &str,
    of: PhasesOf,
    outcome: Option<Step>,
    times: PhaseTimes,
    elapsed: Duration,
    net: &str,
    relay: Option<&str>,
) -> String {
    let region =
        relay.filter(|r| !r.is_empty() && !r.contains(char::is_whitespace)).unwrap_or("unknown");
    let phase = match of {
        PhasesOf::Attempt(phase) => phase.name(),
        PhasesOf::Stream => "stream",
    };
    format!(
        "carrier.phases machine={machine} phase={phase} carrier=relay:0 outcome={} ticket_ms={} relay_ms={} parked_ms={} handshake_ms={} mux_ms={} lanes={} ms={} net={net} region={region}\n",
        outcome.map_or("ok", Step::error_code),
        times.ticket.as_millis(),
        times.relay.as_millis(),
        times.parked.as_millis(),
        times.handshake.as_millis(),
        times.mux.as_millis(),
        times.lanes,
        elapsed.as_millis()
    )
}

/// The local mux payload byte counts for one `carrier serve` socket connection.
/// These are measured at the Unix-socket boundary, after the caller's
/// `cmux.protocol/2` framing has been assembled and before the carrier's
/// encrypted transport framing.  They intentionally do not include relay,
/// Noise, TLS, WebSocket or IP overhead.
pub(super) fn bytes_line(machine: &str, sent: u64, received: u64) -> String {
    format!(
        "carrier.bytes machine={machine} phase=stream sent_bytes={sent} received_bytes={received}\n"
    )
}

/// `line` (a phases line, newline-ended) with ` ticket_split=<name:ms,...>` last when the
/// platform split the ticket, so readers that take the earlier fields by key read it as before.
pub(super) fn with_ticket_split(mut line: String, split: Option<&str>) -> String {
    if let Some(split) = split {
        let at = line.len() - usize::from(line.ends_with('\n'));
        line.insert_str(at, &format!(" ticket_split={split}"));
    }
    line
}

/// The carriers line, appended only to the connect log after an attempt's
/// phases line (and after each resume's route line):
/// `carrier.routes machine=<vm_id> phase=<connect|reconnect|resume> [ssh=<on|no_candidate|no_tunnel|no_key>] carrier=<relay:0|ssh:0|none> outcome=<ok|error_code> [why=<codes>] [ssh_stderr="<tail>"]`.
/// `ssh` says whether the attempt had the ssh backup route and, when not,
/// why it was left out (a resume rotates over the routes its dial built, so
/// it has none). `carrier` is the route that carried the attempt or resume,
/// `none` when it failed. It holds neither `cloud.connect` nor
/// `carrier.phases`, so readers that pin those lines' shapes (cmuxterm-hq's
/// start matrix) never take it for one of theirs.
pub(super) fn routes_line(
    machine: &str,
    phase: Phase,
    ssh: Option<&str>,
    carrier: Option<&str>,
    outcome: Option<Step>,
    detail: Option<&str>,
) -> String {
    routes_line_on(machine, phase, ssh, carrier, None, outcome, detail)
}

/// [`routes_line`] of a failed resume that ran on route `tried` (`relay:0`,
/// `ssh:0`): each `why` code the failure's text does not place on a route
/// is placed on `tried` (`relay_link_closed`), so a resume that kept
/// failing on a dead carrier says which one.
pub(super) fn routes_line_on(
    machine: &str,
    phase: Phase,
    ssh: Option<&str>,
    carrier: Option<&str>,
    tried: Option<&str>,
    outcome: Option<Step>,
    detail: Option<&str>,
) -> String {
    let ssh = ssh.map_or_else(String::new, |ssh| format!(" ssh={ssh}"));
    let tried = tried.and_then(route_word);
    let why = detail
        .filter(|_| outcome.is_some())
        .and_then(|detail| why_codes_on(detail, tried))
        .map_or_else(String::new, |why| format!(" why={why}"));
    let said = detail
        .and_then(cmux_remote::provider::ssh_stderr_of)
        .map(cmux_remote::provider::one_line)
        .filter(|said| !said.is_empty())
        .map_or_else(String::new, |said| format!(" ssh_stderr=\"{}\"", last_chars(&said)));
    format!(
        "carrier.routes machine={machine} phase={}{ssh} carrier={} outcome={}{why}{said}\n",
        phase.name(),
        carrier.unwrap_or("none"),
        outcome.map_or("ok", Step::error_code),
    )
}

/// Why a failed attempt or resume failed, as fixed codes only (never the
/// failure's own text): one per distinct route failure in it, comma-joined,
/// in the order the routes failed. A carrier ssh failure says which of its
/// steps stopped it (`ssh_refused`: the platform dropped the route;
/// `ssh_key_timeout`/`ssh_key`: the key was not authorized; `killed`: the
/// route was killed), followed by the platform's refusal when it named one
/// (`ssh_refused_403_auth_forbidden`, [`platform_refusal`]); anything else
/// is its [`detail_code`], after the route it failed on when the route
/// runner named one ([`route_of`]). A captured ssh
/// stderr tail is left out: it has its own quoted field.
#[cfg(test)]
pub(super) fn why_codes(detail: &str) -> Option<String> {
    why_codes_on(detail, None)
}

/// [`why_codes`], with `tried` (`relay` or `ssh`) the route of every code
/// the text names no route for.
pub(super) fn why_codes_on(detail: &str, tried: Option<&'static str>) -> Option<String> {
    const MAX_WHY_CODES: usize = 4;
    let mut rest = detail;
    let mut text = String::new();
    while let Some((before, after)) = rest.split_once(cmux_remote::provider::SSH_STDERR_MARK) {
        let quoted = after.strip_prefix('"').and_then(|quoted| quoted.split_once('"'));
        // The stderr stays out, but the tunnel hop it names (only the fixed
        // marker) joins the part it explains, so `exit_255` becomes the hop.
        let said = quoted.map_or(String::new(), |(said, _)| said.to_ascii_lowercase());
        match WG_HOPS.iter().find(|(marker, _)| said.contains(marker)) {
            Some((marker, _)) => {
                text.push_str(before.trim_end().trim_end_matches(';'));
                text.push(' ');
                text.push_str(marker);
            }
            None => text.push_str(before),
        }
        rest = quoted.map_or("", |(_, tail)| tail);
    }
    text.push_str(rest);
    let mut codes: Vec<String> = Vec::new();
    for part in text.split("; ") {
        let lower = part.to_ascii_lowercase();
        let code = [
            MESH_PENDING,
            ("carrier ssh route dropped", "ssh_refused"),
            ("carrier ssh key: no authorization within", "ssh_key_timeout"),
            ("carrier ssh key:", "ssh_key"),
            ("the carrier route was killed", "killed"),
        ]
        .into_iter()
        .find(|(marker, _)| lower.contains(marker))
        .map(|(_, code)| match platform_refusal(&lower) {
            Some(refusal) if code != MESH_PENDING.1 => format!("{code}_{refusal}"),
            _ => code.to_string(),
        })
        .or_else(|| {
            detail_code(part).map(|code| match route_of(&lower).or(tried) {
                Some(route) if !code.starts_with(route) => format!("{route}_{code}"),
                _ => code,
            })
        });
        if let Some(code) = code.filter(|code| !codes.contains(code)) {
            codes.push(code);
        }
    }
    codes.truncate(MAX_WHY_CODES);
    (!codes.is_empty()).then(|| codes.join(","))
}

/// Which route a part of the route runner's "all reconnect route providers
/// failed: <route>: <error>; <route>: <error>" names, by its scheme only
/// (`relay` or `ssh`), so a resume that failed on both routes says which
/// failure was whose (`relay_other,ssh_bootstrap`).
fn route_of(lower: &str) -> Option<&'static str> {
    let rest = lower
        .split_once("all reconnect route providers failed: ")
        .map_or(lower, |(_, rest)| rest)
        .trim_start();
    if rest.starts_with("ssh://") {
        Some("ssh")
    } else if rest.starts_with("relay+") || rest.starts_with("relay://") {
        Some("relay")
    } else {
        None
    }
}

/// The route word of a connect log carrier (`relay:0` is `relay`, `ssh:0`
/// is `ssh`; `none` and anything else is none).
fn route_word(carrier: &str) -> Option<&'static str> {
    match carrier.split(':').next() {
        Some("relay") => Some("relay"),
        Some("ssh") => Some("ssh"),
        _ => None,
    }
}

/// The platform's refusal in a carrier ssh failure (`cmux-platform answered
/// 403 auth.forbidden`, [`super::answer::read_ssh_endpoint`]) as one code,
/// `403_auth_forbidden`: which of ssh-endpoint's refusals dropped the route.
/// Only a 3-digit status and a code of `[a-z0-9._]` (cmux-platform's own
/// fixed codes) are kept; anything else is no code.
fn platform_refusal(lower: &str) -> Option<String> {
    const MAX_REFUSAL_CODE: usize = 40;
    let (_, rest) = lower.split_once("cmux-platform answered ")?;
    let (status, rest) = rest.split_once(' ')?;
    let code = rest.split(|c: char| c.is_whitespace() || c == ';').next()?;
    let status_ok = status.len() == 3 && status.bytes().all(|b| b.is_ascii_digit());
    let code_ok = !code.is_empty()
        && code.len() <= MAX_REFUSAL_CODE
        && code
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'.' || b == b'_');
    (status_ok && code_ok).then(|| format!("{status}_{}", code.replace('.', "_")))
}

/// The most of a captured ssh stderr line a `carrier.routes` line keeps:
/// its end, where ssh says why it stopped.
const MAX_SSH_STDERR_CHARS: usize = 240;

fn last_chars(line: &str) -> String {
    let kept: Vec<char> = line.chars().rev().take(MAX_SSH_STDERR_CHARS).collect();
    kept.into_iter().rev().collect()
}

/// `--answer-fd`: 0 (stdin) or a descriptor past stderr, in decimal.
pub(super) fn parse_answer_fd(text: &str) -> Option<i32> {
    if !text.bytes().all(|b| b.is_ascii_digit()) || text.len() > 9 {
        return None;
    }
    let fd: i32 = text.parse().ok()?;
    (fd == 0 || fd > 2).then_some(fd)
}

/// `--deadline-ms N`: 1..=[`MAX_DEADLINE_MS`].
pub(super) fn parse_deadline(text: &str) -> Option<Duration> {
    let ms: u64 = text.parse().ok()?;
    (1..=MAX_DEADLINE_MS).contains(&ms).then(|| Duration::from_millis(ms))
}

/// `vm_` and 20 lowercase letters or digits.
pub(super) fn valid_machine(id: &str) -> bool {
    id.strip_prefix("vm_").is_some_and(|tail| {
        tail.len() == 20 && tail.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
    })
}

/// `team_` and 20 lowercase hex digits (cmux-platform's team id).
pub(super) fn valid_team(id: &str) -> bool {
    id.strip_prefix("team_").is_some_and(|tail| {
        tail.len() == 20 && tail.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    })
}
