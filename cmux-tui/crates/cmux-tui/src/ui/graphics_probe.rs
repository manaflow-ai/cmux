//! Startup terminal capability probing (cell pixel metrics, Kitty support, and
//! lossless replay of user input read alongside probe replies).

use std::io::Write;
use std::time::Duration;
#[cfg(unix)]
use std::time::Instant;

use crossterm::event::HostReply;

pub(super) const FALLBACK_CELL_PIXELS: (u16, u16) = (8, 16);
const TERMINAL_PROBE_TIMEOUT: Duration = Duration::from_millis(180);
const STARTUP_INPUT_MAX_INCOMPLETE_BYTES: usize = 4 * 1024;
#[cfg(unix)]
const STARTUP_INPUT_CONTINUATION_TIMEOUT: Duration = Duration::from_millis(100);

#[derive(Debug, Default)]
pub struct StartupTerminalInput {
    pub(super) events: Vec<crossterm::event::Event>,
    pub(super) incomplete: Vec<u8>,
}

impl StartupTerminalInput {
    #[cfg(any(unix, test))]
    pub(super) fn append(&mut self, bytes: &[u8]) {
        let mut remaining = bytes;
        while !remaining.is_empty() {
            let available =
                STARTUP_INPUT_MAX_INCOMPLETE_BYTES.saturating_sub(self.incomplete.len());
            let take = available.min(remaining.len());
            let Some((head, tail)) = remaining.split_at_checked(take) else {
                break;
            };
            self.incomplete.extend_from_slice(head);
            remaining = tail;

            let parsed = split_pending_input(&self.incomplete);
            self.events.extend(parsed.events);
            self.incomplete = parsed.incomplete;
            if remaining.is_empty() {
                break;
            }
            if self.incomplete.len() >= STARTUP_INPUT_MAX_INCOMPLETE_BYTES {
                self.events.extend(parse_incomplete_input_lossy(&self.incomplete));
                self.incomplete.clear();
            }
        }
    }
}

#[derive(Debug)]
pub struct StartupTerminalProbe {
    pub cell_pixels: (u16, u16),
    pub graphics_supported: bool,
    pub pending_input: StartupTerminalInput,
}

#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct ParsedTerminalProbe {
    pub(super) window_pixels: Option<(u32, u32)>,
    pub(super) kitty_supported: Option<bool>,
    pub(super) primary_device_attributes: bool,
    pub(super) pending_input: Vec<u8>,
}

#[cfg(unix)]
pub(super) fn write_terminal_probe_queries(stdout: &mut impl Write, query_window_pixels: bool) {
    if query_window_pixels {
        let _ = write!(stdout, "\x1b[14t");
    }
    let _ = write!(stdout, "\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\\x1b[c");
    let _ = stdout.flush();
}

#[cfg(not(unix))]
pub(super) fn write_terminal_probe_queries(_stdout: &mut impl Write, _query_window_pixels: bool) {}

/// Probe terminal capabilities in one exchange and return any user input read
/// alongside the replies. The final DA1 request acts as an ordering marker:
/// any preceding Kitty reply advertises support, while its absence does not
/// make terminals that ignore the Kitty APC wait for the full timeout.
pub fn probe_terminal(known_cell_pixels: Option<(u16, u16)>) -> StartupTerminalProbe {
    let ioctl_pixels = ioctl_cell_pixels();
    // Only ask when the reply can be read back. `read_stdin_until` is a
    // non-unix no-op, so on Windows these queries would be answered by the
    // host terminal and left in stdin, and the normal input loop would then
    // deliver `CSI 4;h;w t` and the DA1 reply to the focused pane as typed
    // input. Nothing is lost by staying quiet: `ioctl_cell_pixels` is already
    // `None` here so the pixel query could not resolve anything, and graphics
    // stay off because `GraphicsWriter::platform_supported()` is `cfg!(unix)`.
    // `host_colors::probe_default_colors` gates its own probe the same way.
    if !cfg!(unix) {
        return StartupTerminalProbe {
            cell_pixels: resolve_cell_pixels(known_cell_pixels, ioctl_pixels),
            graphics_supported: false,
            pending_input: StartupTerminalInput::default(),
        };
    }
    let terminal_size = crossterm::terminal::size().ok();
    let query_window_pixels =
        ioctl_pixels.is_none() && terminal_size.is_some_and(|(cols, rows)| cols > 0 && rows > 0);

    let mut stdout = std::io::stdout();
    write_terminal_probe_queries(&mut stdout, query_window_pixels);

    let bytes = read_stdin_until(TERMINAL_PROBE_TIMEOUT, terminal_probe_complete);
    let parsed = parse_terminal_probe(&bytes);
    let queried_pixels =
        terminal_size.zip(parsed.window_pixels).and_then(|((cols, rows), (width, height))| {
            cell_pixels_from_window_size(cols, rows, width, height)
        });
    StartupTerminalProbe {
        cell_pixels: resolve_cell_pixels(known_cell_pixels, ioctl_pixels.or(queried_pixels)),
        graphics_supported: parsed.kitty_supported.unwrap_or(false),
        pending_input: split_pending_input(&parsed.pending_input),
    }
}

/// Resolve host cell metrics without treating an absent resize-time ioctl
/// value as a new measurement. Some outer terminals zero `ws_xpixel` and
/// `ws_ypixel` after `TIOCSWINSZ`; in that case the last real measurement is
/// more accurate than the synthetic startup fallback.
pub fn detect_cell_pixels(known: Option<(u16, u16)>) -> (u16, u16) {
    resolve_cell_pixels(known, ioctl_cell_pixels())
}

pub(super) fn resolve_cell_pixels(
    known: Option<(u16, u16)>,
    detected: Option<(u16, u16)>,
) -> (u16, u16) {
    detected.or(known).unwrap_or(FALLBACK_CELL_PIXELS)
}

pub(super) fn cell_pixels_from_terminal_size(
    cols: u16,
    rows: u16,
    width_px: u16,
    height_px: u16,
) -> Option<(u16, u16)> {
    if cols == 0 || rows == 0 || width_px == 0 || height_px == 0 {
        return None;
    }
    Some(((width_px / cols).max(1), (height_px / rows).max(1)))
}

pub(super) fn cell_pixels_from_window_size(
    cols: u16,
    rows: u16,
    width_px: u32,
    height_px: u32,
) -> Option<(u16, u16)> {
    if cols == 0 || rows == 0 || width_px == 0 || height_px == 0 {
        return None;
    }
    let width = (width_px / u32::from(cols)).clamp(1, u32::from(u16::MAX));
    let height = (height_px / u32::from(rows)).clamp(1, u32::from(u16::MAX));
    let Ok(width) = u16::try_from(width) else { return None };
    let Ok(height) = u16::try_from(height) else { return None };
    Some((width, height))
}

#[cfg(unix)]
fn ioctl_cell_pixels() -> Option<(u16, u16)> {
    let mut ws: libc::winsize = unsafe { std::mem::zeroed() };
    let ok = unsafe { libc::ioctl(libc::STDOUT_FILENO, libc::TIOCGWINSZ, &mut ws) } == 0;
    ok.then(|| cell_pixels_from_terminal_size(ws.ws_col, ws.ws_row, ws.ws_xpixel, ws.ws_ypixel))
        .flatten()
}

#[cfg(not(unix))]
fn ioctl_cell_pixels() -> Option<(u16, u16)> {
    None
}

#[cfg(unix)]
fn read_stdin_until(timeout: Duration, complete: impl Fn(&[u8]) -> bool) -> Vec<u8> {
    let start = Instant::now();
    let mut out = Vec::new();
    while start.elapsed() < timeout {
        let available = STARTUP_INPUT_MAX_INCOMPLETE_BYTES.saturating_sub(out.len());
        if available == 0 {
            break;
        }
        let remaining = timeout.saturating_sub(start.elapsed());
        let poll_ms = i32::try_from(remaining.min(Duration::from_millis(20)).as_millis())
            .unwrap_or(20);
        let mut fd = libc::pollfd { fd: libc::STDIN_FILENO, events: libc::POLLIN, revents: 0 };
        let ready = unsafe { libc::poll(&mut fd, 1, poll_ms) };
        if ready <= 0 {
            continue;
        }
        let mut buf = [0u8; 1024];
        let n = unsafe {
            libc::read(libc::STDIN_FILENO, buf.as_mut_ptr().cast(), buf.len().min(available))
        };
        let Ok(count) = usize::try_from(n) else {
            break;
        };
        if count == 0 {
            break;
        }
        if let Some(chunk) = buf.get(..count) {
            out.extend_from_slice(chunk);
        }
        if complete(&out) {
            // Drain bytes that are already queued with the replies so an
            // input sequence split at this read boundary remains intact.
            let mut pending =
                libc::pollfd { fd: libc::STDIN_FILENO, events: libc::POLLIN, revents: 0 };
            if unsafe { libc::poll(&mut pending, 1, 0) } <= 0 {
                break;
            }
        }
    }
    out
}

#[cfg(not(unix))]
fn read_stdin_until(_timeout: Duration, _complete: impl Fn(&[u8]) -> bool) -> Vec<u8> {
    Vec::new()
}

fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|window| window == needle)
}

pub(super) fn terminal_probe_complete(bytes: &[u8]) -> bool {
    parse_terminal_probe(bytes).primary_device_attributes
}

pub(super) fn parse_terminal_probe(bytes: &[u8]) -> ParsedTerminalProbe {
    let mut parsed = ParsedTerminalProbe::default();
    let mut offset = 0usize;
    while let Some(rest) = bytes.get(offset..) {
        if rest.is_empty() {
            break;
        }
        if let Some(after_csi) = rest.strip_prefix(b"\x1b[")
            && let Some(relative_end) =
                after_csi.iter().position(|byte| (0x40..=0x7e).contains(byte))
            && let Some(parameters) = after_csi.get(..relative_end)
            && let Some(&final_byte) = after_csi.get(relative_end)
        {
            let end = offset.saturating_add(2).saturating_add(relative_end).saturating_add(1);
            if final_byte == b'c' && parameters.starts_with(b"?") {
                parsed.primary_device_attributes = true;
                offset = end;
                continue;
            }
            if final_byte == b't'
                && let Some(pixels) = parse_window_pixel_response(parameters)
            {
                parsed.window_pixels = Some(pixels);
                offset = end;
                continue;
            }
        }
        if let Some(after_apc) = rest.strip_prefix(b"\x1b_")
            && let Some(relative_end) = find_bytes(after_apc, b"\x1b\\")
        {
            let end = offset.saturating_add(2).saturating_add(relative_end).saturating_add(2);
            if let Some(sequence) = bytes.get(offset..end)
                && let Some(supported) = parse_kitty_probe_response(sequence)
            {
                parsed.kitty_supported = Some(supported);
                offset = end;
                continue;
            }
        }
        if let Some(&byte) = rest.first() {
            parsed.pending_input.push(byte);
        }
        offset = offset.saturating_add(1);
    }
    parsed
}

fn parse_window_pixel_response(parameters: &[u8]) -> Option<(u32, u32)> {
    let response = std::str::from_utf8(parameters).ok()?;
    let mut parts = response.split(';');
    if parts.next()? != "4" {
        return None;
    }
    let height = parts.next()?.parse().ok()?;
    let width = parts.next()?.parse().ok()?;
    (parts.next().is_none() && width > 0 && height > 0).then_some((width, height))
}

fn parse_kitty_probe_response(sequence: &[u8]) -> Option<bool> {
    let marker = b"Gi=31;";
    let status_start = find_bytes(sequence, marker)?.saturating_add(marker.len());
    let tail = sequence.get(status_start..)?;
    let status_len = find_bytes(tail, b"\x1b\\")?;
    Some(tail.get(..status_len)?.starts_with(b"OK"))
}

pub(super) fn split_pending_input(bytes: &[u8]) -> StartupTerminalInput {
    let mut events = Vec::new();
    let mut offset = 0usize;
    while let Some(rest) = bytes.get(offset..) {
        if rest.is_empty() {
            break;
        }
        // A host's late OSC reply (a color query `host_colors.rs` stopped
        // waiting for) is no input: drop it, or wait for its end.
        match host_reply(rest) {
            HostReply::Complete(length) => {
                offset = offset.saturating_add(length);
                continue;
            }
            HostReply::Partial if rest.len() > 2 => break,
            HostReply::Partial | HostReply::NotAReply => {}
        }
        if let Some((event, consumed)) = parse_one_input_event(rest) {
            events.push(event);
            offset = offset.saturating_add(consumed);
            continue;
        }
        break;
    }
    StartupTerminalInput { events, incomplete: bytes.get(offset..).unwrap_or_default().to_vec() }
}

#[cfg(test)]
pub(super) fn parse_pending_input(bytes: &[u8]) -> Vec<crossterm::event::Event> {
    split_pending_input(bytes).events
}

pub(super) fn parse_incomplete_input_lossy(bytes: &[u8]) -> Vec<crossterm::event::Event> {
    let mut events = Vec::new();
    let mut offset = 0usize;
    while let Some(rest) = bytes.get(offset..) {
        if rest.is_empty() {
            break;
        }
        // The start of a host color reply whose end never came is still no
        // input; an `ESC ]` that is only the start of one (`ESC ]`, `ESC ] 1`,
        // `ESC ] 11`) is Alt+], and the bytes after it are keys.
        if host_reply(rest) == HostReply::Partial {
            if rest.len() >= REPLY_TEXT_START {
                break;
            }
            events.push(crossterm::event::Event::Key(crossterm::event::KeyEvent::new(
                crossterm::event::KeyCode::Char(']'),
                crossterm::event::KeyModifiers::ALT,
            )));
            offset = offset.saturating_add(2);
            continue;
        }
        if let Some((event, consumed)) = parse_one_input_event(rest) {
            events.push(event);
            offset = offset.saturating_add(consumed);
            continue;
        }
        let code = if rest.first() == Some(&b'\x1b') {
            crossterm::event::KeyCode::Esc
        } else {
            crossterm::event::KeyCode::Char(char::REPLACEMENT_CHARACTER)
        };
        events.push(crossterm::event::Event::Key(crossterm::event::KeyEvent::new(
            code,
            crossterm::event::KeyModifiers::NONE,
        )));
        offset = offset.saturating_add(1);
    }
    events
}

/// Finish an input sequence whose prefix was consumed while probing the host
/// terminal, then return to crossterm for normal live input. Waiting is
/// bounded so a literal Escape key cannot stall startup indefinitely.
pub(crate) fn finish_startup_input(
    mut pending: StartupTerminalInput,
) -> Vec<crossterm::event::Event> {
    #[cfg(unix)]
    {
        let deadline = Instant::now() + STARTUP_INPUT_CONTINUATION_TIMEOUT;
        while !pending.incomplete.is_empty() {
            let mut read_more = false;
            while Instant::now() < deadline {
                let remaining = deadline.saturating_duration_since(Instant::now());
                let poll_ms =
                    i32::try_from(remaining.min(Duration::from_millis(20)).as_millis().max(1))
                        .unwrap_or(20);
                let mut fd =
                    libc::pollfd { fd: libc::STDIN_FILENO, events: libc::POLLIN, revents: 0 };
                let ready = unsafe { libc::poll(&mut fd, 1, poll_ms) };
                if ready < 0 {
                    if std::io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
                        continue;
                    }
                    break;
                }
                if ready == 0 {
                    continue;
                }
                let mut bytes = [0_u8; 1024];
                let count = unsafe {
                    libc::read(libc::STDIN_FILENO, bytes.as_mut_ptr().cast(), bytes.len())
                };
                let Ok(count) = usize::try_from(count) else {
                    break;
                };
                if count == 0 {
                    break;
                }
                if let Some(chunk) = bytes.get(..count) {
                    pending.append(chunk);
                }
                read_more = true;
                break;
            }
            if !read_more {
                break;
            }
        }
    }

    if !pending.incomplete.is_empty() {
        pending.events.extend(parse_incomplete_input_lossy(&pending.incomplete));
    }
    pending.events
}

/// Where a host color reply's text starts: after `ESC ] 1 0 ;` or
/// `ESC ] 1 1 ;`.
const REPLY_TEXT_START: usize = 5;

/// A host OSC reply at the start of `bytes` (vendored Crossterm's scanner;
/// `vendor/crossterm/CMUX_PATCH.md`).
fn host_reply(bytes: &[u8]) -> HostReply {
    crossterm::event::scan_host_reply(bytes)
}

fn parse_one_input_event(bytes: &[u8]) -> Option<(crossterm::event::Event, usize)> {
    let minimum = usize::from(bytes.first() == Some(&b'\x1b') && bytes.len() > 1).saturating_add(1);
    for end in minimum..=bytes.len() {
        let slice = bytes.get(..end)?;
        let Some((event, used)) = parse_startup_input_event(slice) else { continue };
        return Some((event, used.min(end)));
    }
    None
}

/// The event at the start of `bytes` and how many bytes it used (Alt+]
/// from an `ESC ]` that is no host reply uses 2; the rest are keys).
#[cfg(unix)]
fn parse_startup_input_event(bytes: &[u8]) -> Option<(crossterm::event::Event, usize)> {
    crossterm::event::parse_event_len_from_bytes(bytes, true).ok().flatten()
}

#[cfg(not(unix))]
fn parse_startup_input_event(bytes: &[u8]) -> Option<(crossterm::event::Event, usize)> {
    let event = terminput::Event::parse_from(bytes).ok().flatten()?;
    terminput_crossterm::to_crossterm(event).ok().map(|event| (event, bytes.len()))
}
