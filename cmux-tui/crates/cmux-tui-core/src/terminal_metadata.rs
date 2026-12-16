//! Bounded, generic terminal metadata collected from PTY output.
//!
//! The OSC string framing state machine is adapted from herdrdev/herdr's
//! `src/pane/osc.rs`, Apache-2.0, commit
//! `7b675f42af35508eab66ac42fe1598628597a893`. The cmux implementation is
//! modified by manaflow: it retains OSC 9 progress text and desktop
//! notifications (OSC 9, OSC 777 `notify`, kitty OSC 99, classified as
//! Ghostty's `osc9.zig`, `rxvt_extension.zig` and `kitty_notification.zig`
//! do), applies strict byte and character bounds, accepts C1 ST, and exposes
//! the result as a terminal primitive. It has no agent names, manifests, or
//! roster policy.

use base64::Engine;
use std::borrow::Cow;
use std::time::{Duration, Instant};

const MAX_OSC_BODY_BYTES: usize = 4096;
pub(crate) const MAX_PROGRESS_CHARS: usize = 256;
/// Shown text bounds for a terminal notification.
pub(crate) const MAX_NOTIFICATION_TITLE_CHARS: usize = 256;
pub(crate) const MAX_NOTIFICATION_BODY_CHARS: usize = 1024;
/// Notifications waiting for the owner to take them. A reader that never
/// drains the queue (a terminal host) keeps only the newest ones.
pub(crate) const MAX_PENDING_NOTIFICATIONS: usize = 8;
/// Kitty accumulates chunked title and body text per notification; Ghostty
/// bounds each buffer at `Parser.MAX_BUF`.
const MAX_KITTY_PENDING_BYTES: usize = 2048;
/// Ghostty's `showDesktopNotification` limits: one per second, and the same
/// text at most once per five seconds.
const NOTIFICATION_MIN_SPACING: Duration = Duration::from_secs(1);
const NOTIFICATION_REPEAT_SPACING: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
enum OscState {
    #[default]
    Ground,
    Escape,
    Body,
    BodyEscape,
    IgnoringString,
    IgnoringStringEscape,
    Discarding,
    DiscardingEscape,
}

#[derive(Debug, Default)]
struct OscCollector {
    state: OscState,
    body: Vec<u8>,
    /// Number of UTF-8 continuation bytes still expected after a lead byte.
    /// Raw C1 values share this byte range, so framing is recognized only at
    /// code-point boundaries. The first continuation also has a lead-specific
    /// range, which rejects overlong encodings and surrogate encodings before
    /// they can hide a C1 framing byte.
    utf8_continuations: u8,
    utf8_min: u8,
    utf8_max: u8,
}

impl OscCollector {
    // perf-hot: 0.1ns/byte terminal-output-scan (every output byte, host and daemon)
    fn observe(&mut self, bytes: &[u8], mut receive: impl FnMut(&[u8])) {
        let mut index = 0;
        while let Some(rest) = bytes.get(index..) {
            // On the ground, outside a UTF-8 sequence, only an ESC, a C1
            // control or a UTF-8 lead byte moves the state: every byte up to
            // the next ESC or byte >= 0x80 is skipped at once.
            if self.state == OscState::Ground && self.utf8_continuations == 0 {
                index = index.saturating_add(find_esc_or_high(rest));
                // A whole valid UTF-8 code point on the ground moves nothing
                // but the UTF-8 bounds, which it leaves at the continuation
                // range: jump it instead of stepping each byte.
                let skip = utf8_code_point_len(bytes.get(index..).unwrap_or_default());
                if skip > 0 {
                    index = index.saturating_add(skip);
                    self.utf8_min = 0x80;
                    self.utf8_max = 0xbf;
                    continue;
                }
            } else if let Some(bel) = self.ignored_body_bel()
                && self.utf8_continuations == 0
            {
                // In an ignored string body (a Kitty image upload's base64)
                // an ASCII byte other than a stop moves nothing: jump to the
                // next stop or byte >= 0x80, which is stepped.
                index = index.saturating_add(find_first(rest, |byte| {
                    (byte >= 0x80) | is_ignored_body_stop(byte, bel)
                }));
            }
            let Some(&byte) = bytes.get(index) else { break };
            index = index.saturating_add(1);
            self.observe_byte(byte, &mut receive);
        }
    }

    /// [`OscCollector::observe`] and `titles.rewrite` in one walk of `bytes`:
    /// the bytes with their title ops rewritten (borrowed when none was).
    ///
    /// While both scanners are on the ground only a [scan stop](is_scan_stop)
    /// moves either one, so the walk jumps to the next stop. A whole CSI that
    /// is no window op leaves both where they were, so it is jumped once for
    /// both. The UTF-8 fields are not stepped over the jumped bytes; at a stop
    /// and at the end they are rebuilt from at most the last three bytes
    /// ([`OscCollector::sync_utf8`]), so UTF-8 text costs no stops.
    // perf-hot: 0.1ns/byte terminal-output-scan (every output byte, host and daemon)
    fn observe_rewriting_titles<'a>(
        &mut self,
        titles: &mut crate::terminal_title::TitleTracker,
        bytes: &'a [u8],
        mut receive: impl FnMut(&[u8]),
    ) -> Cow<'a, [u8]> {
        let mut out: Option<Vec<u8>> = None;
        let mut copied = 0usize;
        let mut index = 0usize;
        // Where the UTF-8 fields last held exactly: the bytes after it up to
        // `index` were jumped on the ground.
        let mut exact = 0usize;
        while let Some(rest) = bytes.get(index..) {
            if self.state == OscState::Ground && titles.on_ground() {
                let stop = index.saturating_add(find_scan_stop(rest));
                if stop >= bytes.len() {
                    index = bytes.len();
                    break;
                }
                let tail = bytes.get(stop..).unwrap_or_default();
                let skip = crate::terminal_title::csi_not_window_op_len(tail);
                if skip > 0 {
                    // The ESC ends any UTF-8 sequence and the CSI's bytes
                    // are ASCII: both scanners stay on the ground, and the
                    // UTF-8 fields read as after an ASCII byte.
                    self.reset_utf8();
                    index = stop.saturating_add(skip);
                    exact = index;
                    continue;
                }
                self.sync_utf8(bytes, exact, stop);
                index = stop;
            } else if let Some(bel) = self.ignored_body_bel()
                && titles.on_ground()
            {
                // In an ignored string body (a Kitty image upload's base64)
                // only a stop moves the collector and only an ESC the title
                // tracker (an ESC is a stop): jump to the next stop, as on
                // the ground. Before, every byte of an upload was stepped.
                let stop = index
                    .saturating_add(find_first(rest, |byte| is_ignored_body_stop(byte, bel)));
                if stop >= bytes.len() {
                    index = bytes.len();
                    break;
                }
                self.sync_utf8(bytes, exact, stop);
                index = stop;
            }
            let Some(&byte) = bytes.get(index) else { break };
            index = index.saturating_add(1);
            exact = index;
            self.observe_byte(byte, &mut receive);
            // On its ground the title tracker moves only on an ESC.
            if byte != 0x1b && titles.on_ground() {
                continue;
            }
            let Some(title) = titles.step_byte(byte) else { continue };
            let out = out.get_or_insert_with(|| {
                Vec::with_capacity(bytes.len().saturating_add(title.len()).saturating_add(6))
            });
            out.extend_from_slice(bytes.get(copied..index).unwrap_or_default());
            copied = index;
            out.extend_from_slice(b"\x1b]2;");
            out.extend_from_slice(&title);
            out.push(0x07);
        }
        if exact < index {
            self.sync_utf8(bytes, exact, index);
        }
        match out {
            None => Cow::Borrowed(bytes),
            Some(mut out) => {
                out.extend_from_slice(bytes.get(copied..).unwrap_or_default());
                Cow::Owned(out)
            }
        }
    }

    /// Brings the UTF-8 fields from `bytes[exact]` to `bytes[at]`, over bytes
    /// the scan jumped on the ground (none a scan stop, so they move nothing
    /// else). A byte outside the continuation range sets the fields alone,
    /// whatever came before it, and a sequence has at most three
    /// continuations: only the bytes from the last such byte in the three
    /// before `at` matter. When there is none, three or more continuation
    /// bytes ended any sequence; fewer are stepped from `exact`.
    fn sync_utf8(&mut self, bytes: &[u8], exact: usize, at: usize) {
        let from = at.saturating_sub(3).max(exact);
        let window = bytes.get(from..at).unwrap_or_default();
        let replay_from = match window.iter().rposition(|byte| !(0x80..=0xbf).contains(byte)) {
            Some(lead) => from.saturating_add(lead),
            None if from == exact => exact,
            None => {
                self.reset_utf8();
                return;
            }
        };
        for &byte in bytes.get(replay_from..at).unwrap_or_default() {
            self.observe_byte(byte, &mut |_| {});
        }
    }

    /// Advance over one byte of output.
    fn observe_byte(&mut self, byte: u8, receive: &mut impl FnMut(&[u8])) {
        {
            if self.utf8_continuations > 0 {
                if (self.utf8_min..=self.utf8_max).contains(&byte) {
                    self.utf8_continuations -= 1;
                    if self.state == OscState::Body {
                        self.push(byte);
                    }
                    // Only the first continuation is constrained by the
                    // lead byte. Remaining continuation bytes use the full
                    // UTF-8 continuation range.
                    self.utf8_min = 0x80;
                    self.utf8_max = 0xbf;
                    return;
                }
                // An invalid or truncated UTF-8 sequence cannot hide the
                // next control byte. Process this byte again as framing.
                self.reset_utf8();
            }
            let (continuations, min, max) = utf8_sequence_bounds(byte);
            self.utf8_continuations = continuations;
            self.utf8_min = min;
            self.utf8_max = max;
            match self.state {
                OscState::Ground => match byte {
                    0x1b => self.state = OscState::Escape,
                    // C1 OSC. This is uncommon in UTF-8 PTYs but valid in an
                    // 8-bit control stream.
                    0x9d => {
                        self.body.clear();
                        self.state = OscState::Body;
                    }
                    // C1 DCS, SOS, PM, and APC. Their payloads are ignored
                    // so an embedded OSC cannot leak metadata.
                    0x90 | 0x98 | 0x9e | 0x9f => {
                        self.state = OscState::IgnoringString;
                    }
                    _ => {}
                },
                OscState::Escape => match byte {
                    b']' => {
                        self.body.clear();
                        self.state = OscState::Body;
                    }
                    0x18 | 0x1a => self.state = OscState::Ground,
                    0x1b => self.state = OscState::Escape,
                    b'P' | b'X' | b'^' | b'_' => {
                        // DCS, SOS, PM, and APC are string controls. Ignore
                        // their bodies so embedded OSC bytes cannot leak.
                        self.state = OscState::IgnoringString;
                    }
                    _ => self.state = OscState::Ground,
                },
                OscState::Body => match byte {
                    0x18 | 0x1a => self.cancel(),
                    0x07 | 0x9c => self.finish(receive),
                    0x1b => self.state = OscState::BodyEscape,
                    _ => self.push(byte),
                },
                OscState::BodyEscape => match byte {
                    0x18 | 0x1a => self.cancel(),
                    b'\\' => self.finish(receive),
                    0x07 | 0x9c => self.finish(receive),
                    0x1b => {
                        // A second ESC remains a possible ST prefix. Keep
                        // one literal ESC in the bounded body and wait.
                        self.push(0x1b);
                        if self.state == OscState::Body {
                            self.state = OscState::BodyEscape;
                        }
                    }
                    _ => {
                        // The ESC was not an ST prefix. Preserve it and the
                        // current byte as payload, unless the body overflowed.
                        self.push(0x1b);
                        if self.state == OscState::Body {
                            self.push(byte);
                        }
                    }
                },
                OscState::IgnoringString => match byte {
                    0x18 | 0x1a => self.cancel(),
                    0x1b => self.state = OscState::IgnoringStringEscape,
                    0x9c => self.state = OscState::Ground,
                    _ => {}
                },
                OscState::IgnoringStringEscape => match byte {
                    0x18 | 0x1a => self.cancel(),
                    b'\\' | 0x9c => self.state = OscState::Ground,
                    0x1b => self.state = OscState::IgnoringStringEscape,
                    _ => self.state = OscState::IgnoringString,
                },
                OscState::Discarding => match byte {
                    0x18 | 0x1a => self.cancel(),
                    0x07 | 0x9c => self.state = OscState::Ground,
                    0x1b => self.state = OscState::DiscardingEscape,
                    _ => {}
                },
                OscState::DiscardingEscape => match byte {
                    0x18 | 0x1a => self.cancel(),
                    b'\\' | 0x9c => self.state = OscState::Ground,
                    0x1b => self.state = OscState::DiscardingEscape,
                    _ => self.state = OscState::Discarding,
                },
            }
        }
    }

    fn push(&mut self, byte: u8) {
        if self.body.len() >= MAX_OSC_BODY_BYTES {
            self.body.clear();
            self.state = OscState::Discarding;
            return;
        }
        self.body.push(byte);
        self.state = OscState::Body;
    }

    fn finish(&mut self, receive: &mut impl FnMut(&[u8])) {
        receive(&self.body);
        self.body.clear();
        self.state = OscState::Ground;
        self.reset_utf8();
    }

    fn cancel(&mut self) {
        self.body.clear();
        self.state = OscState::Ground;
        self.reset_utf8();
    }

    fn reset_utf8(&mut self) {
        self.utf8_continuations = 0;
        self.utf8_min = 0;
        self.utf8_max = 0;
    }

    /// In a string body the collector ignores (DCS, SOS, PM, APC) or
    /// discards (an oversized OSC): `Some(true)` when BEL ends it too.
    fn ignored_body_bel(&self) -> Option<bool> {
        match self.state {
            OscState::IgnoringString => Some(false),
            OscState::Discarding => Some(true),
            _ => None,
        }
    }
}

/// A byte that moves the collector in an ignored or discarded string body
/// ([`OscCollector::ignored_body_bel`]): CAN, SUB, ESC, C1 ST, and BEL when
/// `bel`. Every other byte moves only the UTF-8 fields there. A C1 ST that
/// is a UTF-8 continuation is told apart only after the scan stops on it.
fn is_ignored_body_stop(byte: u8, bel: bool) -> bool {
    (byte == 0x1b) | (byte == 0x18) | (byte == 0x1a) | (byte == 0x9c) | (bel & (byte == 0x07))
}

fn utf8_sequence_bounds(byte: u8) -> (u8, u8, u8) {
    match byte {
        0xc2..=0xdf => (1, 0x80, 0xbf),
        0xe0 => (2, 0xa0, 0xbf),
        0xe1..=0xec | 0xee..=0xef => (2, 0x80, 0xbf),
        0xed => (2, 0x80, 0x9f),
        0xf0 => (3, 0x90, 0xbf),
        0xf1..=0xf3 => (3, 0x80, 0xbf),
        0xf4 => (3, 0x80, 0x8f),
        _ => (0, 0, 0),
    }
}

/// Length of the complete, valid UTF-8 multibyte code point at the start of
/// `bytes` (the bounds `utf8_sequence_bounds` gives its lead byte), or 0.
fn utf8_code_point_len(bytes: &[u8]) -> usize {
    let Some(&lead) = bytes.first() else { return 0 };
    let (continuations, min, max) = utf8_sequence_bounds(lead);
    let len = usize::from(continuations).saturating_add(1);
    let Some(tail) = bytes.get(1..len) else { return 0 };
    let mut tail = tail.iter();
    match tail.next() {
        Some(second) if (min..=max).contains(second) => {}
        _ => return 0,
    }
    if tail.all(|byte| (0x80..=0xbf).contains(byte)) { len } else { 0 }
}

/// Index of the first ESC or byte >= 0x80 in `bytes`, or its length. Whole
/// 16-byte blocks are tested with a branch-free fold the compiler vectorizes.
fn find_esc_or_high(bytes: &[u8]) -> usize {
    find_first(bytes, |byte| (byte == 0x1b) | (byte >= 0x80))
}

/// Index of the first byte of `bytes` that `is_stop` takes, or its length.
/// Whole 16-byte blocks are tested with a branch-free fold the compiler
/// vectorizes.
#[inline(always)]
fn find_first(bytes: &[u8], is_stop: impl Fn(u8) -> bool) -> usize {
    const BLOCK: usize = 16;
    let mut skipped = 0usize;
    for block in bytes.chunks_exact(BLOCK) {
        if block.iter().fold(false, |found, &byte| found | is_stop(byte)) {
            break;
        }
        skipped = skipped.saturating_add(BLOCK);
    }
    let rest = bytes.get(skipped..).unwrap_or_default();
    skipped.saturating_add(rest.iter().position(|&byte| is_stop(byte)).unwrap_or(rest.len()))
}

/// A byte that moves the OSC collector or the title tracker when both are on
/// the ground: an ESC, or a C1 control that opens a string (DCS, SOS, OSC,
/// PM, APC). A UTF-8 continuation byte with one of those values is told
/// apart only after the scan stops on it.
fn is_scan_stop(byte: u8) -> bool {
    (byte == 0x1b) | (byte == 0x90) | (byte == 0x98) | (byte.wrapping_sub(0x9d) < 3)
}

/// Index of the first [scan stop](is_scan_stop) in `bytes`, or its length.
/// Whole 16-byte blocks are tested with a branch-free fold the compiler
/// vectorizes.
fn find_scan_stop(bytes: &[u8]) -> usize {
    find_first(bytes, is_scan_stop)
}

/// The state of an OSC 9;4 progress report (ConEmu and Windows Terminal).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ProgressState {
    Normal,
    Error,
    Indeterminate,
    Paused,
}

/// A terminal's OSC 9;4 progress while one is shown.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct TerminalProgress {
    pub(crate) state: ProgressState,
    /// Percent, 0-100; absent for indeterminate progress.
    pub(crate) value: Option<u8>,
}

impl TerminalProgress {
    pub(crate) fn to_json(self) -> serde_json::Value {
        let state = match self.state {
            ProgressState::Normal => "normal",
            ProgressState::Error => "error",
            ProgressState::Indeterminate => "indeterminate",
            ProgressState::Paused => "paused",
        };
        serde_json::json!({"state": state, "value": self.value})
    }
}

/// Parse retained OSC 9 text as `4;state[;percent]`. State 0 removes the
/// progress; any other OSC 9 text (a notification) is not progress.
pub(crate) fn parse_progress(text: &str) -> Option<TerminalProgress> {
    let mut parts = text.strip_prefix("4;")?.split(';');
    let state = parts.next()?.trim();
    let value = parts
        .next()
        .and_then(|value| value.trim().parse::<u16>().ok())
        .map(|value| u8::try_from(value.min(100)).unwrap_or(100));
    let state = match state {
        "1" => ProgressState::Normal,
        "2" => ProgressState::Error,
        "3" => return Some(TerminalProgress { state: ProgressState::Indeterminate, value: None }),
        "4" => ProgressState::Paused,
        _ => return None,
    };
    Some(TerminalProgress { state, value: value.or(Some(0)) })
}

/// A desktop notification a program in the terminal asked for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct TerminalNotification {
    /// Never empty: a notification with only body text shows it as the title,
    /// as Ghostty's kitty parser does.
    pub title: String,
    pub body: String,
    /// `Info` for OSC 9, 777 and 99 and an OSC 7501 record that finished; one
    /// that waits on the user is a `Warning`, one that failed an `Error`.
    pub level: crate::NotificationLevel,
    /// An OSC 7501 record that finished (`... is done`): an agent CLI's own
    /// report of its turn's end, which its hooks report too
    /// (`Mux::post_terminal_notifications` posts one of the two).
    pub program_done: bool,
}

impl TerminalNotification {
    fn new(title: &[u8], body: &[u8]) -> Option<Self> {
        let mut title = shown_text(title, MAX_NOTIFICATION_TITLE_CHARS);
        let mut body = shown_text(body, MAX_NOTIFICATION_BODY_CHARS);
        if title.is_empty() {
            if body.is_empty() {
                return None;
            }
            title = body.chars().take(MAX_NOTIFICATION_TITLE_CHARS).collect();
            body = String::new();
        }
        Some(Self { title, body, level: crate::NotificationLevel::Info, program_done: false })
    }

    /// The notification an OSC 7501 record asks for.
    pub(crate) fn from_program_status(alert: crate::program_status::ProgramStatusAlert) -> Self {
        let level = match alert.state {
            ghostty_vt::ProgramStatusState::Error => crate::NotificationLevel::Error,
            ghostty_vt::ProgramStatusState::Done => crate::NotificationLevel::Info,
            _ => crate::NotificationLevel::Warning,
        };
        Self {
            title: alert.title.chars().take(MAX_NOTIFICATION_TITLE_CHARS).collect(),
            body: alert.body.chars().take(MAX_NOTIFICATION_BODY_CHARS).collect(),
            level,
            program_done: alert.state == ghostty_vt::ProgramStatusState::Done,
        }
    }
}

fn shown_text(bytes: &[u8], limit: usize) -> String {
    crate::program_status::shown_text(&String::from_utf8_lossy(bytes), limit)
}

/// Kitty OSC 99 text accumulated across `d=0` chunks.
#[derive(Debug, Default)]
struct KittyPending {
    active: bool,
    id: Option<String>,
    title: Vec<u8>,
    body: Vec<u8>,
}

impl KittyPending {
    fn reset(&mut self) {
        self.active = false;
        self.id = None;
        self.title.clear();
        self.body.clear();
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum KittyPayload {
    Title,
    Body,
}

/// Parse one OSC 99 body (after `99;`), following Ghostty's
/// `kitty_notification.zig`: `meta;payload`, where meta is `:`-separated
/// `key=value` pairs (`p` payload kind, `d` done, `e` base64, `i` id).
fn observe_kitty_notification(
    pending: &mut KittyPending,
    data: &[u8],
) -> Option<TerminalNotification> {
    let separator = data.iter().position(|byte| *byte == b';')?;
    let (meta, payload) = (&data[..separator], &data[separator + 1..]);
    let mut kind = Some(KittyPayload::Title);
    let mut done = true;
    let mut base64 = false;
    let mut id = None;
    for part in meta.split(|byte| *byte == b':') {
        let Some(equals) = part.iter().position(|byte| *byte == b'=') else { continue };
        if equals == 0 {
            continue;
        }
        let value = &part[equals + 1..];
        let flag = |default: bool| match value.first() {
            Some(b'0') => false,
            Some(b'1') => true,
            _ => default,
        };
        match part[0] {
            b'p' => {
                kind = match value {
                    b"title" => Some(KittyPayload::Title),
                    b"body" => Some(KittyPayload::Body),
                    _ => None,
                }
            }
            b'd' => done = flag(true),
            b'e' => base64 = flag(false),
            b'i' => {
                let valid = !value.is_empty()
                    && value.iter().all(|byte| {
                        byte.is_ascii_alphanumeric()
                            || matches!(byte, b'-' | b'_' | b'+' | b'.' | b':')
                    });
                if valid {
                    id = Some(String::from_utf8_lossy(value).into_owned());
                }
            }
            _ => {}
        }
    }
    // close, alive, queries and unknown kinds carry nothing to show.
    let kind = kind?;
    let decoded;
    let payload = if base64 {
        decoded = base64::engine::general_purpose::STANDARD.decode(payload).ok()?;
        decoded.as_slice()
    } else {
        payload
    };
    if std::str::from_utf8(payload).is_err() {
        return None;
    }
    match id {
        Some(id) if pending.active && pending.id.as_deref() == Some(id.as_str()) => {}
        Some(id) => {
            pending.reset();
            pending.active = true;
            pending.id = Some(id);
        }
        None => {
            pending.reset();
            pending.active = true;
        }
    }
    let buffer = match kind {
        KittyPayload::Title => &mut pending.title,
        KittyPayload::Body => &mut pending.body,
    };
    if buffer.len() + payload.len() >= MAX_KITTY_PENDING_BYTES {
        pending.reset();
        return None;
    }
    buffer.extend_from_slice(payload);
    if !done {
        return None;
    }
    let notification = TerminalNotification::new(&pending.title, &pending.body);
    pending.reset();
    notification
}

/// Whether an OSC 9 body (after `9;`) is an iTerm2 desktop notification.
/// Everything Ghostty's `osc9.zig` parses as a ConEmu command is not.
fn osc9_is_notification(data: &[u8]) -> bool {
    let at = |index: usize| data.get(index).copied();
    match at(0) {
        None => true,
        Some(b'1') => match at(1) {
            Some(b';') => false,
            Some(b'0') => match (data.len(), at(2), at(3)) {
                (2, _, _) => false,
                (length, Some(b';'), Some(b'0'..=b'3')) if length >= 4 => false,
                _ => true,
            },
            Some(b'1') => at(2) != Some(b';'),
            Some(b'2') => false,
            _ => true,
        },
        Some(b'2' | b'3' | b'6' | b'7' | b'8' | b'9') => at(1) != Some(b';'),
        Some(b'4') => !(at(1) == Some(b';') && matches!(at(2), Some(b'0'..=b'4'))),
        Some(b'5') => false,
        Some(_) => true,
    }
}

/// Ghostty's desktop notification limits, per terminal. Computed on arrival:
/// no timer runs for it.
#[derive(Debug, Default)]
pub(crate) struct NotificationGate {
    last: Option<(Instant, u64)>,
}

impl NotificationGate {
    /// Whether `notification` may be shown at `now`; records it when it may.
    pub(crate) fn admit(&mut self, notification: &TerminalNotification, now: Instant) -> bool {
        use std::hash::{Hash, Hasher};
        let mut hasher = std::collections::hash_map::DefaultHasher::new();
        notification.title.hash(&mut hasher);
        notification.body.hash(&mut hasher);
        let digest = hasher.finish();
        if let Some((last, last_digest)) = self.last {
            let elapsed = now.saturating_duration_since(last);
            if elapsed < NOTIFICATION_MIN_SPACING
                || (last_digest == digest && elapsed < NOTIFICATION_REPEAT_SPACING)
            {
                return false;
            }
        }
        self.last = Some((now, digest));
        true
    }
}

/// Generic terminal metadata retained from the output stream.
#[derive(Debug, Default)]
pub(crate) struct TerminalMetadata {
    osc: OscCollector,
    progress: String,
    /// The parsed progress last handed to the public graph.
    published_progress: Option<TerminalProgress>,
    kitty: KittyPending,
    notifications: Vec<TerminalNotification>,
    gate: NotificationGate,
    /// OSC 133 prompt marks since the last take (shell command history).
    shell_marks: Vec<crate::shell_history::ShellMark>,
    /// OSC 7501 records, fed by the terminal parser's callback. Shared so a
    /// replaced mirror terminal (resize, reconnect) keeps feeding them.
    program_status: crate::program_status::SharedProgramStatus,
    /// The running shell command (`terminal-activity-v1`).
    pub(crate) activity: crate::terminal_activity::ShellActivity,
    /// OSC 7577 report bodies (after `7577;`) since the last take, raw: only
    /// the daemon, which holds the pane's token, can check them.
    program_resume: crate::program_resume::PendingReports,
    /// The stream carried an OSC 133 mark: the shell's own state, newer than any a holder
    /// prologue hands on ([`Self::restore_handed_shell_state`]).
    shell_marks_seen: bool,
}

impl TerminalMetadata {
    /// Observe raw child output. The fast path avoids the state machine for
    /// ordinary output, which is the common case for non-OSC terminals.
    pub(crate) fn observe_output(&mut self, bytes: &[u8]) {
        // A framed string can cross reader chunks. Continue feeding bytes
        // while the collector is inside a control sequence, even when this
        // chunk contains no new ESC or C1 introducer.
        if self.osc.state == OscState::Ground
            && self.osc.utf8_continuations == 0
            && find_esc_or_high(bytes) == bytes.len()
        {
            return;
        }
        let (osc, mut sink) = self.split_osc();
        osc.observe(bytes, |body| sink.receive(body));
    }

    /// [`Self::observe_output`] and the title rewrite of
    /// `crate::prompt_mode_reset::write_output` (`titles`, the stream's
    /// [`ShellMarks::titles_mut`](crate::prompt_mode_reset::ShellMarks::titles_mut))
    /// in one walk of the bytes: the host parser's per-frame scan. Returns
    /// `bytes` with their title ops rewritten, for
    /// `crate::prompt_mode_reset::write_rewritten_output`.
    pub(crate) fn observe_output_rewriting_titles<'a>(
        &mut self,
        titles: &mut crate::terminal_title::TitleTracker,
        bytes: &'a [u8],
    ) -> Cow<'a, [u8]> {
        let (osc, mut sink) = self.split_osc();
        osc.observe_rewriting_titles(titles, bytes, |body| sink.receive(body))
    }

    fn split_osc(&mut self) -> (&mut OscCollector, OscBodySink<'_>) {
        let sink = OscBodySink {
            progress: &mut self.progress,
            kitty: &mut self.kitty,
            notifications: &mut self.notifications,
            shell_marks: &mut self.shell_marks,
            activity: &mut self.activity,
            program_resume: &mut self.program_resume,
            shell_marks_seen: &mut self.shell_marks_seen,
        };
        (&mut self.osc, sink)
    }
}

/// What a finished OSC body updates in [`TerminalMetadata`].
struct OscBodySink<'m> {
    progress: &'m mut String,
    kitty: &'m mut KittyPending,
    notifications: &'m mut Vec<TerminalNotification>,
    shell_marks: &'m mut Vec<crate::shell_history::ShellMark>,
    activity: &'m mut crate::terminal_activity::ShellActivity,
    program_resume: &'m mut crate::program_resume::PendingReports,
    shell_marks_seen: &'m mut bool,
}

impl OscBodySink<'_> {
    fn receive(&mut self, body: &[u8]) {
        let progress: &mut String = &mut *self.progress;
        let kitty: &mut KittyPending = &mut *self.kitty;
        let notifications: &mut Vec<TerminalNotification> = &mut *self.notifications;
        let shell_marks: &mut Vec<crate::shell_history::ShellMark> = &mut *self.shell_marks;
        let activity: &mut crate::terminal_activity::ShellActivity = &mut *self.activity;
        let Some(separator) = body.iter().position(|byte| *byte == b';') else {
            return;
        };
        let data = &body[separator + 1..];
        let notification = match &body[..separator] {
            b"9" => {
                *progress = String::from_utf8_lossy(data)
                    .chars()
                    .filter(|character| !character.is_control())
                    .take(MAX_PROGRESS_CHARS)
                    .collect();
                osc9_is_notification(data).then(|| TerminalNotification::new(b"", data)).flatten()
            }
            b"777" => {
                let Some(rest) = data.strip_prefix(b"notify;") else { return };
                let Some(title_end) = rest.iter().position(|byte| *byte == b';') else {
                    return;
                };
                TerminalNotification::new(&rest[..title_end], &rest[title_end + 1..])
            }
            b"99" => observe_kitty_notification(kitty, data),
            b"7577" => {
                self.program_resume.push(data);
                None
            }
            b"133" => {
                if let Some(mark) = crate::shell_history::ShellMark::parse(data) {
                    *self.shell_marks_seen = true;
                    match mark {
                        crate::shell_history::ShellMark::PromptStart => {
                            self.program_resume.prompt_after_command |=
                                self.program_resume.command_started;
                            self.program_resume.prompt_started = true;
                        }
                        crate::shell_history::ShellMark::CommandStart => {
                            self.program_resume.command_started = true;
                        }
                        _ => {}
                    }
                    let now_ms = crate::workspace_registry::unix_epoch_ms().unwrap_or(0);
                    if activity.observe(mark, now_ms) {
                        progress.clear();
                    }
                    if shell_marks.len() == crate::shell_history::MAX_PENDING_MARKS {
                        shell_marks.remove(0);
                    }
                    shell_marks.push(mark);
                }
                None
            }
            _ => None,
        };
        if let Some(notification) = notification {
            if notifications.len() == MAX_PENDING_NOTIFICATIONS {
                notifications.remove(0);
            }
            notifications.push(notification);
        }
    }
}

impl TerminalMetadata {
    /// Takes the shell state a holder prologue handed on (`HolderSink::take_handed_shell_state`),
    /// unless this stream already carried the shell's own OSC 133 marks, which are newer.
    pub(crate) fn restore_handed_shell_state(
        &mut self,
        state: crate::terminal_activity::ShellActivitySnapshot,
    ) -> bool {
        if self.shell_marks_seen {
            return false;
        }
        self.activity.restore(state);
        true
    }

    /// Metadata that keeps feeding `program_status` (a reconnect replaces the
    /// rest).
    #[cfg_attr(not(unix), allow(dead_code))]
    pub(crate) fn with_program_status(
        program_status: crate::program_status::SharedProgramStatus,
    ) -> Self {
        Self { program_status, ..Self::default() }
    }

    /// Replaces the OSC 7501 records with a terminal host's.
    pub(crate) fn restore_program_status(
        &self,
        snapshot: crate::program_status::ProgramStatusSnapshot,
    ) {
        self.program_status
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .restore(snapshot);
    }

    /// The OSC 7501 records this metadata publishes.
    pub(crate) fn program_status(&self) -> crate::program_status::SharedProgramStatus {
        self.program_status.clone()
    }

    /// OSC 7577 bodies and whether a prompt started, since the last call.
    pub(crate) fn take_program_resume(&mut self) -> crate::program_resume::PendingReports {
        std::mem::take(&mut self.program_resume)
    }

    /// The program word of a command that just started, for the next
    /// [`Self::take_program_resume`] (mux/agent_resume_offer.rs).
    pub(crate) fn note_started_program(&mut self, program: String) {
        self.program_resume.started_program = Some(program);
    }

    /// OSC 133 marks parsed since the last call, oldest first.
    pub(crate) fn take_shell_marks(&mut self) -> Vec<crate::shell_history::ShellMark> {
        std::mem::take(&mut self.shell_marks)
    }

    /// Desktop notifications parsed since the last call, oldest first.
    pub(crate) fn take_notifications(&mut self) -> Vec<TerminalNotification> {
        std::mem::take(&mut self.notifications)
    }

    /// `take_notifications` filtered by this terminal's rate limit.
    pub(crate) fn take_admitted_notifications(
        &mut self,
        now: Instant,
    ) -> Vec<TerminalNotification> {
        if self.notifications.is_empty() {
            return Vec::new();
        }
        let mut taken = self.take_notifications();
        taken.retain(|notification| self.gate.admit(notification, now));
        taken
    }

    /// The OSC 7501 `alerts` that pass this terminal's rate limit (the same
    /// one as OSC 9, 777 and 99: the specification asks terminals to
    /// rate-limit anything a record causes outside the terminal).
    ///
    /// A finish is not counted here: the mux drops it while the terminal's
    /// agent reports that turn through hooks, and a dropped finish must not
    /// take the slot of the alert after it (a sign-in it asks for in the same
    /// second). The mux counts a finish it posts (`admit_program_finish`).
    pub(crate) fn admit_program_status_alerts(
        &mut self,
        alerts: Vec<crate::program_status::ProgramStatusAlert>,
        now: Instant,
    ) -> Vec<TerminalNotification> {
        alerts
            .into_iter()
            .map(TerminalNotification::from_program_status)
            .filter(|notification| notification.program_done || self.gate.admit(notification, now))
            .collect()
    }

    /// Clears this terminal's rate limit, as a second without a notification would.
    #[cfg(test)]
    pub(crate) fn forget_rate_limit_for_test(&mut self) {
        self.gate = NotificationGate::default();
    }

    /// Whether an OSC 7501 finish the mux will post passes this terminal's
    /// rate limit; records it when it does.
    pub(crate) fn admit_program_finish(
        &mut self,
        notification: &TerminalNotification,
        now: Instant,
    ) -> bool {
        self.gate.admit(notification, now)
    }

    pub(crate) fn osc_progress(&self) -> &str {
        &self.progress
    }

    /// The parsed OSC 9;4 progress, when the retained text is one.
    pub(crate) fn progress(&self) -> Option<TerminalProgress> {
        parse_progress(&self.progress)
    }

    /// The parsed progress when it differs from the last one taken, marking
    /// it taken. `Some(None)` reports a removed progress.
    pub(crate) fn take_progress_change(&mut self) -> Option<Option<TerminalProgress>> {
        let current = self.progress();
        (current != self.published_progress).then(|| {
            self.published_progress = current;
            current
        })
    }

    /// The running shell command's state and start time, if one runs.
    pub(crate) fn command_activity(
        &self,
    ) -> Option<(crate::terminal_activity::CommandActivity, u64)> {
        self.activity.command()
    }

    /// Applies the terminal modes after an output chunk (`modes` reads
    /// them) to the running command; reads them only while the command
    /// still counts as non-interactive.
    pub(crate) fn observe_modes(
        &mut self,
        modes: impl FnOnce() -> crate::terminal_activity::TerminalModes,
    ) {
        if self.activity.wants_interactive_check() {
            self.activity.note_modes(modes());
        }
    }

    /// Whether the command or prompt fact changed since the last call (marks
    /// it taken): a durable edge, one terminal upsert commit.
    pub(crate) fn take_busy_change(&mut self) -> bool {
        self.activity.take_edge_change()
    }

    /// Whether the last output moved a whole publish interval since the last
    /// call (marks it taken): a live fact, never a commit.
    pub(crate) fn take_output_change(&mut self) -> bool {
        self.activity.take_output_change()
    }

    /// Whether `take_progress_change` or `take_busy_change` would report a
    /// change now; marks nothing.
    pub(crate) fn has_publication_change(&self) -> bool {
        self.progress() != self.published_progress || self.activity.has_change()
    }

    /// Restore a progress value carried by an authenticated terminal-host
    /// snapshot. Reject malformed values instead of silently changing the
    /// host's state at a reconnect boundary.
    pub(crate) fn set_osc_progress(&mut self, progress: &str) -> bool {
        if progress.chars().count() > MAX_PROGRESS_CHARS || progress.chars().any(char::is_control) {
            return false;
        }
        self.progress.clear();
        self.progress.push_str(progress);
        true
    }
}

#[cfg(test)]
#[path = "terminal_metadata_tests.rs"]
mod tests;
