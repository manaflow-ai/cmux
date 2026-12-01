//! The X11 desktop's clipboard as the session's clipboard (clipboard.rs `Pasteboard`): UTF-8
//! text, PNG images and files, both ways, with no helper program (no xclip or xsel on the
//! host).
//!
//! X has no pasteboard and no change count: a selection is owned by a client that hands its
//! contents out on request (ICCCM section 2). So this keeps two connections to the session's
//! display:
//!
//! - the owner's, served by its own thread: a hidden window that owns CLIPBOARD (and PRIMARY
//!   for a text) after the viewer's copy and answers every app's `SelectionRequest`, and an
//!   XFixes selection watch on CLIPBOARD that counts every change of owner by another client
//!   (a copy in any app): the change count the session polls. A text answers TARGETS,
//!   UTF8_STRING, STRING, TEXT and text/plain; an image `image/png`; files `text/uri-list`,
//!   `x-special/gnome-copied-files` (GNOME Files, Nautilus, Caja, Nemo paste these) and their
//!   paths as text. An answer larger than one request goes in INCR parts (ICCCM 2.7.2), each
//!   when the requestor deleted the last, and a requestor that stops taking them is dropped
//!   after [`INCR_DEADLINE`].
//! - the reader's, used by the session's thread: `ConvertSelection` of CLIPBOARD, read in INCR
//!   parts when the owner sends it that way, bounded by the clipboard's limit and a deadline,
//!   so a hung owner never holds the session. TARGETS first for an image or files: the copy's
//!   own order decides what was copied (`cmux_rd_proto::clipboard::preferred`).
//!
//! Received files are written to a folder of this session's (clipboard_files.rs) and the
//! clipboard names them. Host to viewer reads CLIPBOARD only: PRIMARY changes on every text
//! selection, and the viewer's Mac clipboard must not change each time something is
//! highlighted on the host. Viewer to host sets both for a text, so Ctrl+V and a middle click
//! paste what the viewer copied; an image or files set CLIPBOARD only.

use crate::clipboard::{MediaRead, Pasteboard, TextRead};
use crate::clipboard_files::{self, Stage};
use crate::Res;
use cmux_rd_proto::clipboard::{preferred, ClipboardItem, PreferredKind};
use std::os::fd::AsRawFd;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use x11rb::connection::{Connection, RequestConnection};
use x11rb::protocol::xfixes::{ConnectionExt as _, SelectionEventMask};
use x11rb::protocol::xproto::{
    Atom, AtomEnum, ChangeWindowAttributesAux, ConnectionExt as _, CreateWindowAux, EventMask,
    PropMode, Property, SelectionNotifyEvent, SelectionRequestEvent, Window, WindowClass,
    SELECTION_NOTIFY_EVENT,
};
use x11rb::protocol::Event;
use x11rb::rust_connection::RustConnection;
use x11rb::wrapper::ConnectionExt as _;
use x11rb::{CURRENT_TIME, NONE};

/// How long a read waits for the owner's answer (and for each INCR part).
const READ_DEADLINE: Duration = Duration::from_millis(750);
/// How long the owner waits for a requestor to take each INCR part before dropping it.
const INCR_DEADLINE: Duration = Duration::from_secs(5);
/// The largest INCR part this host sends (and the largest answer sent whole).
const INCR_CHUNK: usize = 256 * 1024;
/// The largest TARGETS list or file list read.
const LIST_MAX: usize = 1 << 20;
/// How long the owner's thread sleeps between event checks at most (its stop, INCR deadlines
/// and any event another thread's reply read queued without waking the socket).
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
    png: Atom,
    uri_list: Atom,
    gnome_files: Atom,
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
            text_plain: get("text/plain")?,
            incr: get("INCR")?,
            png: get("image/png")?,
            uri_list: get("text/uri-list")?,
            gnome_files: get("x-special/gnome-copied-files")?,
            transfer: get("CMUX_RD_CLIPBOARD")?,
        })
    }

    /// The targets a text goes out as, after TARGETS.
    fn text_targets(&self) -> [Atom; 4] {
        [self.utf8, Atom::from(AtomEnum::STRING), self.text, self.text_plain]
    }
}

/// What this host owns CLIPBOARD with (the viewer's last copy).
#[derive(Debug, Clone, PartialEq, Eq)]
enum Owned {
    Text(Arc<[u8]>),
    Png(Arc<[u8]>),
    /// Files staged on disk: their `text/uri-list`, `x-special/gnome-copied-files` and paths.
    Files {
        uris: Arc<[u8]>,
        gnome: Arc<[u8]>,
        paths: Arc<[u8]>,
    },
}

impl Owned {
    fn files(paths: &[PathBuf]) -> Self {
        Self::Files {
            uris: uri_list(paths).into_bytes().into(),
            gnome: gnome_copied_files(paths).into_bytes().into(),
            paths: paths
                .iter()
                .map(|p| p.to_string_lossy().into_owned())
                .collect::<Vec<_>>()
                .join("\n")
                .into_bytes()
                .into(),
        }
    }

    /// TARGETS' answer: TARGETS first, then what this content goes out as.
    fn targets(&self, atoms: &Atoms) -> Vec<Atom> {
        let mut out = vec![atoms.targets];
        match self {
            Self::Text(_) => out.extend(atoms.text_targets()),
            Self::Png(_) => out.push(atoms.png),
            Self::Files { .. } => {
                out.extend([atoms.uri_list, atoms.gnome_files]);
                out.extend(atoms.text_targets());
            }
        }
        out
    }
}

/// `text/uri-list` (RFC 2483) of `paths`: one file URL per line, CRLF after each.
fn uri_list(paths: &[PathBuf]) -> String {
    paths.iter().map(|p| format!("{}\r\n", clipboard_files::file_url(p))).collect()
}

/// `x-special/gnome-copied-files` of `paths`: `copy`, then one file URL per line.
fn gnome_copied_files(paths: &[PathBuf]) -> String {
    let mut out = String::from("copy");
    for p in paths {
        out.push('\n');
        out.push_str(&clipboard_files::file_url(p));
    }
    out
}

/// The local paths a `text/uri-list` or `x-special/gnome-copied-files` names (comments, the
/// `copy`/`cut` line and URLs that are not local files skipped).
fn parse_uris(bytes: &[u8]) -> Vec<PathBuf> {
    String::from_utf8_lossy(bytes)
        .split('\n')
        .map(|line| line.trim_end_matches('\r'))
        .filter(|line| !line.starts_with('#'))
        .filter_map(clipboard_files::url_path)
        .collect()
}

/// What the owner's thread and the session share.
struct Shared {
    /// Grows each time another client takes CLIPBOARD (a copy in any app).
    changes: AtomicI64,
    /// What this host owns CLIPBOARD (and PRIMARY, for a text) with, if anything.
    owned: Mutex<Option<Owned>>,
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
    stage: Stage,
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

/// A read's bytes, or the size past the bound (read no further).
#[derive(Debug, PartialEq, Eq)]
enum Bytes {
    Data(Vec<u8>),
    TooLarge(usize),
}

/// What a copy's TARGETS offer, in the copy's order.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Offered {
    /// `text/uri-list`, `x-special/gnome-copied-files` or neither (uri-list preferred).
    files: Option<Atom>,
    image: bool,
    text: bool,
    /// `image/png` comes before every text target.
    image_first: bool,
}

fn offered_of(atoms: &Atoms, targets: &[Atom]) -> Offered {
    let text_targets = atoms.text_targets();
    let first_text = targets.iter().position(|t| text_targets.contains(t));
    let image = targets.iter().position(|&t| t == atoms.png);
    let files = if targets.contains(&atoms.uri_list) {
        Some(atoms.uri_list)
    } else if targets.contains(&atoms.gnome_files) {
        Some(atoms.gnome_files)
    } else {
        None
    };
    Offered {
        files,
        image: image.is_some(),
        text: first_text.is_some(),
        image_first: match (image, first_text) {
            (Some(i), Some(t)) => i < t,
            (Some(_), None) => true,
            _ => false,
        },
    }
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
        Ok(Self { shared, owner_conn, owner, reader, reader_window, atoms, stage: Stage::new() })
    }

    fn has_owner(&self) -> Res<bool> {
        Ok(self.reader.get_selection_owner(self.atoms.clipboard)?.reply()?.owner != NONE)
    }

    fn read(&self, max: usize) -> Res<TextRead> {
        if !self.has_owner()? {
            return Ok(TextRead::None);
        }
        for target in [self.atoms.utf8, Atom::from(AtomEnum::STRING)] {
            match self.convert(target, max)? {
                Some(Bytes::Data(bytes)) => return Ok(text_of(bytes)),
                Some(Bytes::TooLarge(len)) => return Ok(TextRead::TooLarge(len)),
                None => continue,
            }
        }
        Ok(TextRead::None)
    }

    /// The copy's image or files, when they are what was copied.
    fn read_media_inner(&self, max: usize) -> Res<MediaRead> {
        if !self.has_owner()? {
            return Ok(MediaRead::None);
        }
        let Some(Bytes::Data(list)) = self.convert(self.atoms.targets, LIST_MAX)? else {
            return Ok(MediaRead::None);
        };
        let targets: Vec<Atom> =
            list.chunks_exact(4).map(|c| Atom::from_ne_bytes([c[0], c[1], c[2], c[3]])).collect();
        let offer = offered_of(&self.atoms, &targets);
        match preferred(offer.files.is_some(), offer.image, offer.text, offer.image_first) {
            Some(PreferredKind::Files) => {
                let Some(target) = offer.files else { return Ok(MediaRead::None) };
                match self.convert(target, LIST_MAX)? {
                    Some(Bytes::Data(bytes)) => {
                        Ok(clipboard_files::read_paths(&parse_uris(&bytes), max))
                    }
                    _ => Ok(MediaRead::None),
                }
            }
            Some(PreferredKind::Png) => match self.convert(self.atoms.png, max)? {
                Some(Bytes::Data(bytes)) if !bytes.is_empty() => {
                    Ok(MediaRead::Item(ClipboardItem::Png(bytes)))
                }
                Some(Bytes::TooLarge(len)) => Ok(MediaRead::TooLarge(len)),
                _ => Ok(MediaRead::None),
            },
            Some(PreferredKind::Text) | None => Ok(MediaRead::None),
        }
    }

    /// One `ConvertSelection` of CLIPBOARD to `target`: `None` when the owner refused it.
    fn convert(&self, target: Atom, max: usize) -> Res<Option<Bytes>> {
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
        // Read the property whole: one over `max` is refused unread past the bound.
        let words = u32::try_from(max / 4 + 1).unwrap_or(u32::MAX);
        let reply =
            conn.get_property(true, window, atoms.transfer, AtomEnum::ANY, 0, words)?.reply()?;
        if reply.type_ == atoms.incr {
            return self.read_incr(max, deadline).map(Some);
        }
        let len = reply.value.len() + reply.bytes_after as usize;
        if len > max {
            return Ok(Some(Bytes::TooLarge(len)));
        }
        Ok(Some(Bytes::Data(reply.value)))
    }

    /// The INCR protocol (ICCCM 2.7.2): the owner puts each part on the property once it was
    /// deleted, and a part of zero length ends the transfer.
    fn read_incr(&self, max: usize, mut deadline: Instant) -> Res<Bytes> {
        let (conn, window, atoms) = (&self.reader, self.reader_window, self.atoms);
        let mut data = Vec::new();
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
                    if over > 0 || data.len() + part.value.len() > max {
                        // Keep draining so the owner finishes, but keep none of it.
                        over += part.value.len();
                    } else {
                        data.extend_from_slice(&part.value);
                    }
                    deadline = Instant::now() + READ_DEADLINE;
                }
                Some(_) => {}
                None => return Err("clipboard owner stopped mid-transfer".into()),
            }
        }
        if over > 0 {
            return Ok(Bytes::TooLarge(data.len() + over));
        }
        Ok(Bytes::Data(data))
    }

    /// Owns CLIPBOARD (and PRIMARY when `primary`) with `owned`.
    fn own(&self, owned: Owned, primary: bool) -> Res<()> {
        *self.shared.owned.lock().unwrap_or_else(|e| e.into_inner()) = Some(owned);
        let conn = &*self.owner_conn;
        conn.set_selection_owner(self.owner, self.atoms.clipboard, CURRENT_TIME)?;
        if primary {
            conn.set_selection_owner(self.owner, self.atoms.primary, CURRENT_TIME)?;
        } else if conn.get_selection_owner(self.atoms.primary)?.reply()?.owner == self.owner {
            // PRIMARY held an older text of the viewer's: an image or files are not a selection.
            conn.set_selection_owner(NONE, self.atoms.primary, CURRENT_TIME)?;
        }
        let now = conn.get_selection_owner(self.atoms.clipboard)?.reply()?.owner;
        if now != self.owner {
            return Err("another client holds the clipboard".into());
        }
        Ok(())
    }

    fn write(&self, text: &str) -> Res<()> {
        self.own(Owned::Text(text.as_bytes().into()), true)
    }

    fn write_item(&mut self, item: &ClipboardItem) -> Res<()> {
        match item {
            ClipboardItem::Text(text) => self.write(text),
            ClipboardItem::Png(png) => self.own(Owned::Png(png.as_slice().into()), false),
            ClipboardItem::Files(files) => {
                let paths = self.stage.write(files)?;
                self.own(Owned::files(&paths), false)
            }
        }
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

    fn media(&self) -> bool {
        true
    }

    fn read_media(&mut self, max: usize) -> MediaRead {
        match self.read_media_inner(max) {
            Ok(read) => read,
            Err(e) => {
                eprintln!("cmux-rd host: x11 clipboard image or files read: {e}");
                MediaRead::None
            }
        }
    }

    fn write_media(&mut self, item: &ClipboardItem) -> Result<(), String> {
        self.write_item(item).map_err(|e| e.to_string())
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

/// One answer going out in INCR parts.
struct Incr {
    requestor: Window,
    property: Atom,
    kind: Atom,
    data: Arc<[u8]>,
    /// Bytes already put on the property; the zero-length end goes after the last.
    sent: usize,
    deadline: Instant,
}

/// The owner's thread: counts other clients' copies and hands out what this host owns.
fn serve_owner(conn: &RustConnection, owner: Window, atoms: Atoms, shared: &Shared) {
    let mut transfers: Vec<Incr> = Vec::new();
    while !shared.stop.load(Ordering::SeqCst) {
        let now = Instant::now();
        let before = transfers.len();
        transfers.retain(|t| t.deadline > now);
        if transfers.len() < before {
            eprintln!("cmux-rd host: x11 clipboard: a paste stopped taking its parts; dropped");
        }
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
                // Another app's copy replaced the viewer's: stop handing it out.
                *shared.owned.lock().unwrap_or_else(|e| e.into_inner()) = None;
            }
            Event::SelectionRequest(request) => {
                let owned = shared.owned.lock().unwrap_or_else(|e| e.into_inner()).clone();
                match answer(conn, &atoms, &request, owned.as_ref()) {
                    Ok(Some(incr)) => transfers.push(incr),
                    Ok(None) => {}
                    Err(e) => eprintln!("cmux-rd host: x11 clipboard answer: {e}"),
                }
            }
            Event::PropertyNotify(e) if e.state == Property::DELETE => {
                let Some(i) =
                    transfers.iter().position(|t| t.requestor == e.window && t.property == e.atom)
                else {
                    continue;
                };
                match send_part(conn, &mut transfers[i]) {
                    Ok(true) => {}
                    Ok(false) => {
                        let done = transfers.swap_remove(i);
                        if !transfers.iter().any(|t| t.requestor == done.requestor) {
                            let _ = conn.change_window_attributes(
                                done.requestor,
                                &ChangeWindowAttributesAux::new().event_mask(EventMask::NO_EVENT),
                            );
                            let _ = conn.flush();
                        }
                    }
                    Err(e) => {
                        eprintln!("cmux-rd host: x11 clipboard part: {e}");
                        transfers.swap_remove(i);
                    }
                }
            }
            _ => {}
        }
    }
}

/// Puts the next INCR part on the requestor's property: `true` while parts remain (the
/// zero-length end included), `false` once the end went.
fn send_part(conn: &RustConnection, t: &mut Incr) -> Res<bool> {
    let end = t.sent >= t.data.len();
    let part = t.data.get(t.sent..(t.sent + INCR_CHUNK).min(t.data.len())).unwrap_or_default();
    conn.change_property8(PropMode::REPLACE, t.requestor, t.property, t.kind, part)?;
    conn.flush()?;
    if end {
        return Ok(false);
    }
    t.sent += part.len();
    t.deadline = Instant::now() + INCR_DEADLINE;
    Ok(true)
}

/// What a `SelectionRequest` for `target` gets: the targets list, the data of a type, or a
/// refusal.
#[derive(Debug, PartialEq, Eq)]
enum Answer {
    Targets(Vec<Atom>),
    Data(Atom, Arc<[u8]>),
    Refuse,
}

fn answer_for(atoms: &Atoms, owned: Option<&Owned>, target: Atom) -> Answer {
    let Some(owned) = owned else { return Answer::Refuse };
    if target == atoms.targets {
        return Answer::Targets(owned.targets(atoms));
    }
    let string: Atom = AtomEnum::STRING.into();
    let text_kind = if target == string { string } else { atoms.utf8 };
    let is_text = atoms.text_targets().contains(&target);
    match owned {
        Owned::Text(text) if is_text => Answer::Data(text_kind, Arc::clone(text)),
        Owned::Png(png) if target == atoms.png => Answer::Data(atoms.png, Arc::clone(png)),
        Owned::Files { uris, .. } if target == atoms.uri_list => {
            Answer::Data(atoms.uri_list, Arc::clone(uris))
        }
        Owned::Files { gnome, .. } if target == atoms.gnome_files => {
            Answer::Data(atoms.gnome_files, Arc::clone(gnome))
        }
        Owned::Files { paths, .. } if is_text => Answer::Data(text_kind, Arc::clone(paths)),
        _ => Answer::Refuse,
    }
}

/// Whether `len` bytes go whole in one ChangeProperty, or in INCR parts.
fn whole(len: usize, max_request_bytes: usize) -> bool {
    len <= INCR_CHUNK && len + 64 < max_request_bytes
}

/// Answers one request; an INCR transfer it began, for the owner's thread to finish.
fn answer(
    conn: &RustConnection,
    atoms: &Atoms,
    request: &SelectionRequestEvent,
    owned: Option<&Owned>,
) -> Res<Option<Incr>> {
    // An obsolete client names no property: the target is the property then (ICCCM 2.2).
    let property = if request.property == NONE { request.target } else { request.property };
    let mut incr = None;
    let property = match answer_for(atoms, owned, request.target) {
        Answer::Targets(targets) => {
            conn.change_property32(
                PropMode::REPLACE,
                request.requestor,
                property,
                AtomEnum::ATOM,
                &targets,
            )?;
            property
        }
        Answer::Data(kind, data) if whole(data.len(), conn.maximum_request_bytes()) => {
            conn.change_property8(PropMode::REPLACE, request.requestor, property, kind, &data)?;
            property
        }
        Answer::Data(kind, data) => {
            // INCR: watch the requestor's deletes first, then announce the size (a lower
            // bound, ICCCM 2.7.2) and send each part once the requestor deleted the last.
            conn.change_window_attributes(
                request.requestor,
                &ChangeWindowAttributesAux::new().event_mask(EventMask::PROPERTY_CHANGE),
            )?;
            let size = u32::try_from(data.len()).unwrap_or(u32::MAX);
            conn.change_property32(
                PropMode::REPLACE,
                request.requestor,
                property,
                atoms.incr,
                &[size],
            )?;
            incr = Some(Incr {
                requestor: request.requestor,
                property,
                kind,
                data,
                sent: 0,
                deadline: Instant::now() + INCR_DEADLINE,
            });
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
    Ok(incr)
}

#[cfg(test)]
#[path = "x11_clipboard_tests.rs"]
mod tests;
