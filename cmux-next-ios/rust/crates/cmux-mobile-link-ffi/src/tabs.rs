//! The phone side of the `tabs` link service: the Mac's tab manifest, its deltas and the
//! content-hashed blobs (favicon, thumbnail, terminal screen) that fill every card of the tab
//! overview (Leo, 2026-11-22: "if the phone is simply browsing the opened tabs on the mac,
//! there should be no reason for there to be so many blank favicons and blank previews and
//! blank pages").
//!
//! The wire and the apply rules are `cmux-tab-snapshots` (shared with the Mac). This module
//! adds what only the phone decides:
//! - what to say on link-up ([`TabsMirror::link_up`]): `have` for the pictures already on
//!   disk, `resume` for the manifest it last applied, then its card geometry;
//! - which blobs to ask for first ([`want_order`]): every blob of the cards near the open
//!   tab, a whole card at a time, then the other cards' favicons, then their pictures;
//! - which blobs on disk no card shows any more ([`TabsMirror::unreferenced`]).
//!
//! and the stream framing: a link channel splits writes, so every frame travels behind a
//! 4-byte length (`cmux_tab_snapshots::stream`). What this returns to write is already
//! prefixed, and [`TabsMirror::receive`] takes the channel's chunks as they come.
//!
//! Swift only binds: it writes the bytes these return, saves a blob's bytes under its
//! hash and hands the rows to the overview.

use std::collections::HashSet;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use cmux_tab_snapshots::wire::Viewport;
use cmux_tab_snapshots::{Applied, BlobHash, Deframer, Message, Mirror, MirrorError, Row, length_prefixed};

/// The longest frame taken from the Mac: a page-size picture with room to spare. A longer
/// one cannot be skipped on a stream, so it ends the channel ([`TabsEvent::Broken`]).
const MAC_FRAME_CAP: usize = 32 << 20;

/// `frame` behind its length, as it is written to the channel.
fn framed(frame: &[u8]) -> Vec<u8> {
    // The phone's frames are a hash list or a few numbers: never near `u32::MAX`.
    length_prefixed(frame).unwrap_or_default()
}

/// The phone's card geometry, so the Mac cuts thumbnails at the card's pixel size.
#[derive(Debug, Clone, Default, PartialEq, uniffi::Record)]
pub struct TabsViewport {
    pub card_pixel_width: u32,
    pub card_aspect: f64,
    pub display_scale: f64,
    pub screen_pixel_w: u32,
    pub screen_pixel_h: u32,
}

/// One card. Hashes are lowercase sha256 hex, the name a blob is saved under.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct TabsRow {
    pub tab_id: String,
    /// The tab's durable id on the Mac (the daemon's `tab_resource_id`): `tab_id` names a tab
    /// only within one epoch, this one stays the tab's across them. Empty when unknown.
    pub tab_key: String,
    pub title: String,
    /// `browser`, `terminal`, `agent`, or a kind a newer Mac names.
    pub kind: String,
    pub favicon_hash: Option<String>,
    pub thumb_hash: Option<String>,
    pub thumb_w: u32,
    pub thumb_h: u32,
    /// The thumbnail's mime type (`image/jpeg`, `image/png`).
    pub thumb_mime: String,
    /// A terminal's screen as text (`text/x-cmux-screen`), `screen_cols` by `screen_rows`.
    pub screen_hash: Option<String>,
    pub screen_cols: u32,
    pub screen_rows: u32,
    /// The page-size picture, asked for only when a tab opens.
    pub frame_hash: Option<String>,
    pub captured_at_ms: i64,
    /// Every blob the card shows is on the phone.
    pub filled: bool,
}

/// What one frame from the Mac did. `send` is what to write back, in order, each already
/// behind its length.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum TabsEvent {
    /// The rows changed (a manifest or a delta): show them. `send` asks for what is missing.
    /// `epoch` names the Mac's run that handed out the tab ids: under another epoch the same
    /// id is another tab, so what was kept by id under the old one is void.
    Rows { epoch: String, rev: u64, rows: Vec<TabsRow>, send: Vec<Vec<u8>> },
    /// A blob whose bytes match its hash: save `bytes` under `hash`. `tab_ids` are the cards
    /// it completes a part of. `fresh` is false when the phone held it already.
    Blob { hash: String, mime: String, bytes: Vec<u8>, fresh: bool, tab_ids: Vec<String> },
    /// A delta that does not start at the phone's rev: nothing changed; `send` asks the Mac
    /// to resume from the phone's rev.
    Gap { send: Vec<Vec<u8>> },
    /// A frame that does not decode, a blob whose bytes do not hash to its name, or a kind a
    /// newer Mac sends: dropped, and the link stays up.
    Dropped { reason: String },
    /// The stream cannot be read further (a frame announced longer than the cap): close the
    /// channel. The next link-up resumes from the phone's rev.
    Broken { reason: String },
}

fn hex(hash: Option<BlobHash>) -> Option<String> {
    hash.map(|h| h.to_hex())
}

/// The blobs a card shows in the grid: favicon, then thumbnail or terminal screen. The
/// page-size frame is not one of them.
fn card_hashes(row: &Row) -> impl Iterator<Item = BlobHash> {
    [row.favicon_hash, row.thumb_hash, row.screen_hash].into_iter().flatten()
}

/// The order to ask for missing blobs, each hash once:
/// 1. the cards in `near` (nearest the open tab first), every blob of one card before the
///    next, so the cards on screen fill whole;
/// 2. the favicons of the other cards, in tab order (small, and a title row with its icon
///    reads as a tab even before its picture);
/// 3. the pictures of the other cards, in tab order.
pub(crate) fn want_order(rows: &[Row], near: &[String], holds: impl Fn(&BlobHash) -> bool) -> Vec<BlobHash> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    let mut push = |hash: BlobHash| {
        if !holds(&hash) && seen.insert(hash) {
            out.push(hash);
        }
    };
    let near_set: HashSet<&str> = near.iter().map(String::as_str).collect();
    for id in near {
        if let Some(row) = rows.iter().find(|r| &r.tab_id == id) {
            card_hashes(row).for_each(&mut push);
        }
    }
    let rest = || rows.iter().filter(|r| !near_set.contains(r.tab_id.as_str()));
    rest().filter_map(|r| r.favicon_hash).for_each(&mut push);
    rest().flat_map(|r| [r.thumb_hash, r.screen_hash]).flatten().for_each(&mut push);
    out
}

struct State {
    mirror: Mirror,
    /// The channel's bytes that are not a whole frame yet.
    deframer: Deframer,
    /// Tab ids nearest the open tab first, as the overview last said.
    near: Vec<String>,
    /// The last `want` written, so an unchanged list is not sent again.
    last_want: Vec<BlobHash>,
}

impl Default for State {
    fn default() -> Self {
        Self {
            mirror: Mirror::new(),
            deframer: Deframer::new(MAC_FRAME_CAP),
            near: Vec::new(),
            last_want: Vec::new(),
        }
    }
}

impl State {
    fn rows(&self) -> Vec<TabsRow> {
        self.mirror
            .rows()
            .iter()
            .map(|row| TabsRow {
                tab_id: row.tab_id.clone(),
                tab_key: row.tab_key.clone(),
                title: row.title.clone(),
                kind: row.kind.as_str().to_owned(),
                favicon_hash: hex(row.favicon_hash),
                thumb_hash: hex(row.thumb_hash),
                thumb_w: row.thumb_w,
                thumb_h: row.thumb_h,
                thumb_mime: row.thumb_mime.as_str().to_owned(),
                screen_hash: hex(row.screen_hash),
                screen_cols: row.screen_cols,
                screen_rows: row.screen_rows,
                frame_hash: hex(row.frame_hash),
                captured_at_ms: row.captured_at_ms,
                filled: card_hashes(row).all(|h| self.mirror.holds(&h)),
            })
            .collect()
    }

    /// A `want` for what is missing, or nothing when the list is the one last sent. An
    /// empty list is sent once after a non-empty one, so the Mac stops pushing for it.
    fn want(&mut self) -> Vec<Vec<u8>> {
        let order = want_order(self.mirror.rows(), &self.near, |h| self.mirror.holds(h));
        if order == self.last_want {
            return Vec::new();
        }
        self.last_want.clone_from(&order);
        vec![framed(&Message::Want(order).encode())]
    }
}

/// The phone's copy of the Mac's tab list for one link. Make one per Mac; it lives across
/// reconnects so a reconnect resumes from its rev instead of reading the manifest again.
#[derive(uniffi::Object)]
pub struct TabsMirror {
    state: Mutex<State>,
}

impl TabsMirror {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// One whole frame from the Mac.
    fn apply(state: &mut State, frame: &[u8]) -> TabsEvent {
        let msg = match Message::decode(frame) {
            Ok(msg) => msg,
            Err(err) => return TabsEvent::Dropped { reason: err.to_string() },
        };
        // The mirror keeps hashes, not bytes: the bytes are kept aside for Swift to save.
        let (blob_mime, blob_bytes) = match &msg {
            Message::Blob(blob) => (blob.mime.as_str().to_owned(), blob.bytes.clone()),
            _ => (String::new(), Vec::new()),
        };
        match state.mirror.apply(msg) {
            Ok(Applied::Manifest { rev } | Applied::Delta { rev }) => {
                let send = state.want();
                TabsEvent::Rows { epoch: state.mirror.epoch().to_owned(), rev, rows: state.rows(), send }
            }
            Ok(Applied::Gap { .. }) => {
                TabsEvent::Gap { send: state.mirror.resume_frame().iter().map(|f| framed(f)).collect() }
            }
            Ok(Applied::Blob { hash, fresh, .. }) => {
                let tab_ids = state
                    .mirror
                    .rows()
                    .iter()
                    .filter(|row| row.hashes().any(|h| h == hash))
                    .map(|row| row.tab_id.clone())
                    .collect();
                // What is still missing shrank by this one; the Mac drops it from its own
                // queue, so no new `want` is written for it.
                state.last_want.retain(|h| *h != hash);
                TabsEvent::Blob { hash: hash.to_hex(), mime: blob_mime, bytes: blob_bytes, fresh, tab_ids }
            }
            Err(
                err @ (MirrorError::Wire(_)
                | MirrorError::HashMismatch { .. }
                | MirrorError::WrongDirection(_)),
            ) => TabsEvent::Dropped { reason: err.to_string() },
        }
    }
}

#[uniffi::export]
impl TabsMirror {
    /// `held` are the hashes of the blobs on disk from earlier launches (a name that is not
    /// a sha256 hex is skipped).
    #[uniffi::constructor]
    pub fn new(held: Vec<String>) -> Arc<Self> {
        let mut mirror = Mirror::new();
        mirror.import_held(held.iter().filter_map(|h| BlobHash::from_hex(h)));
        Arc::new(Self { state: Mutex::new(State { mirror, ..State::default() }) })
    }

    /// The frames to write when the `tabs` channel opens, in order: `have`, `resume` (after
    /// a first manifest), then `viewport`.
    pub fn link_up(&self, viewport: TabsViewport) -> Vec<Vec<u8>> {
        let mut state = self.state();
        // The Mac forgot the last `want` with the old channel.
        state.last_want.clear();
        // Half a frame of the old channel means nothing on the new one.
        state.deframer = Deframer::new(MAC_FRAME_CAP);
        let mut frames = state.mirror.link_up_frames();
        frames.push(
            Message::Viewport(Viewport {
                card_pixel_width: viewport.card_pixel_width,
                card_aspect: viewport.card_aspect,
                display_scale: viewport.display_scale,
                screen_pixel_w: viewport.screen_pixel_w,
                screen_pixel_h: viewport.screen_pixel_h,
            })
            .encode(),
        );
        frames.iter().map(|frame| framed(frame)).collect()
    }

    /// Bytes read from the channel, cut wherever the link cut them. One event per frame
    /// they complete, in order; none when a frame is still arriving.
    pub fn receive(&self, chunk: Vec<u8>) -> Vec<TabsEvent> {
        let mut state = self.state();
        state.deframer.push(&chunk);
        let mut events = Vec::new();
        loop {
            match state.deframer.next_frame() {
                Ok(Some(frame)) => events.push(Self::apply(&mut state, &frame)),
                Ok(None) => return events,
                Err(err) => {
                    events.push(TabsEvent::Broken { reason: err.to_string() });
                    return events;
                }
            }
        }
    }

    /// The overview's cards nearest the open tab, nearest first (the cards on screen). The
    /// frames to write: a reordered `want`, or nothing when the order of what is missing did
    /// not change.
    pub fn set_near(&self, tab_ids: Vec<String>) -> Vec<Vec<u8>> {
        let mut state = self.state();
        state.near = tab_ids;
        state.want()
    }

    /// The rows as last applied, in tab order.
    pub fn rows(&self) -> Vec<TabsRow> {
        self.state().rows()
    }

    /// The rev of the last manifest or delta applied, if any.
    pub fn rev(&self) -> Option<u64> {
        self.state().mirror.rev()
    }

    /// A `want` for one tab's page-size frame, written when the person opens the tab.
    /// Nothing when the row has none or the phone holds it.
    pub fn want_frame(&self, tab_id: String) -> Vec<Vec<u8>> {
        let state = self.state();
        let Some(hash) = state
            .mirror
            .rows()
            .iter()
            .find(|row| row.tab_id == tab_id)
            .and_then(|row| row.frame_hash)
            .filter(|hash| !state.mirror.holds(hash))
        else {
            return Vec::new();
        };
        // The frame first, then what the grid still misses, so asking for a page does not
        // drop the cards from the Mac's list (a `want` replaces the last).
        let mut order = vec![hash];
        order.extend(
            want_order(state.mirror.rows(), &state.near, |h| state.mirror.holds(h))
                .into_iter()
                .filter(|h| *h != hash),
        );
        vec![framed(&Message::Want(order).encode())]
    }

    /// Of `on_disk`, the blob names no row shows any more: the ones the phone deletes.
    /// Before a first manifest nothing is known to be unused, so nothing is returned.
    /// The mirror stops holding them: the mirror lives across reconnects, and a `have` that
    /// still named a deleted blob would keep the Mac from sending it when a row names it again
    /// (a page reopened shows its old favicon hash).
    pub fn unreferenced(&self, on_disk: Vec<String>) -> Vec<String> {
        let mut state = self.state();
        if state.mirror.rev().is_none() {
            return Vec::new();
        }
        let used: HashSet<String> =
            state.mirror.rows().iter().flat_map(Row::hashes).map(|h| h.to_hex()).collect();
        let gone: Vec<String> = on_disk.into_iter().filter(|name| !used.contains(name)).collect();
        state.mirror.forget(gone.iter().filter_map(|name| BlobHash::from_hex(name)));
        gone
    }
}

#[cfg(test)]
#[path = "tabs_tests.rs"]
mod tests;
