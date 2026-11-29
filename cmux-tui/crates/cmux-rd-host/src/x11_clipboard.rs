//! The X11 desktop's clipboard as the session's clipboard (clipboard.rs `Pasteboard`): UTF-8
//! text, both ways, with no helper program (no xclip or xsel on the host).
//!
//! X has no pasteboard and no change count: a selection is owned by a client that hands its
//! contents out on request (ICCCM section 2). So this keeps two connections to the session's
//! display:
//!
//! - the owner's, served by its own thread: a hidden window that owns CLIPBOARD and PRIMARY
//!   after the viewer's copy and answers every app's `SelectionRequest` (TARGETS,
//!   UTF8_STRING, STRING, TEXT, text/plain), and an XFixes selection watch on CLIPBOARD that
//!   counts every change of owner by another client (a copy in any app): the change count
//!   the session polls.
//! - the reader's, used by the session's thread: `ConvertSelection` to UTF8_STRING (STRING
//!   when the owner has no UTF-8), read in INCR parts when the owner sends it that way, bounded
//!   by the clipboard's limit and a deadline, so a hung owner never holds the session.
//!
//! Host to viewer reads CLIPBOARD only: PRIMARY changes on every text selection, and the
//! viewer's Mac clipboard must not change each time something is highlighted on the host.
//! Viewer to host sets both, so Ctrl+V and a middle click paste what the viewer copied.

use crate::clipboard::{Pasteboard, TextRead};
use crate::Res;
use std::os::fd::AsRawFd;
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use x11rb::connection::{Connection, RequestConnection};
use x11rb::protocol::xfixes::{ConnectionExt as _, SelectionEventMask};
use x11rb::protocol::xproto::{
    Atom, AtomEnum, ConnectionExt as _, CreateWindowAux, EventMask, PropMode, Property,
    SelectionNotifyEvent, SelectionRequestEvent, Window, WindowClass, SELECTION_NOTIFY_EVENT,
};
use x11rb::protocol::Event;
use x11rb::rust_connection::RustConnection;
use x11rb::wrapper::ConnectionExt as _;
use x11rb::{CURRENT_TIME, NONE};

/// How long a read waits for the owner's answer (and for each INCR part).
const READ_DEADLINE: Duration = Duration::from_millis(750);
/// How long the owner's thread sleeps between event checks at most (its stop and any event
/// another thread's reply read queued without waking the socket).
const OWNER_TICK_NS: u64 = 50_000_000;

/// The atoms both connections use (interned once per connection; the values are the server's).
#[derive(Clone, Copy)]
struct Atoms {
    clipboard: Atom,
    primary: Atom,
    targets: Atom,
    utf8: Atom,
    text: Atom,
    text_plain: Atom,
    incr: Atom,
    /// The property a read asks the owner to put the text on.
    transfer: Atom,
}

impl Atoms {
    fn intern(conn: &RustConnection) -> Res<Self> {
        let get = |name: &str| -> Res<Atom> {
            Ok(conn.intern_atom(false, name.as_bytes())?.reply()?.atom)
        };
        Ok(Self {
            clipboard: get("CLIPBOARD")?,
            primary: AtomEnum::PRIMARY.into(),
            targets: get("TARGETS")?,
            utf8: get("UTF8_STRING")?,
            text: get("TEXT")?,
            text_plain: get("text/plain;charset=utf-8")?,
            incr: get("INCR")?,
            transfer: get("CMUX_RD_CLIPBOARD")?,
        })
    }

    /// The targets this host hands out its text as, `TARGETS` first.
    fn offered(&self) -> [Atom; 5] {
        [self.targets, self.utf8, Atom::from(AtomEnum::STRING), self.text, self.text_plain]
    }
}

/// What the owner's thread and the session share.
struct Shared {
    /// Grows each time another client takes CLIPBOARD (a copy in any app).
    changes: AtomicI64,
    /// The text this host owns CLIPBOARD and PRIMARY with (the viewer's last copy), if any.
    owned: Mutex<Option<Vec<u8>>>,
    stop: AtomicBool,
}

/// The session display's clipboard.
pub struct X11Clipboard {
    shared: Arc<Shared>,
    owner_conn: Arc<RustConnection>,
    owner: Window,
    reader: RustConnection,
    reader_window: Window,
    atoms: Atoms,
}

fn hidden_window(conn: &RustConnection, screen_num: usize, events: EventMask) -> Res<Window> {
    let root = conn.setup().roots[screen_num].root;
    let window = conn.generate_id()?;
    conn.create_window(
        x11rb::COPY_DEPTH_FROM_PARENT,
        window,
        root,
        -10,
        -10,
        1,
        1,
        0,
        WindowClass::INPUT_ONLY,
        x11rb::COPY_FROM_PARENT,
        &CreateWindowAux::new().event_mask(events),
    )?
    .check()?;
    Ok(window)
}

/// Whether X display `display` has a clipboard this host can watch (it answers, with XFixes).
#[cfg_attr(not(feature = "link"), allow(dead_code))]
pub fn available(display: &str) -> bool {
    let Ok((conn, _)) = x11rb::connect(Some(display)) else { return false };
    conn.xfixes_query_version(5, 0).ok().and_then(|c| c.reply().ok()).is_some()
}

impl X11Clipboard {
    /// Opens the clipboard of X display `display` (`:99`); an error when the display or XFixes
    /// is not there, and the session then has no clipboard.
    pub fn open(display: &str) -> Res<Self> {
        let (owner_conn, screen_num) = x11rb::connect(Some(display))?;
        owner_conn.xfixes_query_version(5, 0)?.reply()?;
        let atoms = Atoms::intern(&owner_conn)?;
        let owner = hidden_window(&owner_conn, screen_num, EventMask::NO_EVENT)?;
        owner_conn
            .xfixes_select_selection_input(
                owner,
                atoms.clipboard,
                SelectionEventMask::SET_SELECTION_OWNER
                    | SelectionEventMask::SELECTION_WINDOW_DESTROY
                    | SelectionEventMask::SELECTION_CLIENT_CLOSE,
            )?
            .check()?;
        let (reader, reader_screen) = x11rb::connect(Some(display))?;
        let reader_window = hidden_window(&reader, reader_screen, EventMask::PROPERTY_CHANGE)?;
        let shared = Arc::new(Shared {
            changes: AtomicI64::new(0),
            owned: Mutex::new(None),
            stop: AtomicBool::new(false),
        });
        let owner_conn = Arc::new(owner_conn);
        {
            let (conn, shared) = (Arc::clone(&owner_conn), Arc::clone(&shared));
            std::thread::Builder::new()
                .name("cmux-rd-x11-clipboard".into())
                .spawn(move || serve_owner(&conn, owner, atoms, &shared))?;
        }
        Ok(Self { shared, owner_conn, owner, reader, reader_window, atoms })
    }

    fn read(&self, max: usize) -> Res<TextRead> {
        if self.reader.get_selection_owner(self.atoms.clipboard)?.reply()?.owner == NONE {
            return Ok(TextRead::None);
        }
        for target in [self.atoms.utf8, Atom::from(AtomEnum::STRING)] {
            match self.convert(target, max)? {
                Some(read) => return Ok(read),
                None => continue,
            }
        }
        Ok(TextRead::None)
    }

    /// One `ConvertSelection` of CLIPBOARD to `target`: `None` when the owner refused it.
    fn convert(&self, target: Atom, max: usize) -> Res<Option<TextRead>> {
        let (conn, window, atoms) = (&self.reader, self.reader_window, self.atoms);
        conn.delete_property(window, atoms.transfer)?;
        conn.convert_selection(window, atoms.clipboard, target, atoms.transfer, CURRENT_TIME)?;
        conn.flush()?;
        let deadline = Instant::now() + READ_DEADLINE;
        let notify = loop {
            match next_event(conn, deadline)? {
                Some(Event::SelectionNotify(e))
                    if e.requestor == window && e.selection == atoms.clipboard =>
                {
                    break e;
                }
                Some(_) => {}
                None => return Err("clipboard owner did not answer".into()),
            }
        };
        if notify.property == NONE {
            return Ok(None);
        }
        // Read the property whole: a text over `max` is refused unread past the bound.
        let words = u32::try_from(max / 4 + 1).unwrap_or(u32::MAX);
        let reply =
            conn.get_property(true, window, atoms.transfer, AtomEnum::ANY, 0, words)?.reply()?;
        if reply.type_ == atoms.incr {
            return self.read_incr(max, deadline).map(Some);
        }
        let len = reply.value.len() + reply.bytes_after as usize;
        if len > max {
            return Ok(Some(TextRead::TooLarge(len)));
        }
        Ok(Some(text_of(reply.value)))
    }

    /// The INCR protocol (ICCCM 2.7.2): the owner puts each part on the property once it was
    /// deleted, and a part of zero length ends the text.
    fn read_incr(&self, max: usize, mut deadline: Instant) -> Res<TextRead> {
        let (conn, window, atoms) = (&self.reader, self.reader_window, self.atoms);
        let mut text = Vec::new();
        let mut over = 0usize;
        loop {
            match next_event(conn, deadline)? {
                Some(Event::PropertyNotify(e))
                    if e.window == window
                        && e.atom == atoms.transfer
                        && e.state == Property::NEW_VALUE =>
                {
                    let part = conn
                        .get_property(true, window, atoms.transfer, AtomEnum::ANY, 0, u32::MAX / 4)?
                        .reply()?;
                    if part.value.is_empty() {
                        break;
                    }
                    if text.len() + part.value.len() > max {
                        // Keep draining so the owner finishes, but keep none of it.
                        over += part.value.len();
                    } else {
                        text.extend_from_slice(&part.value);
                    }
                    deadline = Instant::now() + READ_DEADLINE;
                }
                Some(_) => {}
                None => return Err("clipboard owner stopped mid-transfer".into()),
            }
        }
        if over > 0 {
            return Ok(TextRead::TooLarge(text.len() + over));
        }
        Ok(text_of(text))
    }

    fn write(&self, text: &str) -> Res<()> {
        *self.shared.owned.lock().unwrap_or_else(|e| e.into_inner()) =
            Some(text.as_bytes().to_vec());
        let conn = &*self.owner_conn;
        for selection in [self.atoms.clipboard, self.atoms.primary] {
            conn.set_selection_owner(self.owner, selection, CURRENT_TIME)?;
        }
        let now = conn.get_selection_owner(self.atoms.clipboard)?.reply()?.owner;
        if now != self.owner {
            return Err("another client holds the clipboard".into());
        }
        Ok(())
    }
}

impl Drop for X11Clipboard {
    fn drop(&mut self) {
        // The owner's thread sees it within a tick and closes its connection; what this host
        // owned is gone with it (X gives the selection back to no one), as on a session's end
        // in any app that quits.
        self.shared.stop.store(true, Ordering::SeqCst);
    }
}

impl Pasteboard for X11Clipboard {
    fn change_count(&mut self) -> i64 {
        self.shared.changes.load(Ordering::SeqCst)
    }

    fn read_text(&mut self, max: usize) -> TextRead {
        match self.read(max) {
            Ok(read) => read,
            Err(e) => {
                eprintln!("cmux-rd host: x11 clipboard read: {e}");
                TextRead::None
            }
        }
    }

    fn write_text(&mut self, text: &str) -> Result<(), String> {
        self.write(text).map_err(|e| e.to_string())
    }
}

/// A UTF-8 text from a property's bytes (STRING is Latin-1, a subset in the ASCII it mostly is).
fn text_of(bytes: Vec<u8>) -> TextRead {
    match String::from_utf8(bytes) {
        Ok(text) => TextRead::Text(text),
        Err(e) => TextRead::Text(e.into_bytes().iter().map(|&b| char::from(b)).collect()),
    }
}

/// The next event on `conn`, waiting for the socket until `deadline`; `None` past it.
fn next_event(conn: &RustConnection, deadline: Instant) -> Res<Option<Event>> {
    loop {
        if let Some(event) = conn.poll_for_event()? {
            return Ok(Some(event));
        }
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Ok(None);
        }
        let fd = conn.stream().as_raw_fd();
        crate::fdwait::wait_readable(
            &[fd],
            Some(left.as_nanos().min(u128::from(u64::MAX)) as u64),
        )?;
    }
}

/// The owner's thread: counts other clients' copies and hands out the text this host owns.
fn serve_owner(conn: &RustConnection, owner: Window, atoms: Atoms, shared: &Shared) {
    while !shared.stop.load(Ordering::SeqCst) {
        let event = match conn.poll_for_event() {
            Ok(Some(event)) => event,
            Ok(None) => {
                let _ =
                    crate::fdwait::wait_readable(&[conn.stream().as_raw_fd()], Some(OWNER_TICK_NS));
                continue;
            }
            Err(e) => {
                eprintln!("cmux-rd host: x11 clipboard connection lost: {e}");
                return;
            }
        };
        match event {
            Event::XfixesSelectionNotify(e)
                if e.selection == atoms.clipboard && e.owner != owner =>
            {
                shared.changes.fetch_add(1, Ordering::SeqCst);
            }
            Event::SelectionClear(e) if e.owner == owner && e.selection == atoms.clipboard => {
                // Another app's copy replaced the viewer's text: stop handing it out.
                *shared.owned.lock().unwrap_or_else(|e| e.into_inner()) = None;
            }
            Event::SelectionRequest(request) => {
                let owned = shared.owned.lock().unwrap_or_else(|e| e.into_inner()).clone();
                if let Err(e) = answer(conn, &atoms, &request, owned.as_deref()) {
                    eprintln!("cmux-rd host: x11 clipboard answer: {e}");
                }
            }
            _ => {}
        }
    }
}

/// What a `SelectionRequest` for `target` gets: the targets list, the text, or a refusal.
#[derive(Debug, PartialEq, Eq)]
enum Answer {
    Targets,
    Text,
    Refuse,
}

fn answer_for(atoms: &Atoms, target: Atom, have_text: bool, fits: bool) -> Answer {
    if !have_text {
        return Answer::Refuse;
    }
    if target == atoms.targets {
        return Answer::Targets;
    }
    if atoms.offered()[1..].contains(&target) && fits {
        Answer::Text
    } else {
        Answer::Refuse
    }
}

fn answer(
    conn: &RustConnection,
    atoms: &Atoms,
    request: &SelectionRequestEvent,
    owned: Option<&[u8]>,
) -> Res<()> {
    // An obsolete client names no property: the target is the property then (ICCCM 2.2).
    let property = if request.property == NONE { request.target } else { request.property };
    // One ChangeProperty carries the text (BIG-REQUESTS raises the bound on any server cmux
    // shares); a text past it is refused rather than sent in INCR parts.
    let fits = owned.is_some_and(|t| t.len() + 64 < conn.maximum_request_bytes());
    let property = match answer_for(atoms, request.target, owned.is_some(), fits) {
        Answer::Targets => {
            conn.change_property32(
                PropMode::REPLACE,
                request.requestor,
                property,
                AtomEnum::ATOM,
                &atoms.offered(),
            )?;
            property
        }
        Answer::Text => {
            let kind = if request.target == Atom::from(AtomEnum::STRING) {
                Atom::from(AtomEnum::STRING)
            } else {
                atoms.utf8
            };
            conn.change_property8(
                PropMode::REPLACE,
                request.requestor,
                property,
                kind,
                owned.unwrap_or_default(),
            )?;
            property
        }
        Answer::Refuse => NONE,
    };
    let notify = SelectionNotifyEvent {
        response_type: SELECTION_NOTIFY_EVENT,
        sequence: 0,
        time: request.time,
        requestor: request.requestor,
        selection: request.selection,
        target: request.target,
        property,
    };
    conn.send_event(false, request.requestor, EventMask::NO_EVENT, notify)?;
    conn.flush()?;
    Ok(())
}

#[cfg(test)]
#[path = "x11_clipboard_tests.rs"]
mod tests;
