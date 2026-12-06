//! OSC 52 clipboard reads through the terminal host (decision
//! CLIPBOARD-READ-BROKER). Deny by default: the user grants each read.
//!
//! Negotiation: a host advertises `supports_clipboard_read` in its discovery
//! record, and only then does a current-protocol daemon ask the owner token
//! for `ADMIN | CLIPBOARD_READ`, and only on the connection a surface keeps
//! (one-shot connections ask for `ADMIN`); an older host rejects the unknown
//! right bit, so it never sees it. The host enables deferred reads only while such
//! an owner connection is attached.
//!
//! Wire: `ClipboardReadRequest` (host to owner) carries `token:u64,
//! location:u8` (0 standard, 1 selection, 2 primary). `ClipboardReadReply`
//! (owner to host) carries `token:u64, outcome:u8` (0 refused, 1 granted)
//! and a text blob that a refusal ignores; longer than
//! [`MAX_CLIPBOARD_READ_BYTES`] is refused. Both use request id 0 and
//! sequence 0: the token names the read, and the request travels outside
//! both live sequences as a targeted frame, so the smart stream's cursor is
//! untouched.
//!
//! Host lifecycle: one open read per terminal; a read arriving while one is
//! open is refused at once. An open read is refused after
//! [`CLIPBOARD_READ_TIMEOUT`] on an injected clock, when its owner
//! disconnects, or when the terminal drains. Every answer is applied on the
//! parser thread, which flushes the OSC 52 reply to the PTY. When the host
//! refuses an open read itself (the timeout or the drain, never after a
//! reply or to a departed owner) it sends that owner `ClipboardReadCancel`
//! (`token:u64`, request id and sequence 0), so the daemon withdraws the
//! question it put to the user.
//!
//! Daemon side: each owner connection keeps the host's one pending read and
//! reports every change to the broker handler as a [`ClipboardReadSignal`]:
//! a request, or a cancel when the host withdrew it or the connection ended.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, Weak};
use std::thread;
use std::time::{Duration, Instant};

use ghostty_vt::Terminal;

use super::super::sys::HostStream;
use super::super::*;
use super::attachment::{HostAttachment, send_host_frame};
use super::codec::PayloadDecoder;
use super::control_responses::ControlResponses;
use super::host_shared::HostShared;
use super::host_state::HostTap;
use super::host_state::ParserCommand;
use ghostty_vt::{
    ClipboardLocation, ClipboardReadFn, ClipboardReadRequest, MAX_CLIPBOARD_READ_BYTES,
};
use std::sync::{MutexGuard, PoisonError};

/// A poisoned lock still guards consistent broker state (every critical
/// section leaves it whole), so the broker keeps working instead of
/// panicking on it.
pub fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// How long the user has to answer one read.
pub const CLIPBOARD_READ_TIMEOUT: Duration = Duration::from_secs(60);
pub const CLIPBOARD_READ_REFUSED: u8 = 0;
pub const CLIPBOARD_READ_GRANTED: u8 = 1;
pub const CLIPBOARD_READ_REQUEST_LEN: usize = size_of::<u64>() + 1;

/// What the owner connection tells the daemon broker about the host's read.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ClipboardReadSignal {
    /// The host asks the user about this read.
    Request(ClipboardReadRequest),
    /// The host refused the read with this token itself, or the connection
    /// that carried it ended: it can no longer be answered.
    Cancel(u64),
}

/// Called on the connection's frame reader thread; it must not block.
pub type ClipboardReadHandler = Arc<dyn Fn(ClipboardReadSignal) + Send + Sync>;

pub fn decode_clipboard_read_cancel(payload: &[u8]) -> anyhow::Result<u64> {
    let mut decoder = PayloadDecoder::new(payload);
    let token = decoder.u64()?;
    decoder.finish()?;
    anyhow::ensure!(token != 0, "clipboard read token is zero");
    Ok(token)
}

/// Sends the host's own refusal of `open` to the owner it asked, under the
/// broadcast lock like every targeted frame.
pub fn send_cancel(
    owners: &[ClipboardOwner],
    open: &OpenClipboardRead,
    broadcast_lock: &Mutex<()>,
) {
    let Some(owner) = owners.iter().find(|owner| owner.client == open.client) else { return };
    let frame = Frame::new(MessageKind::ClipboardReadCancel, open.token.to_le_bytes().to_vec());
    let _broadcast = lock(broadcast_lock);
    let _ = owner.tap.try_send(frame);
}

/// What an owner connection is for. The host asks its newest
/// `CLIPBOARD_READ` connection, so only the connection a surface keeps may
/// take that right; a one-shot connection would take the reads it cannot
/// answer and leave them to time out.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OwnerIntent {
    /// The surface's long-lived owner (launch, adoption, reconnect).
    Surface,
    /// One command, then disconnect (terminate an unadopted host).
    OneShot,
}

/// The rights a daemon asks of a host for one owner connection.
pub fn owner_rights_for(
    record: &TerminalHostRecord,
    protocol_version: u16,
    intent: OwnerIntent,
) -> CapabilityRights {
    if intent == OwnerIntent::Surface
        && protocol_version >= CLIPBOARD_READ_PROTOCOL_VERSION
        && record.supports_clipboard_read
    {
        CapabilityRights::ADMIN | CapabilityRights::CLIPBOARD_READ
    } else {
        CapabilityRights::ADMIN
    }
}

/// Rights the owner token may grant: any non-empty part of `ADMIN` as
/// before, and `CLIPBOARD_READ` only together with all of `ADMIN`.
pub fn owner_rights_allowed(requested: CapabilityRights) -> bool {
    if requested.contains(CapabilityRights::CLIPBOARD_READ) {
        requested == CapabilityRights::ADMIN | CapabilityRights::CLIPBOARD_READ
    } else {
        !requested.is_empty() && CapabilityRights::ADMIN.contains(requested)
    }
}

pub fn encode_clipboard_read_request(request: ClipboardReadRequest) -> Vec<u8> {
    let mut payload = Vec::with_capacity(CLIPBOARD_READ_REQUEST_LEN);
    payload.extend_from_slice(&request.token.to_le_bytes());
    payload.push(match request.location {
        ClipboardLocation::Standard => 0,
        ClipboardLocation::Selection => 1,
        ClipboardLocation::Primary => 2,
    });
    payload
}

pub fn decode_clipboard_read_request(
    payload: &[u8],
) -> anyhow::Result<ClipboardReadRequest> {
    let mut decoder = PayloadDecoder::new(payload);
    let token = decoder.u64()?;
    let location = match decoder.u8()? {
        0 => ClipboardLocation::Standard,
        1 => ClipboardLocation::Selection,
        2 => ClipboardLocation::Primary,
        _ => anyhow::bail!("unknown clipboard location"),
    };
    decoder.finish()?;
    anyhow::ensure!(token != 0, "clipboard read token is zero");
    Ok(ClipboardReadRequest { token, location })
}

/// `None`, or text over the cap, is a refusal.
pub fn encode_clipboard_read_reply(token: u64, text: Option<&[u8]>) -> Vec<u8> {
    let text = text.filter(|text| text.len() <= MAX_CLIPBOARD_READ_BYTES);
    let body = text.unwrap_or_default();
    let mut payload = Vec::with_capacity(13 + body.len());
    payload.extend_from_slice(&token.to_le_bytes());
    payload.push(if text.is_some() { CLIPBOARD_READ_GRANTED } else { CLIPBOARD_READ_REFUSED });
    payload.extend_from_slice(&(body.len() as u32).to_le_bytes());
    payload.extend_from_slice(body);
    payload
}

pub fn decode_clipboard_read_reply(
    payload: &[u8],
) -> anyhow::Result<(u64, Option<Vec<u8>>)> {
    let mut decoder = PayloadDecoder::new(payload);
    let token = decoder.u64()?;
    let outcome = decoder.u8()?;
    let text = decoder.blob()?;
    decoder.finish()?;
    let text = match outcome {
        CLIPBOARD_READ_REFUSED => None,
        CLIPBOARD_READ_GRANTED if text.len() <= MAX_CLIPBOARD_READ_BYTES => Some(text.to_vec()),
        CLIPBOARD_READ_GRANTED => None,
        _ => anyhow::bail!("unknown clipboard read outcome"),
    };
    Ok((token, text))
}

/// The host's time source for the read timeout. Tests inject a fake.
pub trait ClipboardClock: Send + Sync {
    fn now(&self) -> Instant;

    /// Waits on `changed` until it is notified or `timeout` passes on this
    /// clock.
    fn wait_timeout<'a>(
        &self,
        changed: &Condvar,
        state: MutexGuard<'a, ClipboardReadState>,
        timeout: Duration,
    ) -> MutexGuard<'a, ClipboardReadState>;

    /// Waits on `changed` until it is notified (no read is open).
    fn wait<'a>(
        &self,
        changed: &Condvar,
        state: MutexGuard<'a, ClipboardReadState>,
    ) -> MutexGuard<'a, ClipboardReadState> {
        changed.wait(state).unwrap_or_else(PoisonError::into_inner)
    }
}

pub struct SystemClock;

impl ClipboardClock for SystemClock {
    fn now(&self) -> Instant {
        Instant::now()
    }

    fn wait_timeout<'a>(
        &self,
        changed: &Condvar,
        state: MutexGuard<'a, ClipboardReadState>,
        timeout: Duration,
    ) -> MutexGuard<'a, ClipboardReadState> {
        changed.wait_timeout(state, timeout).unwrap_or_else(PoisonError::into_inner).0
    }
}

pub struct ClipboardOwner {
    pub client: u64,
    pub tap: HostTap,
}

pub struct OpenClipboardRead {
    pub token: u64,
    pub client: u64,
    pub deadline: Instant,
}

#[derive(Default)]
pub struct ClipboardReadState {
    /// Attached `CLIPBOARD_READ` connections; the newest one is asked. A
    /// transient owner connection therefore cannot strand the long-lived
    /// one when it leaves.
    pub owners: Vec<ClipboardOwner>,
    pub open: Option<OpenClipboardRead>,
    pub ended: bool,
    /// The timeout worker runs. It starts with the first read that opens,
    /// so a terminal that never reads the clipboard has no thread for it.
    pub timer_running: bool,
}

pub struct ClipboardReadsShared {
    pub state: Mutex<ClipboardReadState>,
    pub changed: Condvar,
    pub clock: Arc<dyn ClipboardClock>,
}

/// Host-side broker. Lock order: terminal, then this state, then the
/// host's broadcast lock.
pub struct ClipboardReads {
    pub shared: Arc<ClipboardReadsShared>,
    /// Reads the terminal reported during the current `vt_write`.
    pub queued: Arc<Mutex<Vec<ClipboardReadRequest>>>,
    /// The host whose open reads time out ([`Self::bind_timer`]).
    timer_host: OnceLock<Weak<HostShared>>,
}

impl ClipboardReads {
    pub fn new(clock: Arc<dyn ClipboardClock>) -> Self {
        Self {
            shared: Arc::new(ClipboardReadsShared {
                state: Mutex::new(ClipboardReadState::default()),
                changed: Condvar::new(),
                clock,
            }),
            queued: Arc::new(Mutex::new(Vec::new())),
            timer_host: OnceLock::new(),
        }
    }

    /// The terminal callback: it runs inside `vt_write`, so it only queues.
    pub fn callback(&self) -> ClipboardReadFn {
        let queued = self.queued.clone();
        Box::new(move |request| lock(&queued).push(request))
    }

    #[cfg(any(test, feature = "test-support"))]
    #[cfg_attr(all(feature = "test-support", not(test)), allow(dead_code))]
    pub fn owner_count_for_test(&self) -> usize {
        lock(&self.shared.state).owners.len()
    }

    #[cfg(any(test, feature = "test-support"))]
    #[cfg_attr(all(feature = "test-support", not(test)), allow(dead_code))]
    pub fn open_token_for_test(&self) -> Option<u64> {
        lock(&self.shared.state).open.as_ref().map(|open| open.token)
    }

    #[cfg(any(test, feature = "test-support"))]
    #[cfg_attr(all(feature = "test-support", not(test)), allow(dead_code))]
    pub fn notify_timer(&self) {
        let _state = lock(&self.shared.state);
        self.shared.changed.notify_all();
    }

    /// Parser thread, terminal locked, right after `vt_write`: asks the
    /// newest owner about the first read, refuses the rest.
    pub fn dispatch(&self, term: &mut Terminal, broadcast_lock: &Mutex<()>) {
        let requests = std::mem::take(&mut *lock(&self.queued));
        for request in requests {
            if !self.open(request, broadcast_lock) {
                term.complete_clipboard_read(request.token, None);
            }
        }
    }

    pub fn open(&self, request: ClipboardReadRequest, broadcast_lock: &Mutex<()>) -> bool {
        let mut state = lock(&self.shared.state);
        if state.ended || state.open.is_some() {
            return false;
        }
        if state.owners.is_empty() || !self.ensure_timer(&mut state) {
            return false;
        }
        let Some(owner) = state.owners.last() else { return false };
        // The sixty seconds start before the owner can see the read, so the
        // deadline never trails the request it bounds.
        let deadline = self.shared.clock.now() + CLIPBOARD_READ_TIMEOUT;
        let frame =
            Frame::new(MessageKind::ClipboardReadRequest, encode_clipboard_read_request(request));
        let client = owner.client;
        // Same serialization as other targeted frames: never between a
        // legacy Output/Resized and its Colors.
        if !{
            let _broadcast = lock(broadcast_lock);
            owner.tap.try_send(frame)
        } {
            return false;
        }
        state.open = Some(OpenClipboardRead { token: request.token, client, deadline });
        self.shared.changed.notify_all();
        true
    }

    /// A connection granted `CLIPBOARD_READ` joined: reads are deferred
    /// from now on and asked of it.
    pub fn register_owner(&self, term: &Mutex<Terminal>, client: u64, tap: HostTap) {
        let mut term = lock(term);
        let mut state = lock(&self.shared.state);
        if state.ended {
            return;
        }
        state.owners.push(ClipboardOwner { client, tap });
        term.set_clipboard_reads_deferred(true);
    }

    /// Any connection left. Returns the open read it owned, which the
    /// caller refuses on the parser thread. The last owner turns deferral
    /// off, so reads are ignored again.
    pub fn unregister_owner(&self, term: &Mutex<Terminal>, client: u64) -> Option<u64> {
        if !lock(&self.shared.state).owners.iter().any(|owner| owner.client == client) {
            return None;
        }
        let mut term = lock(term);
        let mut state = lock(&self.shared.state);
        state.owners.retain(|owner| owner.client != client);
        if state.owners.is_empty() {
            term.set_clipboard_reads_deferred(false);
        }
        let open = state.open.take_if(|open| open.client == client)?;
        self.shared.changed.notify_all();
        Some(open.token)
    }

    pub fn take_open(&self, client: u64, token: u64) -> bool {
        let mut state = lock(&self.shared.state);
        let taken = state.open.take_if(|open| open.client == client && open.token == token);
        self.shared.changed.notify_all();
        taken.is_some()
    }

    /// Parser thread, at the terminal's end: refuses every open and queued
    /// read, cancels the open one with its owner, and stops the timer.
    pub fn end(&self, term: &mut Terminal, broadcast_lock: &Mutex<()>) {
        let mut tokens: Vec<u64> =
            std::mem::take(&mut *lock(&self.queued)).iter().map(|r| r.token).collect();
        {
            let mut state = lock(&self.shared.state);
            state.ended = true;
            if let Some(open) = state.open.take() {
                send_cancel(&state.owners, &open, broadcast_lock);
                tokens.push(open.token);
            }
            state.owners.clear();
            self.shared.changed.notify_all();
        }
        term.set_clipboard_reads_deferred(false);
        for token in tokens {
            term.complete_clipboard_read(token, None);
        }
    }
}

/// Daemon side, one per owner connection: whether the connection negotiated
/// `CLIPBOARD_READ`, and the host's open read. A newer request replaces an
/// older one, which the host has already refused by its timeout.
#[derive(Default)]
pub struct ClipboardReadInbox {
    pub negotiated: AtomicBool,
    pub pending: Mutex<Option<ClipboardReadRequest>>,
    pub handler: Mutex<Option<ClipboardReadHandler>>,
}

impl ClipboardReadInbox {
    pub fn signal(&self, signal: ClipboardReadSignal) {
        let handler = lock(&self.handler).clone();
        if let Some(handler) = handler {
            handler(signal);
        }
    }
}

/// The frame envelope every clipboard frame carries, in both directions.
pub fn clipboard_envelope_valid(frame: &Frame, protocol_version: u16) -> bool {
    frame.version == protocol_version
        && frame.flags == 0
        && frame.request_id == 0
        && frame.sequence == 0
}

impl ControlResponses {
    pub fn with_clipboard_reads(negotiated: bool) -> Self {
        let responses = Self::new();
        responses.clipboard_reads.negotiated.store(negotiated, Ordering::Release);
        responses
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn negotiate_clipboard_reads_for_test(&self) {
        self.clipboard_reads.negotiated.store(true, Ordering::Release);
    }

    pub fn clipboard_reads_negotiated(&self) -> bool {
        self.clipboard_reads.negotiated.load(Ordering::Acquire)
    }

    /// Installs the broker's handler for this connection's reads.
    pub fn set_clipboard_read_handler(&self, handler: ClipboardReadHandler) {
        *lock(&self.clipboard_reads.handler) = Some(handler);
    }

    /// The connection's frame reader got a `ClipboardReadRequest`. False
    /// ends the connection: unnegotiated, or a malformed envelope or payload.
    pub fn accept_clipboard_read_request(
        &self,
        frame: &Frame,
        protocol_version: u16,
    ) -> bool {
        if !self.clipboard_reads_negotiated() || !clipboard_envelope_valid(frame, protocol_version)
        {
            return false;
        }
        let Ok(request) = decode_clipboard_read_request(&frame.payload) else {
            return false;
        };
        *lock(&self.clipboard_reads.pending) = Some(request);
        self.clipboard_reads.signal(ClipboardReadSignal::Request(request));
        true
    }

    /// The connection's frame reader got a `ClipboardReadCancel`. A cancel
    /// for a read that is no longer pending (answered, or replaced) is stale
    /// and ignored. False ends the connection, as for a request.
    pub fn accept_clipboard_read_cancel(
        &self,
        frame: &Frame,
        protocol_version: u16,
    ) -> bool {
        if !self.clipboard_reads_negotiated() || !clipboard_envelope_valid(frame, protocol_version)
        {
            return false;
        }
        let Ok(token) = decode_clipboard_read_cancel(&frame.payload) else {
            return false;
        };
        if self.take_clipboard_read(token) {
            self.clipboard_reads.signal(ClipboardReadSignal::Cancel(token));
        }
        true
    }

    /// The connection's stream ended: its host refused the pending read, so
    /// the broker withdraws it.
    pub fn end_clipboard_reads(&self) {
        let pending = lock(&self.clipboard_reads.pending).take();
        if let Some(pending) = pending {
            self.clipboard_reads.signal(ClipboardReadSignal::Cancel(pending.token));
        }
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn pending_clipboard_read(&self) -> Option<ClipboardReadRequest> {
        *lock(&self.clipboard_reads.pending)
    }

    pub fn take_clipboard_read(&self, token: u64) -> bool {
        self.clipboard_reads
            .pending
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take_if(|pending| pending.token == token)
            .is_some()
    }
}

impl ClipboardReads {
    /// Binds the timeout worker to `host` (whose broker this is), before
    /// its parser runs. The worker starts with the first read that opens.
    pub fn bind_timer(&self, host: &Arc<HostShared>) {
        let _ = self.timer_host.set(Arc::downgrade(host));
    }

    /// Under the state lock, before a read opens: starts the timeout worker
    /// if it does not run yet. It blocks until the earliest deadline or a
    /// state change and exits when the terminal drains. False when no thread
    /// could start: the read is then refused, never left open without its
    /// bound. A broker bound to no host (unit tests of the broker alone)
    /// opens reads without a worker.
    fn ensure_timer(&self, state: &mut ClipboardReadState) -> bool {
        if state.timer_running {
            return true;
        }
        let Some(host) = self.timer_host.get() else { return true };
        let shared = self.shared.clone();
        let host = host.clone();
        // The worker's first step takes the state lock, which this caller
        // holds until the read is open, so it sees the read's deadline.
        let spawned = thread::Builder::new()
            .name("terminal-host-clipboard".into())
            .spawn(move || shared.run_timer(&host));
        match spawned {
            Ok(_) => {
                state.timer_running = true;
                true
            }
            Err(error) => {
                eprintln!(
                    "terminal-host: no thread for clipboard read timeouts; refusing: {error}"
                );
                false
            }
        }
    }

    #[cfg(any(test, feature = "test-support"))]
    #[cfg_attr(all(feature = "test-support", not(test)), allow(dead_code))]
    pub fn timer_running_for_test(&self) -> bool {
        lock(&self.shared.state).timer_running
    }
}

impl ClipboardReadsShared {
    pub fn run_timer(&self, host: &Weak<HostShared>) {
        let mut state = lock(&self.state);
        loop {
            if state.ended {
                return;
            }
            let Some(deadline) = state.open.as_ref().map(|open| open.deadline) else {
                state = self.clock.wait(&self.changed, state);
                continue;
            };
            let now = self.clock.now();
            if now < deadline {
                state = self.clock.wait_timeout(&self.changed, state, deadline - now);
                continue;
            }
            let Some(open) = state.open.take() else { continue };
            let Some(host) = host.upgrade() else { return };
            // Cancel before the slot can reopen, so the owner sees it ahead
            // of any later request.
            send_cancel(&state.owners, &open, &host.broadcast_lock);
            drop(state);
            let _ = host
                .parser_commands
                .send(ParserCommand::ClipboardReadComplete { token: open.token, text: None });
            drop(host);
            state = lock(&self.state);
        }
    }
}

impl HostShared {
    /// Refuses the open read of a connection that left (see `remove_client`).
    pub fn release_clipboard_owner(&self, client: u64) {
        if let Some(token) = self.clipboard.unregister_owner(&self.term, client) {
            let _ = self
                .parser_commands
                .send(ParserCommand::ClipboardReadComplete { token, text: None });
        }
    }

    /// One `ClipboardReadReply` from `client`. False closes the connection:
    /// it lacks the right or sent a malformed envelope or reply. Stale or
    /// unknown tokens, and tokens another connection was asked about, are
    /// ignored.
    pub fn apply_clipboard_read_reply(
        &self,
        client: u64,
        granted_rights: CapabilityRights,
        frame: &Frame,
        protocol_version: u16,
    ) -> bool {
        if !granted_rights.contains(CapabilityRights::CLIPBOARD_READ)
            || !clipboard_envelope_valid(frame, protocol_version)
        {
            return false;
        }
        let Ok((token, text)) = decode_clipboard_read_reply(&frame.payload) else {
            return false;
        };
        if self.clipboard.take_open(client, token) {
            let _ = self.parser_commands.send(ParserCommand::ClipboardReadComplete { token, text });
        }
        true
    }
}

impl HostAttachment {
    #[cfg(any(test, feature = "test-support"))]
    pub fn clipboard_reads_negotiated(&self) -> bool {
        self.control_responses.clipboard_reads_negotiated()
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn negotiate_clipboard_reads_for_test(&self) {
        self.control_responses.negotiate_clipboard_reads_for_test();
    }

    #[cfg(any(test, feature = "test-support"))]
    pub fn pending_clipboard_read(&self) -> Option<ClipboardReadRequest> {
        self.control_responses.pending_clipboard_read()
    }

    /// Answers the pending read `token`: `Some(text)` grants, `None`
    /// refuses. False, with nothing sent, when `token` is not pending.
    /// Tests only: production answers go through the broker's replier.
    #[cfg(any(test, feature = "test-support"))]
    pub fn complete_clipboard_read(
        &self,
        token: u64,
        text: Option<&[u8]>,
    ) -> std::io::Result<bool> {
        self.clipboard_replier().complete(token, text)
    }

    /// This connection's answering side, for the daemon broker.
    pub fn clipboard_replier(&self) -> ClipboardReplier {
        ClipboardReplier {
            writer: Arc::downgrade(&self.writer),
            responses: Arc::downgrade(&self.control_responses),
            protocol_version: self.protocol_version,
            input_order: self.input_order.clone(),
        }
    }
}

/// Answers one connection's reads without the surface's runtime lock, so
/// the broker may refuse a read on the frame reader thread. It holds the
/// connection weakly: once the attachment is gone it sends nothing, and it
/// never keeps the host socket open.
#[derive(Clone)]
pub struct ClipboardReplier {
    pub writer: Weak<Mutex<HostStream>>,
    pub responses: Weak<ControlResponses>,
    pub protocol_version: u16,
    /// The terminal's input port order: the reply goes after the keys the port took before it (S1.6b).
    pub input_order: Option<crate::surface::input_port::PortOrder>,
}

impl ClipboardReplier {
    /// Answers the pending read `token`: `Some(text)` grants, `None`
    /// refuses. False, with nothing sent, when `token` is not pending
    /// (answered, replaced, or the connection is gone).
    pub fn complete(&self, token: u64, text: Option<&[u8]>) -> std::io::Result<bool> {
        let (Some(writer), Some(responses)) = (self.writer.upgrade(), self.responses.upgrade())
        else {
            return Ok(false);
        };
        if !responses.take_clipboard_read(token) {
            return Ok(false);
        }
        let reply = encode_clipboard_read_reply(token, text);
        if let Some(order) = &self.input_order {
            order.barrier(super::attachment::input_order_deadline(None));
        }
        send_host_frame(&writer, self.protocol_version, MessageKind::ClipboardReadReply, &reply)?;
        Ok(true)
    }
}
