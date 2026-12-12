//! Which views a frame-notice hold quiets, and which readers it pokes each frame
//! (CmuxNextDesign/FrameNoticeHold.swift): a resize drag's, zoom's or key resize's spring turns
//! off `postsFrameChangedNotifications` on the views below its roots, so each moved view posts
//! one notice when the hold ends, not one per frame.
//!
//! The app hands the view tree (ids and the three facts the walk reads) and each frame's reader
//! rects; this answers the ids. Stays in Swift: the NSView walk itself, the property writes,
//! `FrameNoticeReaders`' weak map and its closures, `convert(_:to:)`.

use serde::{Deserialize, Serialize};

/// A view below a held root, as the walk reads it.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct NoticeView {
    /// The app's id for the view.
    pub id: String,
    /// An `NSScrollView`: never held, nor anything in it (clip and document notices drive its
    /// layout).
    pub is_scroll_view: bool,
    /// In the enclosing `FrameNoticeReaders`: someone reads its notices.
    pub is_reader: bool,
    /// `postsFrameChangedNotifications` now.
    pub posts_notices: bool,
    /// The subviews, back to front.
    pub children: Vec<NoticeView>,
}

/// A view's rect: `[x, y, width, height]`; none is `CGRect.null` (not in a window).
pub type Rect = Option<[f64; 4]>;

/// A reader the hold tracks, with its rects when the hold last looked.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Reader {
    /// The view's id.
    pub id: String,
    /// Its frame in its superview.
    pub frame: Rect,
    /// Its bounds in window coordinates.
    pub in_window: Rect,
}

/// What `hold(_:)` turns off and tracks.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Held {
    /// The views whose notices it turned off, in walk order; `release` turns each back on.
    pub held: Vec<String>,
    /// The readers it tracks, in walk order (their frame and window rects start as the app's
    /// `frames` gave them).
    pub readers: Vec<String>,
}

/// `hold(_:)`'s walk (`collect`) over `roots`. `readers_hosted`: a root has an enclosing
/// `FrameNoticeReadersHosting` view (with none, no view counts as a reader).
pub fn hold(roots: &[NoticeView], readers_hosted: bool) -> Held {
    let mut held = Held::default();
    for root in roots {
        collect(root, readers_hosted, &mut held);
    }
    held
}

fn collect(view: &NoticeView, readers_hosted: bool, held: &mut Held) {
    if view.is_scroll_view {
        return;
    }
    if readers_hosted && view.is_reader {
        held.readers.push(view.id.clone());
        return;
    }
    if view.posts_notices {
        held.held.push(view.id.clone());
    }
    for child in &view.children {
        collect(child, readers_hosted, held);
    }
}

/// What `noteFrame()` did.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Noted {
    /// The tracked readers with this frame's rects.
    pub readers: Vec<Reader>,
    /// The readers whose `onAncestorMove` runs, in order: they moved in the window with their
    /// own frame unchanged.
    pub on_ancestor_move: Vec<String>,
}

/// `noteFrame()`: `now` holds this frame's rects of the readers still alive (a gone reader is left
/// out and keeps its old rects).
pub fn note_frame(readers: &[Reader], now: &[Reader]) -> Noted {
    let mut noted = Noted { readers: readers.to_vec(), on_ancestor_move: Vec::new() };
    for reader in &mut noted.readers {
        let Some(seen) = now.iter().find(|r| r.id == reader.id) else { continue };
        if seen.in_window == reader.in_window {
            continue;
        }
        let own_frame_changed = seen.frame != reader.frame;
        reader.frame = seen.frame;
        reader.in_window = seen.in_window;
        if !own_frame_changed {
            noted.on_ancestor_move.push(reader.id.clone());
        }
    }
    noted
}
