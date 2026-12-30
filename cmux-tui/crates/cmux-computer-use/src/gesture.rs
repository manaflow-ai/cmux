//! What a call does as a row of single events: text as keys, a drag. Each platform posts the
//! events; the row is the same on all, with the person's Stop asked between any two
//! ([`crate::stop::checkpoint`]) and no button left down.

use crate::desktop::{DResult, Point};
use crate::stop::checkpoint;

/// Sends `text` one character at a time through `key` (its press and its release).
pub fn type_text(text: &str, mut key: impl FnMut(char) -> DResult<()>) -> DResult<()> {
    for (sent, c) in text.chars().enumerate() {
        checkpoint(sent > 0)?;
        key(c)?;
    }
    Ok(())
}

/// One event of a drag.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Drag {
    Press,
    Move,
    Release,
}

/// Presses at `from`, moves along `path` and releases at `to`. `post` sends one event and paces
/// it. Once the button is down it comes up again whatever ends the drag: at `to`, or where the
/// pointer was.
pub fn drag(
    from: Point,
    path: &[Point],
    to: Point,
    mut post: impl FnMut(Drag, Point) -> DResult<()>,
) -> DResult<()> {
    checkpoint(false)?;
    post(Drag::Press, from)?;
    let mut at = from;
    let moved = path.iter().try_for_each(|p| {
        checkpoint(true)?;
        at = *p;
        post(Drag::Move, *p)
    });
    let released = post(Drag::Release, if moved.is_ok() { to } else { at });
    moved.and(released)
}
