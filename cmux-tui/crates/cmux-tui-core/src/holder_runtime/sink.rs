//! One holder terminal's output queue on the daemon side.

use std::collections::{BTreeSet, VecDeque};
use std::io::{self, Read};
use std::sync::{Arc, Condvar, Mutex, OnceLock};

use cmux_holder::ExitStatus;
use cmux_holder::link::TerminalSink;
use cmux_holder::wire::ACK_EVERY;

use crate::panic_free::RecoverPoison;

/// A run of queued bytes: holder output from `offset` on, or bytes that
/// take no holder offset (`None`: a reopen seed, a prologue, a CAN for a
/// gap).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Run {
    len: usize,
    offset: Option<u64>,
}

/// The queue capacity an idle terminal may keep; a burst's goes once parsed.
const IDLE_QUEUE_BYTES: usize = 4 * 1024;
const IDLE_QUEUE_RUNS: usize = 16;

#[derive(Default)]
struct SinkState {
    /// Bytes for the parser, in order. The first `in_flight` of them were
    /// handed to the reader, which has not finished parsing them.
    bytes: VecDeque<u8>,
    /// `bytes` as runs, so each byte's holder offset (or none) is known.
    runs: VecDeque<Run>,
    in_flight: usize,
    /// Exclusive holder offset up to which numbered bytes are historical
    /// replay produced before this daemon attached (`HolderService::reattach`).
    replay_until: u64,
    /// A read contains either replay or live output, never both.
    in_flight_replay: bool,
    /// Offset after the newest byte received (the holder's numbering).
    received: u64,
    /// Offset after the last holder byte the parser finished parsing: the
    /// screen is exactly the output up to here (plus the unnumbered bytes
    /// parsed before it). Acknowledgements, snapshots and a hand-off to a
    /// new holder all start here, never at `received`.
    confirmed: u64,
    /// Offset last acknowledged to the holder.
    acked: u64,
    /// Offset of the newest screen snapshot handed to the holder.
    snapshot_base: u64,
    exit: Option<ExitStatus>,
    /// No holder streams this terminal any more (a holder restart failed).
    lost: bool,
    /// Lost because its shell was already gone when a new holder was to
    /// take it over: it died with the old holder (a reboot ends both), so
    /// no holder could ever see how it ended ([`HolderSink::lose_shell_gone`]).
    shell_gone: bool,
    /// The daemon is shutting down and leaves the terminal running.
    detached: bool,
    /// The shell state the newest holder prologue started with, until the reader takes it
    /// ([`HolderSink::take_handed_shell_state`]).
    handed_shell_state: Option<crate::terminal_activity::ShellActivitySnapshot>,
    /// Offsets where a holder died inside a PTY read that started there:
    /// the bytes it took are lost, and the output from each on does not
    /// follow the output before ([`HolderSink::cut_at`]). Only offsets the
    /// sink has not received up to yet (two holders can die before it
    /// catches up).
    cuts: BTreeSet<u64>,
    /// The newest cut whose CAN was queued, until a screen snapshot at or
    /// past it reached the holder: a restarted daemon replays the holder's
    /// ring from its prologue, and a ring replay across the cut would
    /// splice the bytes before and after it, so the prologue must move past
    /// it ([`HolderSink::snapshot_due`]).
    cut_unsnapshotted: Option<u64>,
    /// Where output is lost if the holder an ADOPT went to continues the
    /// dead holder's segment, and where if it starts a fresh ring instead:
    /// its ADOPTED answer says which ([`HolderSink::expect_adoption`]).
    adoption: Option<AdoptionCuts>,
    /// The terminal's reader, parked while the terminal is idle
    /// ([`HolderSink::park`]): run once the reader has something to read.
    parked: Option<Resume>,
}

/// What a parked reader runs to read again (it starts its own thread).
pub(crate) type Resume = Box<dyn FnOnce() + Send>;

/// The possible losses of one adoption sent to a holder that answers it
/// with ADOPTED ([`HolderSink::expect_adoption`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct AdoptionCuts {
    /// Where the adopted stream continues (the newest byte received).
    pub(super) resume: u64,
    /// The end of the dead holder's segment the ADOPT handed on, if it
    /// handed one: an answered ring that ends there (or past it) is that
    /// segment, continued.
    pub(super) handed_end: Option<u64>,
    /// The cut when the holder continues the handed segment: a read the
    /// dead holder died inside, at the segment's end.
    pub(super) continued: Option<u64>,
    /// The cut when the holder writes a fresh ring from `resume` instead of
    /// the handed segment: everything the dead holder read past it is lost
    /// too. `None` when nothing is lost then, or when it was marked already
    /// (the ADOPT handed no segment of the dead holder's).
    pub(super) fresh: Option<u64>,
}

/// Bytes the holder streamed for one terminal, waiting for the terminal's
/// reader thread, and the terminal's end. Bounded by credit: the sink
/// acknowledges what the parser parsed (every `ACK_EVERY` bytes), and the
/// holder sends at most `CREDIT_WINDOW` past the last acknowledgement, so a
/// terminal that prints faster than the daemon parses waits in its PTY
/// instead of growing this queue.
pub(crate) struct HolderSink {
    state: Mutex<SinkState>,
    changed: Condvar,
    /// Sends an acknowledgement to the current holder (set once the
    /// terminal has a channel).
    acker: OnceLock<Acker>,
}

/// Acknowledges to the holder that the parser read every byte before an
/// offset.
pub(crate) type Acker = Box<dyn Fn(u64) + Send + Sync>;

/// What the parser has not finished parsing, at one instant: the bytes a
/// new holder's prologue must carry (`crate::holder_runtime` re-adoption).
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Pending {
    /// [`HolderSink`]'s confirmed offset: the screen is the output up to it.
    pub(crate) confirmed: u64,
    /// The offset after the newest byte received.
    pub(crate) received: u64,
    /// The unnumbered bytes before the first holder byte not parsed yet (a
    /// seed the parser has not finished).
    pub(crate) head: Vec<u8>,
    /// Every byte not parsed yet, in order.
    pub(crate) all: Vec<u8>,
}

impl SinkState {
    /// The reader has bytes to take, or the end (or a detach) to see.
    fn readable(&self) -> bool {
        !self.bytes.is_empty() || self.exit.is_some() || self.detached || self.lost
    }

    fn push_numbered(&mut self, offset: u64, bytes: &[u8]) {
        if bytes.is_empty() {
            return;
        }
        self.bytes.extend(bytes);
        match self.runs.back_mut() {
            Some(Run { len, offset: Some(start) }) if *start + *len as u64 == offset => {
                *len += bytes.len();
            }
            _ => self.runs.push_back(Run { len: bytes.len(), offset: Some(offset) }),
        }
    }

    fn push_unnumbered(&mut self, bytes: &[u8]) {
        if bytes.is_empty() {
            return;
        }
        self.bytes.extend(bytes);
        match self.runs.back_mut() {
            Some(Run { len, offset: None }) => *len += bytes.len(),
            _ => self.runs.push_back(Run { len: bytes.len(), offset: None }),
        }
    }

    /// The reader finished parsing what it took: drop it from the queue
    /// and move the confirmed offset past its last holder byte.
    fn confirm(&mut self) {
        let mut left = std::mem::take(&mut self.in_flight);
        self.in_flight_replay = false;
        self.bytes.drain(..left.min(self.bytes.len()));
        while left > 0 {
            let Some(run) = self.runs.front_mut() else { break };
            let n = left.min(run.len);
            if let Some(offset) = run.offset.as_mut() {
                *offset += n as u64;
                self.confirmed = *offset;
            }
            run.len -= n;
            left -= n;
            if run.len == 0 {
                self.runs.pop_front();
            }
        }
        // An idle terminal keeps no queue: a burst's capacity goes once it
        // is parsed, not for the terminal's life.
        if self.bytes.is_empty() && self.bytes.capacity() > IDLE_QUEUE_BYTES {
            self.bytes = VecDeque::new();
        }
        if self.runs.is_empty() && self.runs.capacity() > IDLE_QUEUE_RUNS {
            self.runs = VecDeque::new();
        }
    }

    /// An acknowledgement is due for what the parser confirmed.
    fn due_ack(&mut self, can_ack: bool) -> Option<u64> {
        (can_ack && self.confirmed >= self.acked + ACK_EVERY).then(|| {
            self.acked = self.confirmed;
            self.confirmed
        })
    }

    /// A pending cut at the next byte to receive: queue its CAN now. One
    /// the stream already passed (a gap or a prologue moved past it) was
    /// cancelled by them.
    fn take_cut_at_received(&mut self) {
        loop {
            let Some(cut) = self.cuts.first().copied().filter(|cut| *cut <= self.received) else {
                return;
            };
            self.cuts.remove(&cut);
            if cut == self.received {
                eprintln!("cmux-tui: holder terminal lost output at {cut} (holder died reading)");
                self.push_unnumbered(&[CANCEL]);
                self.cut_unsnapshotted = Some(cut);
            }
        }
    }

    /// [`HolderSink::cut_at`] under the lock.
    fn cut(&mut self, at: u64) {
        if at < self.received {
            return;
        }
        self.cuts.insert(at);
        self.take_cut_at_received();
    }

    fn has_unnumbered(&self) -> bool {
        self.runs.iter().any(|run| run.offset.is_none())
    }

    /// How many leading bytes of `self.bytes` are historical replay:
    /// unnumbered runs (a reopen seed, a holder prologue, a gap CAN) plus
    /// numbered ring bytes strictly below `self.replay_until`.
    fn leading_replay_bytes(&self, limit: usize) -> usize {
        let mut total = 0usize;
        for run in &self.runs {
            if total >= limit {
                break;
            }
            match run.offset {
                None => total += run.len,
                Some(start) if start < self.replay_until => {
                    let within = (self.replay_until - start).min(run.len as u64) as usize;
                    total += within;
                    if within < run.len {
                        break;
                    }
                }
                Some(_) => break,
            }
        }
        total
    }

    fn pending(&self) -> Pending {
        let all: Vec<u8> = self.bytes.iter().copied().collect();
        let head_len: usize =
            self.runs.iter().take_while(|run| run.offset.is_none()).map(|run| run.len).sum();
        Pending {
            confirmed: self.confirmed,
            received: self.received,
            head: all.get(..head_len).unwrap_or(&all).to_vec(),
            all,
        }
    }
}

impl HolderSink {
    /// A sink whose next byte has offset `base`.
    pub(crate) fn new(base: u64) -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(SinkState {
                received: base,
                confirmed: base,
                acked: base,
                snapshot_base: base,
                ..SinkState::default()
            }),
            changed: Condvar::new(),
            acker: OnceLock::new(),
        })
    }

    /// Wake the reader after a change under `state`: a waiting one through
    /// the condvar, a parked one by running its resume (after the lock is
    /// released, so it may take it).
    fn wake(&self, mut state: std::sync::MutexGuard<'_, SinkState>) {
        let parked = state.parked.take();
        drop(state);
        self.changed.notify_all();
        if let Some(resume) = parked {
            resume();
        }
    }

    /// Acknowledge through `acker` from now on, starting with what the
    /// parser already parsed: the holder may be waiting for it.
    pub(crate) fn set_acker(&self, acker: Acker) {
        if self.acker.set(acker).is_err() {
            return;
        }
        let confirmed = {
            let mut state = self.state.lock().recover_poison();
            state.acked = state.acked.max(state.confirmed);
            state.confirmed
        };
        if let Some(acker) = self.acker.get() {
            acker(confirmed);
        }
    }

    /// Offset after the newest byte received.
    pub(crate) fn received(&self) -> u64 {
        self.state.lock().recover_poison().received
    }

    /// Offset after the last holder byte the parser finished parsing.
    pub(crate) fn confirmed(&self) -> u64 {
        self.state.lock().recover_poison().confirmed
    }

    /// The terminal ended or no holder streams it any more (set before
    /// [`Self::wait_end`] returns).
    pub(crate) fn has_ended(&self) -> bool {
        let state = self.state.lock().recover_poison();
        state.exit.is_some() || state.lost
    }

    /// The parser finished parsing every byte the reader took. The reader
    /// calls it right after it wrote them to the terminal, under the
    /// terminal lock, so whoever holds that lock sees a screen and a
    /// [`Self::pending`] that match exactly.
    pub(crate) fn confirm_parsed(&self) {
        self.state.lock().recover_poison().confirm();
    }

    /// Everything the parser has not finished parsing. Exact when called
    /// under the terminal lock (see [`Self::confirm_parsed`]): the screen is
    /// then the output up to [`Pending::confirmed`], and parsing
    /// [`Pending::all`] after it gives the screen at [`Pending::received`].
    pub(crate) fn pending(&self) -> Pending {
        self.state.lock().recover_poison().pending()
    }

    /// Bytes the parser reads before the holder's (an archived terminal's
    /// replay); they take no holder offset.
    /// The shell state a holder prologue handed on, once: the reader applies it to the
    /// terminal's metadata unless the shell's own marks came first
    /// (`TerminalMetadata::restore_handed_shell_state`).
    pub(crate) fn take_handed_shell_state(
        &self,
    ) -> Option<crate::terminal_activity::ShellActivitySnapshot> {
        self.state.lock().recover_poison().handed_shell_state.take()
    }

    /// A new shell's seed (the old screen it replaces) followed by a CAN, so
    /// the shell's first live byte never finishes a sequence the seed left
    /// open: a query cut at the seed's end (`ESC [` then a live `c`) would
    /// otherwise be completed, and answered, as live output
    /// (https://github.com/manaflow-ai/cmux/issues/86067).
    pub(crate) fn seed(&self, seed: &[u8]) {
        if seed.is_empty() {
            return;
        }
        let mut seeded = Vec::with_capacity(seed.len() + 1);
        seeded.extend_from_slice(seed);
        seeded.push(CANCEL);
        self.prepend(&seeded);
    }

    pub(crate) fn prepend(&self, seed: &[u8]) {
        if seed.is_empty() {
            return;
        }
        let mut state = self.state.lock().recover_poison();
        // Before the reader takes anything: a seed is set at the spawn.
        debug_assert_eq!(state.in_flight, 0, "a seed after the reader started");
        for byte in seed.iter().rev() {
            state.bytes.push_front(*byte);
        }
        match state.runs.front_mut() {
            Some(Run { len, offset: None }) => *len += seed.len(),
            _ => state.runs.push_front(Run { len: seed.len(), offset: None }),
        }
    }

    /// Mark numbered holder output strictly before `end` (the ring's end at
    /// reattach) as historical replay so the parser suppresses terminal query
    /// replies, bells, and notifications for bytes already produced before
    /// this daemon attached.
    pub(crate) fn set_replay_until(&self, end: u64) {
        let mut state = self.state.lock().recover_poison();
        state.replay_until = state.replay_until.max(end);
    }

    /// Whether the in-flight read contains historical replay.
    pub(crate) fn in_flight_replay(&self) -> bool {
        self.state.lock().recover_poison().in_flight_replay
    }

    /// A holder prologue is one unnumbered run. Its VT directory and the
    /// host marker that qualifies it may land in different reader buffers.
    /// Ask before confirm_parsed consumes the run.
    pub(crate) fn in_flight_splits_prologue(&self) -> bool {
        let state = self.state.lock().recover_poison();
        state.runs.front().is_some_and(|run| run.offset.is_none() && run.len > state.in_flight)
    }

    #[cfg(test)]
    pub(crate) fn read_for_test(&self, buf: &mut [u8]) -> usize {
        self.read(buf).0
    }

    /// The offset to snapshot the screen at now, if one is due: called by
    /// the terminal's reader before it reads again, when the parser has
    /// parsed every byte it was handed, so the screen is exactly the screen
    /// at that offset. Due once the stream went idle with
    /// [`SNAPSHOT_IDLE_BYTES`] parsed since the last snapshot, or after
    /// [`SNAPSHOT_EVERY_BYTES`] even while output keeps coming. None while
    /// unnumbered bytes (a seed, a prologue) wait: the screen is not the
    /// screen at any offset until they are parsed. Due at once, too, when
    /// the parser passed a cut ([`Self::cut_at`]) no snapshot is past yet:
    /// the holder's prologue must not leave the cut in the ring a restarted
    /// daemon replays.
    pub(super) fn snapshot_due(&self) -> Option<u64> {
        let mut state = self.state.lock().recover_poison();
        state.confirm();
        if state.has_unnumbered() || state.detached || state.lost || state.exit.is_some() {
            return None;
        }
        let since = state.confirmed.saturating_sub(state.snapshot_base);
        let idle = state.bytes.is_empty();
        let past_cut = state.cut_unsnapshotted.is_some_and(|cut| state.confirmed >= cut);
        ((idle && since >= SNAPSHOT_IDLE_BYTES) || since >= SNAPSHOT_EVERY_BYTES || past_cut)
            .then_some(state.confirmed)
    }

    /// A snapshot at `base` was handled: `reached` when it went to the
    /// holder or cannot be made (an empty replay), false when no holder
    /// link was open. Either way the next periodic one waits for more
    /// output; only a reached one moves the holder's prologue past a cut,
    /// so a cut's snapshot is due again until a holder link takes it.
    pub(super) fn snapshot_taken(&self, base: u64, reached: bool) {
        let mut state = self.state.lock().recover_poison();
        state.snapshot_base = state.snapshot_base.max(base);
        if reached && state.cut_unsnapshotted.is_some_and(|cut| base >= cut) {
            state.cut_unsnapshotted = None;
        }
    }

    /// Output was lost at holder offset `at` (a holder died inside a PTY
    /// read that started there, `cmux_holder::ring::interrupted_read`, or
    /// an adoption dropped the bytes from `at` on): the bytes the stream
    /// brings from `at` do not continue the ones before. The parser gets a
    /// CAN right before the byte at `at` (now, when every byte before it
    /// was received), so it does not continue an escape sequence or a
    /// UTF-8 character the loss cut, and the loss is logged. Never a silent
    /// splice. An offset before what the sink received is ignored: no holder
    /// can have sent a byte past a read it never published.
    pub(crate) fn cut_at(&self, at: u64) {
        let mut state = self.state.lock().recover_poison();
        state.cut(at);
        self.wake(state);
    }

    /// An ADOPT goes to a holder that answers it with ADOPTED. When it
    /// hands the dead holder's ring segment on, the new holder may continue
    /// it or, when it cannot (a segment it refuses), start a fresh ring at
    /// the resume offset. Which loss to mark depends on that: `continued`
    /// when it continues the segment, `fresh` when it does not. Its ADOPTED
    /// answer decides ([`TerminalSink::adopted`], before any output of the
    /// adopted stream); a cut chosen before the answer would be wrong for
    /// one of the two (a silent splice at the resume offset, and a false
    /// CAN inside valid output at the segment's end).
    pub(super) fn expect_adoption(&self, cuts: AdoptionCuts) {
        self.state.lock().recover_poison().adoption = Some(cuts);
    }

    /// The plan of [`Self::expect_adoption`] names no loss: its ADOPT never
    /// reached the holder whole (nothing continues the segment, which stays
    /// the custody copy and is planned again with the next adoption), or
    /// the holder it went to still runs the terminal after a reconnect and
    /// resumes it from its own ring.
    pub(super) fn forget_adoption(&self) {
        self.state.lock().recover_poison().adoption = None;
    }

    /// Before a new adoption: an earlier one whose answer never came (the
    /// link ended first, or the holder refused it) leaves the daemon no
    /// custody segment, so nobody can say what that holder read from the
    /// PTY before it went away: the next holder starts at the resume
    /// offset, and the stream is cut there.
    pub(super) fn settle_unanswered_adoption(&self) {
        let mut state = self.state.lock().recover_poison();
        if let Some(cuts) = state.adoption.take() {
            state.cut(cuts.resume);
            self.wake(state);
        }
    }

    /// The holder is gone for good: the reader drains and the wait ends lost.
    pub(crate) fn lose(&self) {
        let mut state = self.state.lock().recover_poison();
        state.lost = true;
        self.wake(state);
    }

    /// End it as lost with its shell: the shell died with the holder that
    /// ran it, before a new holder could adopt it.
    pub(crate) fn lose_shell_gone(&self) {
        let mut state = self.state.lock().recover_poison();
        state.lost = true;
        state.shell_gone = true;
        self.wake(state);
    }

    /// End the reader and the wait without an end of the terminal: the
    /// daemon exits and the holder keeps the shell.
    pub(crate) fn detach(&self) {
        let mut state = self.state.lock().recover_poison();
        state.detached = true;
        self.wake(state);
    }

    pub(crate) fn is_detached(&self) -> bool {
        self.state.lock().recover_poison().detached
    }

    /// Up to `buf.len()` bytes; 0 once the terminal ended (or the daemon
    /// detached) and every byte before was read. A call means the reader
    /// parsed what it took before (if [`Self::confirm_parsed`] did not say
    /// so already), so the acknowledgement for it goes out first. Also
    /// returns how many of the bytes, from the first, take no holder offset
    /// (a reopen seed, a prologue): they are not the shell's output.
    fn read(&self, buf: &mut [u8]) -> (usize, usize) {
        let mut state = self.acknowledge_and_wait();
        if state.detached {
            return (0, 0);
        }
        // Taken, not parsed: the bytes stay queued (and in `pending`) until
        // the reader confirms them.
        // A hand-off snapshots the screen and the unconfirmed bytes together.
        // Stop at the replay boundary so each read has one terminal lock,
        // journal reservation and confirmation, even with live bytes queued.
        let replay = state.leading_replay_bytes(buf.len());
        let limit = if replay == 0 { buf.len() } else { replay.min(buf.len()) };
        let (head, tail) = state.bytes.as_slices();
        let mut n = 0;
        for part in [head, tail] {
            let Some(room) = buf.get_mut(n..limit) else { break };
            let take = room.len().min(part.len());
            if let (Some(to), Some(from)) = (room.get_mut(..take), part.get(..take)) {
                to.copy_from_slice(from);
            }
            n += take;
        }
        state.in_flight = n;
        state.in_flight_replay = replay > 0;
        let unnumbered: usize =
            state.runs.iter().take_while(|run| run.offset.is_none()).map(|run| run.len).sum();
        (n, unnumbered.min(n))
    }

    /// The start of every [`Self::read`]: the acknowledgement for what the
    /// reader parsed goes out, then it blocks until there are bytes to take
    /// or the terminal ended, was lost or the daemon detached.
    fn acknowledge_and_wait(&self) -> std::sync::MutexGuard<'_, SinkState> {
        let mut state = self.acknowledge();
        while !state.readable() {
            state = self.changed.wait(state).recover_poison();
        }
        state
    }

    /// The acknowledgement for what the reader parsed goes out; the state
    /// after it, locked.
    fn acknowledge(&self) -> std::sync::MutexGuard<'_, SinkState> {
        let ack = {
            let mut state = self.state.lock().recover_poison();
            state.confirm();
            state.due_ack(self.acker.get().is_some())
        };
        if let (Some(offset), Some(acker)) = (ack, self.acker.get()) {
            acker(offset);
        }
        self.state.lock().recover_poison()
    }

    /// [`Self::read`] up to its copy: once it returns, a read takes bytes
    /// (or the end) without blocking. The reader waits here with no read
    /// buffer, so an idle terminal holds none (CMUX-571 infinite items).
    pub(super) fn wait_readable(&self) {
        drop(self.acknowledge_and_wait());
    }

    /// [`Self::wait_readable`] for at most `idle`: false when the terminal
    /// stayed quiet that long (its reader may [`Self::park`]).
    pub(super) fn wait_readable_for(&self, idle: std::time::Duration) -> bool {
        let deadline = std::time::Instant::now() + idle;
        let mut state = self.acknowledge();
        while !state.readable() {
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            if left.is_zero() {
                return false;
            }
            state = self.changed.wait_timeout(state, left).recover_poison().0;
        }
        true
    }

    /// Park the terminal's reader: `resume(work)` runs once the reader has
    /// something to read (output, the end, a loss or a detach), on the
    /// thread that brought it, so it must only start a thread. `Err(work)`
    /// when there is something already: the caller reads on. A quiet
    /// terminal holds no reader thread (CMUX-571 infinite items).
    pub(crate) fn park<T: Send + 'static>(&self, work: T, resume: fn(T)) -> Result<(), T> {
        let mut state = self.state.lock().recover_poison();
        if state.readable() {
            return Err(work);
        }
        debug_assert!(state.parked.is_none(), "a terminal reader parked twice");
        state.parked = Some(Box::new(move || resume(work)));
        Ok(())
    }

    /// Block until the terminal ended, was lost or the daemon detached.
    pub(crate) fn wait_end(&self) -> SinkEnd {
        let mut state = self.state.lock().recover_poison();
        while state.exit.is_none() && !state.detached && !state.lost {
            state = self.changed.wait(state).recover_poison();
        }
        match (state.detached, state.exit) {
            (true, _) => SinkEnd::Detached,
            (false, Some(status)) => SinkEnd::Exited(status),
            (false, None) if state.shell_gone => SinkEnd::ShellGone,
            (false, None) => SinkEnd::Lost,
        }
    }
}

/// CAN: ends an escape sequence the parser is inside, so output after a
/// gap does not continue a sequence (or a UTF-8 character) cut by it.
pub(super) const CANCEL: u8 = 0x18;

/// A stream that went idle gets a fresh screen snapshot once this much
/// output was parsed since the last one: a prompt redraw or an echo never
/// costs a replay, a burst of TUI output does once.
pub(super) const SNAPSHOT_IDLE_BYTES: u64 = 64 * 1024;
/// Output parsed between two snapshots while it never goes idle (a flood):
/// the holder's prologue then is at most this far behind the stream.
pub(super) const SNAPSHOT_EVERY_BYTES: u64 = 2 * 1024 * 1024;

impl TerminalSink for HolderSink {
    fn data(&self, offset: u64, bytes: &[u8]) {
        let mut state = self.state.lock().recover_poison();
        let end = offset + bytes.len() as u64;
        if end <= state.received {
            // A new holder resent bytes this sink already has.
            return;
        }
        if offset > state.received {
            // Bytes missing before these: never splice them silently.
            eprintln!("cmux-tui: holder terminal lost output {}..{offset}", state.received);
            state.push_unnumbered(&[CANCEL]);
        }
        let skip = state.received.saturating_sub(offset) as usize;
        let mut from = offset.max(state.received);
        let mut rest = bytes.get(skip..).unwrap_or_default();
        loop {
            let inside = state.cuts.iter().copied().find(|cut| *cut > from && *cut < end);
            let Some(cut) = inside else { break };
            // A dead holder's lost read sits inside these bytes: the parser
            // gets its CAN between the bytes before it and the ones after.
            let (before, after) = rest.split_at((cut - from) as usize);
            state.push_numbered(from, before);
            state.received = cut;
            state.take_cut_at_received();
            (from, rest) = (cut, after);
        }
        state.push_numbered(from, rest);
        state.received = end;
        state.take_cut_at_received();
        self.wake(state);
    }

    fn gap(&self, requested: u64, oldest: u64) {
        let mut state = self.state.lock().recover_poison();
        if oldest > state.received {
            eprintln!("cmux-tui: holder terminal lost output {requested}..{oldest}");
            state.received = oldest;
            state.push_unnumbered(&[CANCEL]);
            // A cut inside the gap or at its end: the gap's CAN covers it.
            state.cuts.retain(|cut| *cut > oldest);
            self.wake(state);
        }
    }

    fn prologue(&self, base: u64, bytes: &[u8]) {
        // The shell state the daemon that wrote the prologue put first: this holder frame is
        // the only place it is read from, never the shell's output.
        let (handed, bytes) = crate::terminal_activity::ShellActivitySnapshot::take_from_prologue(
            bytes,
            crate::workspace_registry::unix_epoch_ms().ok(),
        );
        let mut state = self.state.lock().recover_poison();
        if handed.is_some() {
            state.handed_shell_state = handed;
        }
        state.push_unnumbered(bytes);
        if base < state.received {
            // A snapshot older than the holder's ring: the output between
            // is gone, and the next byte may be inside a sequence.
            state.push_unnumbered(&[CANCEL]);
        } else {
            state.received = base;
            // The prologue is the screen at `base`: once it is parsed, the
            // parser is at `base` (no holder byte before it comes).
            if state.runs.iter().all(|run| run.offset.is_none()) {
                state.confirmed = state.confirmed.max(base);
                state.acked = state.acked.max(base);
            }
            // A cut at `base` follows the screen; one before it is in the
            // prologue's past.
            state.take_cut_at_received();
        }
        state.snapshot_base = state.snapshot_base.max(base);
        self.wake(state);
    }

    fn acks_itself(&self) -> bool {
        true
    }

    fn adopted(&self, end: u64) {
        let mut state = self.state.lock().recover_poison();
        let Some(cuts) = state.adoption.take() else { return };
        let continued = cuts.handed_end.is_some_and(|handed| end >= handed);
        if let Some(at) = if continued { cuts.continued } else { cuts.fresh } {
            state.cut(at);
            self.wake(state);
        }
    }

    fn refused(&self, message: &str) {
        // No holder streams it: the reader drains and the wait ends lost.
        eprintln!("cmux-tui: the terminal holder refused a terminal's stream: {message}");
        self.lose();
    }

    fn exit(&self, status: ExitStatus, _end: u64) {
        let mut state = self.state.lock().recover_poison();
        state.exit = Some(status);
        self.wake(state);
    }
}

/// How a holder terminal's stream ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum SinkEnd {
    /// The shell ended; the holder reported its status.
    Exited(ExitStatus),
    /// No holder could stream it any more.
    Lost,
    /// Its shell died with the holder that ran it, before a new holder
    /// adopted it.
    ShellGone,
    /// The daemon left it running for its shutdown.
    Detached,
}

/// A plain reader's view of a [`HolderSink`] (the tests' parser).
#[cfg(test)]
pub(super) struct SinkReader(pub(super) Arc<HolderSink>);

#[cfg(test)]
impl Read for SinkReader {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        Ok(self.0.read(buf).0)
    }
}

/// [`SinkReader`] for a terminal on the holder: before each read, while
/// the parser has parsed every byte it was handed, it hands the holder a
/// due screen snapshot ([`HolderSink::snapshot_due`]), so a restarted
/// daemon restores modes, alternate screen, title and directory however
/// much the terminal printed since they were set.
pub(super) struct SnapshottingReader {
    pub(super) sink: Arc<HolderSink>,
    /// Builds and sends the snapshot at an offset (the terminal's replay):
    /// false when no holder link was open to take it.
    pub(super) snapshot: Box<dyn Fn(u64) -> bool + Send>,
    /// The terminal id (hex) its create's debug spans follow: the first
    /// output, first text and first prompt the shell printed are marked as
    /// on the hosted path (new-terminal-100x's first-text). Only holder
    /// output counts: a reopened terminal's replayed seed or a prologue is
    /// not the shell's first text.
    pub(super) terminal_id: String,
    /// [`Self::wait_readable`] ran this read's start (the snapshot, the
    /// acknowledgement, the wait): the read goes straight to the copy.
    pub(super) waited: bool,
}

impl SnapshottingReader {
    fn snapshot_if_due(&self) {
        if let Some(base) = self.sink.snapshot_due() {
            let reached = (self.snapshot)(base);
            self.sink.snapshot_taken(base, reached);
        }
    }
}

impl crate::surface::spawn::LocalReader for SnapshottingReader {
    fn wait_readable(&mut self) {
        self.snapshot_if_due();
        self.sink.wait_readable();
        self.waited = true;
    }

    fn wait_readable_for(&mut self, idle: std::time::Duration) -> bool {
        self.snapshot_if_due();
        self.waited = self.sink.wait_readable_for(idle);
        self.waited
    }
}

impl Read for SnapshottingReader {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if !std::mem::take(&mut self.waited) {
            self.snapshot_if_due();
        }
        let (n, unnumbered) = self.sink.read(buf);
        if n > unnumbered {
            if let Some(output) = buf.get(unnumbered..n) {
                crate::debug_spans::output_marks(&self.terminal_id, output);
            }
            cmux_flow_trace::hop_on_traced("daemon.output.holder", &self.terminal_id);
        }
        Ok(n)
    }
}

#[cfg(test)]
#[path = "sink_tests.rs"]
mod tests;
