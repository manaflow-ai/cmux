//! Live two-way sync of a chat's folder while a Cloud machine holds it (Leo: "all we need obv
//! is storage reliable sync SO MAKE IT RELIABLE AND FAST").
//!
//! The loop says, for each chat, which machine should mirror its folder now ([`wanted`]): the
//! machine the store names as holder, once it has taken the chat in (its assignment acked, so
//! its folder exists and is the snapshot's: the store's `cloud` or `coming_back`), while Auto
//! is on. Anything else wants no sync. The laptop's [`LiveSync`] turns each change of that into a
//! start or a stop; the loop tells it only changes.
//!
//! A chat that comes home stops its sync before its handback import touches the folder: the
//! import waits for [`LiveSync::settled`]. The snapshot it brings already carries what live
//! sync carried both ways, so it overwrites nothing the person wrote.

use std::path::PathBuf;

use cmux_auto_session::holder::Side;
use cmux_auto_session::wire::{Holder, SessionView, State};
use futures::future::BoxFuture;

/// A chat's folder on this laptop, synced with a Cloud machine.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LiveTo {
    /// The machine that holds the chat (its id, `vm_…`).
    pub machine: String,
    /// The team the chat runs in, when it has one.
    pub team: Option<String>,
    /// The chat's folder here.
    pub folder: PathBuf,
}

/// Starts and stops a chat's live sync. Calls for one chat run in the order made.
pub trait LiveSync: Send + Sync {
    /// Chat `chat` is synced with `to` from now on, or with nothing.
    fn set(&self, chat: &str, to: Option<LiveTo>);
    /// Ends once everything asked for `chat` so far is done.
    fn settled(&self, chat: &str) -> BoxFuture<'static, ()>;
}

/// The machine (and team) chat `view` should be synced with now, on this `side`.
pub(super) fn wanted(side: Side, view: Option<&SessionView>) -> Option<(String, Option<String>)> {
    if side != Side::Laptop {
        return None;
    }
    let view = view?;
    match &view.holder {
        // A machine that has not acked (`Resuming`) has not finished making the folder yet.
        Holder::Vm(machine)
            if view.auto && matches!(view.state, State::Cloud | State::ComingBack) =>
        {
            Some((machine.clone(), view.team.clone()))
        }
        _ => None,
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "live_tests.rs"]
mod tests;
