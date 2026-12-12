//! `workspace-create-place-v1`: the place a client carries on its create.
//!
//! A new workspace's place was read from this daemon's own state: its active
//! workspace, which follows the last create or focus of any client and says
//! nothing of the row a window of the app shows. The app's New Workspace was
//! therefore written first into the group of the create before it and moved
//! by a second write to where the pressed row asks (user, 2026-12-09: a new
//! workspace belongs right after the focused row, not blindly at the top of
//! its group), and one made from a loose row after a create in a group stayed
//! in that group.
//!
//! With `place` the create says what its client knows at the press: the
//! workspace its window shows (`current`; absent: none, as on a top page) and
//! the setting the person has (`placement`). The daemon then places the
//! workspace once, where it rests, by the rule of `sidebar_doc_create`, and
//! does not read its own active workspace for that create. A `current` that
//! names no live workspace (closed since the press, or another machine's) is
//! no current row: the setting's top-level place, never a refusal.
//!
//! A create that carries no `place` is placed as before.

use std::cell::RefCell;

use serde::Deserialize;

use crate::user_settings::NewWorkspacePlacement;

/// The capability of a daemon that places a create by its `place`.
pub(crate) const CAPABILITY: &str = "workspace-create-place-v1";

thread_local! {
    static SCOPED: RefCell<Option<CreatePlace>> = const { RefCell::new(None) };
}

/// `create-workspace {place}` and `create-terminal {create_workspace, place}`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
pub(crate) struct CreatePlace {
    /// The workspace the client's window shows, by key or public id; absent:
    /// none.
    #[serde(default)]
    pub(crate) current: Option<String>,
    /// `top`, `after_current` or `bottom`; absent: this daemon's setting.
    #[serde(default)]
    pub(crate) placement: Option<String>,
}

impl CreatePlace {
    /// The carried setting; an error for a value that is not one.
    fn placement(&self) -> anyhow::Result<Option<NewWorkspacePlacement>> {
        match self.placement.as_deref() {
            None => Ok(None),
            Some(value) => match NewWorkspacePlacement::from_wire(value) {
                Some(placement) => Ok(Some(placement)),
                None => anyhow::bail!(
                    "bad request: place.placement must be top, after_current or bottom"
                ),
            },
        }
    }

    /// The place of the create running on this thread, when it carries one.
    pub(crate) fn current() -> Option<Self> {
        SCOPED.with(|cell| cell.borrow().clone())
    }
}

/// Runs `body` with `place` for the workspaces it creates on this thread;
/// with none, as it is. A `placement` that is no setting is refused before
/// `body` runs.
pub(crate) fn scoped<T>(
    place: Option<CreatePlace>,
    body: impl FnOnce() -> anyhow::Result<T>,
) -> anyhow::Result<T> {
    let Some(place) = place else { return body() };
    let placement = place.placement()?;
    let _restore = Restore(SCOPED.with(|cell| cell.replace(Some(place))));
    match placement {
        Some(placement) => placement.scoped(body),
        None => body(),
    }
}

/// Puts back the place that was scoped before.
struct Restore(Option<CreatePlace>);

impl Drop for Restore {
    fn drop(&mut self) {
        SCOPED.with(|cell| *cell.borrow_mut() = self.0.take());
    }
}
