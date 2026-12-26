//! The host's half of clipboard sync (caps `clipboard.text` and `clipboard.media`,
//! cmux-rd-proto `clipboard`): text, and with `clipboard.media` PNG images and files.
//!
//! Only a control session touches the shared machine's clipboard: a viewer's `clipboard`
//! in a view session is refused and counted, and the host reads its own clipboard only
//! while the viewer holds control. The host notices a change by the pasteboard's change
//! count, read at [`POLL_INTERVAL_US`] (4 Hz) and only inside the session loop, so the
//! reading stops with the session. A text the viewer just set is not sent back: the change
//! count after the write is taken as seen, and `ClipboardSync` skips a text both sides
//! already have.
//!
//! macOS: NSPasteboard (mac/pasteboard.rs). Linux: the session's X display (x11_clipboard.rs:
//! an owner window serves CLIPBOARD and PRIMARY, an XFixes watch counts other apps' copies).
//! A Wayland session without XWayland has no X display, so it offers nothing. Windows has no
//! `serve` session yet (windows_host.rs), so it offers nothing either.

// Off macOS and Linux no real pasteboard constructs a channel; the tests' fake one does.
#![cfg_attr(not(any(target_os = "macos", target_os = "linux")), allow(dead_code))]

use cmux_rd_proto::clipboard::{
    ClipboardItem, ClipboardPart, ClipboardSync, Offer, MAX_CLIPBOARD_MEDIA, MAX_CLIPBOARD_TEXT,
};
use cmux_rd_proto::control::Control;

/// How often a control session reads the pasteboard's change count (4 Hz).
pub const POLL_INTERVAL_US: u64 = 250_000;

/// What a pasteboard read found.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TextRead {
    /// No text on the pasteboard (an image, a file, nothing).
    None,
    Text(String),
    /// Text over the bound, of this many UTF-8 bytes; not copied.
    TooLarge(usize),
}

/// What a pasteboard read of an image or files found.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MediaRead {
    /// No image or files, or a copy whose text is what was copied
    /// (`cmux_rd_proto::clipboard::preferred`): send the text instead.
    None,
    /// A PNG image or files (each one read whole).
    Item(ClipboardItem),
    /// An image or files over the bound, of this many bytes; not read.
    TooLarge(usize),
}

/// The shared machine's clipboard (a fake one in tests).
pub trait Pasteboard {
    /// Grows on every change of the clipboard, by any app.
    fn change_count(&mut self) -> i64;
    /// Whether the app that copied marked its copy as a secret (a password, a pairing ticket).
    fn concealed(&mut self) -> bool {
        false
    }
    /// The clipboard's text, refused unread when over `max` UTF-8 bytes.
    fn read_text(&mut self, max: usize) -> TextRead;
    /// Replaces the clipboard with `text`.
    fn write_text(&mut self, text: &str) -> Result<(), String>;
    /// Whether this pasteboard reads and writes images and files (`clipboard.media`).
    fn media(&self) -> bool {
        false
    }
    /// The clipboard's image or files when they are the copy, refused unread over `max` bytes.
    fn read_media(&mut self, max: usize) -> MediaRead {
        let _ = max;
        MediaRead::None
    }
    /// Replaces the clipboard with an image or files (files staged on disk first,
    /// `clipboard_files::stage`).
    fn write_media(&mut self, item: &ClipboardItem) -> Result<(), String> {
        let _ = item;
        Err("this clipboard takes text only".into())
    }
}

/// nspasteboard.org's mark of a copy that is a secret: password managers and cmux's own tickets set it.
pub const CONCEALED: &str = "org.nspasteboard.ConcealedType";

/// Whether this host offers `clipboard.text`: only when the app that approved the session
/// asked for it (`serve`'s setup `"clipboard": true`, which the app and `linux-host` send for
/// every session that holds control: Leo, 2026-11-29, "the clipboard was not shared to the
/// screen sharing thing"; `host` never offers it), and only where the host has a clipboard it
/// can watch (macOS, an X display). With `link` only, as its one caller (`serve`).
#[cfg(feature = "link")]
pub fn offered(asked: bool, display: &str) -> bool {
    asked && available(display)
}

#[cfg(feature = "link")]
fn available(display: &str) -> bool {
    #[cfg(target_os = "macos")]
    {
        let _ = display;
        crate::mac::pasteboard::available()
    }
    #[cfg(target_os = "linux")]
    {
        crate::x11_clipboard::available(display)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = display;
        false
    }
}

/// The session's clipboard channel when the viewer and this host both listed the cap;
/// `display` is the session's (Linux: its X display).
pub fn open(negotiated_caps: &[String], display: &str, now_us: u64) -> Option<ClipboardChannel> {
    if !negotiated_caps.iter().any(|c| c == cmux_rd_core::service::caps::CLIPBOARD_TEXT) {
        return None;
    }
    #[cfg(target_os = "macos")]
    {
        let _ = display;
        let board = crate::mac::pasteboard::MacPasteboard::open()?;
        Some(ClipboardChannel::with_caps(Box::new(board), negotiated_caps, now_us))
    }
    #[cfg(target_os = "linux")]
    {
        match crate::x11_clipboard::X11Clipboard::open(display) {
            Ok(board) => {
                Some(ClipboardChannel::with_caps(Box::new(board), negotiated_caps, now_us))
            }
            Err(e) => {
                eprintln!("cmux-rd host: no clipboard on {display}: {e}");
                None
            }
        }
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = (display, now_us);
        None
    }
}

/// What became of one received `clipboard` message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Received {
    /// The item `seq` is on the shared machine's clipboard now.
    Applied(u64),
    /// A part of a longer text; more follow.
    Partial,
    /// Refused (`view`: not a control session; `part`: malformed, out of order or over the
    /// bound; `write`: the pasteboard refused it). Counted.
    Refused(&'static str),
}

/// Refused messages and texts, for the session's log.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Counters {
    pub view_refused: u64,
    pub write_failed: u64,
    pub local_too_large: u64,
    /// Local images or files over [`MAX_CLIPBOARD_MEDIA`].
    pub local_media_too_large: u64,
}

impl Counters {
    /// The session log's line for these counts; `None` when nothing was refused.
    pub fn log_line(&self) -> Option<String> {
        (*self != Self::default()).then(|| {
            format!(
                "cmux-rd host: clipboard: {} refused in view, {} writes failed, {} local texts over {MAX_CLIPBOARD_TEXT} bytes, {} local images or files over {MAX_CLIPBOARD_MEDIA} bytes",
                self.view_refused, self.write_failed, self.local_too_large, self.local_media_too_large
            )
        })
    }
}

pub struct ClipboardChannel {
    board: Box<dyn Pasteboard>,
    sync: ClipboardSync,
    /// The change count already handled (sent, set by the viewer, or passed outside control).
    seen_change: i64,
    next_poll_us: u64,
    counters: Counters,
}

impl ClipboardChannel {
    /// A channel that sends only changes after `now_us`, not what the clipboard holds at the
    /// session's start.
    #[cfg(test)]
    pub fn new(board: Box<dyn Pasteboard>, now_us: u64) -> Self {
        Self::with_media(board, false, now_us)
    }

    /// A channel that carries images and files too when both sides listed `clipboard.media`
    /// and the pasteboard can.
    pub fn with_caps(board: Box<dyn Pasteboard>, negotiated_caps: &[String], now_us: u64) -> Self {
        let media =
            negotiated_caps.iter().any(|c| c == cmux_rd_core::service::caps::CLIPBOARD_MEDIA);
        Self::with_media(board, media, now_us)
    }

    pub fn with_media(mut board: Box<dyn Pasteboard>, media: bool, now_us: u64) -> Self {
        let seen_change = board.change_count();
        let media = media && board.media();
        Self {
            board,
            sync: ClipboardSync::with_media(media),
            seen_change,
            next_poll_us: now_us.saturating_add(POLL_INTERVAL_US),
            counters: Counters::default(),
        }
    }

    /// Takes the viewer's `clipboard` message; `may_control`: the session holds control now.
    pub fn on_part(&mut self, part: ClipboardPart, may_control: bool) -> Received {
        if !may_control {
            self.counters.view_refused += 1;
            return Received::Refused("view");
        }
        match self.sync.receive(part) {
            Ok(Some((seq, item))) => match self.write(&item) {
                Ok(()) => {
                    // Our own write is not a change to send back.
                    self.seen_change = self.board.change_count();
                    Received::Applied(seq)
                }
                Err(e) => {
                    self.counters.write_failed += 1;
                    eprintln!("cmux-rd host: clipboard write failed: {e}");
                    Received::Refused("write")
                }
            },
            Ok(None) => Received::Partial,
            Err(e) => {
                eprintln!("cmux-rd host: clipboard part dropped: {e:?}");
                Received::Refused("part")
            }
        }
    }

    /// Reads the change count when due and returns the next `clipboard` part to send. Outside
    /// control nothing is read or sent, and a change made meanwhile is never sent later.
    pub fn poll(&mut self, now_us: u64, may_control: bool) -> Option<Control> {
        if now_us >= self.next_poll_us {
            self.next_poll_us = now_us.saturating_add(POLL_INTERVAL_US);
            let count = self.board.change_count();
            if count != self.seen_change {
                self.seen_change = count;
                if may_control {
                    self.offer_current();
                }
            }
        }
        if !may_control {
            self.sync.cancel_outgoing();
            return None;
        }
        self.sync.next_part(now_us).map(Control::from)
    }

    fn write(&mut self, item: &ClipboardItem) -> Result<(), String> {
        match item {
            ClipboardItem::Text(text) => self.board.write_text(text),
            media => self.board.write_media(media),
        }
    }

    /// Offers the clipboard's copy, but never one its app marked concealed: a password or a pairing
    /// ticket stays on this machine. Such a copy is not read, now or later.
    fn offer_current(&mut self) {
        if self.board.concealed() {
            return;
        }
        if self.sync.media() {
            match self.board.read_media(MAX_CLIPBOARD_MEDIA) {
                MediaRead::Item(item) => {
                    if self.sync.offer_item(item) == Offer::TooLarge {
                        self.counters.local_media_too_large += 1;
                    }
                    return;
                }
                MediaRead::TooLarge(len) => {
                    self.counters.local_media_too_large += 1;
                    eprintln!(
                        "cmux-rd host: clipboard image or files of {len} bytes not sent (over {MAX_CLIPBOARD_MEDIA})"
                    );
                    return;
                }
                MediaRead::None => {}
            }
        }
        match self.board.read_text(MAX_CLIPBOARD_TEXT) {
            TextRead::Text(text) => {
                if self.sync.offer(&text) == Offer::TooLarge {
                    self.counters.local_too_large += 1;
                }
            }
            TextRead::TooLarge(len) => {
                self.counters.local_too_large += 1;
                eprintln!(
                    "cmux-rd host: clipboard text of {len} bytes not sent (over {MAX_CLIPBOARD_TEXT})"
                );
            }
            TextRead::None => {}
        }
    }

    /// When [`Self::poll`] has work next; `None` outside control.
    pub fn next_deadline_us(&self, may_control: bool) -> Option<u64> {
        let send = self.sync.next_deadline_us().unwrap_or(u64::MAX);
        may_control.then_some(self.next_poll_us.min(send))
    }

    pub fn counters(&self) -> Counters {
        self.counters
    }
}

#[cfg(test)]
#[path = "clipboard_tests.rs"]
mod tests;
