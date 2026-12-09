//! A `cmux.protocol/2` stream's incognito filter (`incognito_remote.rs`):
//! a stream a remote device opened is judged again at each item.

use serde_json::Value;

use super::{Hidden, hidden, is_remote_device, names_an_ephemeral_workspace};
use crate::Mux;

/// A `cmux.protocol/2` stream's view of what its connection must not hear
/// (`session.events`, `session.journal.subscribe`, `conversation.events`,
/// `sidebar_view.attach`). Before an item it is read again when a workspace or
/// saved group was newly noted incognito (`store::incognito_generation`), or
/// when the tree moved (`Mux::tree_revision`: a workspace came, or got a tab)
/// while a live workspace is hidden. So a stream a remote device opened before
/// a workspace turned incognito never carries that workspace. Ids once hidden
/// stay hidden, as on a subscription ([`super::EventFilter`]).
///
/// The tree revision moves only when a create emits, after its commit, and a
/// stream reads committed rows on its own reader. So while a workspace is
/// hidden, each item also teaches the view the rows its hidden objects hold
/// ([`learn`]): a new pane of a hidden screen, a new tab of a hidden pane, the
/// terminal of that tab, even before the tree moved or after the tab closed.
pub(in crate::server) struct StreamFilter {
    remote: bool,
    /// The noted generation and tree revision of the last read.
    generation: Option<u64>,
    revision: Option<String>,
    hidden: Option<Hidden>,
    /// The last read kept a live workspace from the connection.
    live: bool,
    /// How many times it read the hidden set.
    #[cfg(test)]
    reads: usize,
}

impl StreamFilter {
    /// The filter of a stream `client` opens now; it keeps nothing from a
    /// connection that is not a remote device.
    pub(in crate::server) fn start(mux: &Mux, client: u64) -> Self {
        Self {
            remote: is_remote_device(mux, client),
            generation: None,
            revision: None,
            hidden: None,
            live: false,
            #[cfg(test)]
            reads: 0,
        }
    }

    #[cfg(test)]
    pub(in crate::server) fn reads_for_test(&self) -> usize {
        self.reads
    }

    /// Take the tree's revision now as the one this view was read at, as a stream that read
    /// its view after the tree's last move has.
    #[cfg(test)]
    pub(in crate::server) fn settle_for_test(&mut self, mux: &Mux) {
        self.revision = Some(mux.tree_revision());
    }

    /// Whether the stream is a remote device's.
    pub(in crate::server) fn remote(&self) -> bool {
        self.remote
    }

    /// The view to judge `item` by, read again when needed; while a workspace
    /// is hidden, it first learns what `item` puts inside the hidden objects.
    fn view(&mut self, mux: &Mux, item: &Value) -> Option<&Hidden> {
        if !self.remote {
            return None;
        }
        // Both read before the registry and the tree. A create notes its workspace before it
        // commits: a stream that read its rows sees the generation move, and `hidden` waits on
        // the registry lock until the creator put the workspace in the tree.
        let generation = crate::state::store::incognito_generation();
        if generation == 0 {
            // Nothing was ever incognito in this process (an earlier run's are noted at start).
            return None;
        }
        let noted = self.generation != Some(generation);
        // With no live workspace hidden, only a new note can hide one: a moved tree is not read.
        let revision = (noted || self.live).then(|| mux.tree_revision());
        if noted || (revision.is_some() && self.revision != revision) {
            let now = hidden(mux);
            #[cfg(test)]
            {
                self.reads += 1;
            }
            self.live = now.as_ref().is_some_and(Hidden::hides_a_workspace);
            match &mut self.hidden {
                Some(held) => held.absorb(now),
                None => self.hidden = now,
            }
            self.generation = Some(generation);
            self.revision = revision;
        }
        let hidden = self.hidden.as_mut()?;
        // A fail-closed view (`all`) already hides every row: learning from it would keep a
        // normal workspace's objects hidden once the registry answers again.
        if self.live && !hidden.all {
            learn(hidden, item);
        }
        Some(&*hidden)
    }

    /// Leave out of `item` every row that names a hidden object.
    pub(in crate::server) fn prune(&mut self, mux: &Mux, item: &mut Value) {
        if let Some(hidden) = self.view(mux, item) {
            hidden.prune_reply(item);
        }
    }

    /// Whether `item` itself names a hidden object (a journal record of an
    /// incognito terminal): the stream skips it, as it skips a record its own
    /// filter does not match.
    pub(in crate::server) fn hides(&mut self, mux: &Mux, item: &Value) -> bool {
        self.view(mux, item).is_some_and(|hidden| hidden.hides_event(item))
            || (self.remote
                && crate::state::store::any_ephemeral_noted()
                && names_an_ephemeral_workspace(item))
    }

    /// Whether a live workspace is kept from the connection now: a stream
    /// whose items cannot leave it out (a rendered sidebar) ends.
    pub(in crate::server) fn hides_a_workspace(&mut self, mux: &Mux) -> bool {
        self.view(mux, &Value::Null);
        self.live
    }
}

/// The kinds of row whose own id [`learn`] adds: the objects inside a
/// workspace. A workspace is hidden by its flag, never learned.
const LEARNED_KINDS: [&str; 5] = ["screen", "pane", "surface", "tab", "terminal"];

/// Add to `hidden` the id of every row of `item`, of a [`LEARNED_KINDS`] kind,
/// that names a hidden object (a tab row by its hidden `pane_id`), until none
/// is new: a terminal row that names only that tab's id is then hidden too.
fn learn(hidden: &mut Hidden, item: &Value) {
    loop {
        let mut found = Vec::new();
        collect(hidden, item, &mut found);
        if found.is_empty() {
            return;
        }
        hidden.names.extend(found);
    }
}

fn collect(hidden: &Hidden, value: &Value, found: &mut Vec<String>) {
    match value {
        Value::Object(object) => {
            let learned = ["kind", "resource"]
                .iter()
                .filter_map(|key| object.get(*key).and_then(Value::as_str))
                .any(|kind| LEARNED_KINDS.contains(&kind));
            if learned {
                let new = ["id", "short_id"]
                    .iter()
                    .filter_map(|key| object.get(*key).and_then(Value::as_str))
                    .filter(|id| !hidden.names.contains(*id))
                    .collect::<Vec<_>>();
                if !new.is_empty() && hidden.row_named(object) {
                    found.extend(new.into_iter().map(str::to_string));
                }
            }
            object.values().for_each(|value| collect(hidden, value, found));
        }
        Value::Array(values) => values.iter().for_each(|value| collect(hidden, value, found)),
        _ => {}
    }
}
