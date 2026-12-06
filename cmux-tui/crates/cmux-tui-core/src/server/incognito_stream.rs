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

    /// Whether the stream is a remote device's.
    pub(in crate::server) fn remote(&self) -> bool {
        self.remote
    }

    fn view(&mut self, mux: &Mux) -> Option<&Hidden> {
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
        self.hidden.as_ref()
    }

    /// Leave out of `item` every row that names a hidden object.
    pub(in crate::server) fn prune(&mut self, mux: &Mux, item: &mut Value) {
        if let Some(hidden) = self.view(mux) {
            hidden.prune_reply(item);
        }
    }

    /// Whether `item` itself names a hidden object (a journal record of an
    /// incognito terminal): the stream skips it, as it skips a record its own
    /// filter does not match.
    pub(in crate::server) fn hides(&mut self, mux: &Mux, item: &Value) -> bool {
        self.view(mux).is_some_and(|hidden| hidden.hides_event(item))
            || (self.remote
                && crate::state::store::any_ephemeral_noted()
                && names_an_ephemeral_workspace(item))
    }

    /// Whether a live workspace is kept from the connection now: a stream
    /// whose items cannot leave it out (a rendered sidebar) ends.
    pub(in crate::server) fn hides_a_workspace(&mut self, mux: &Mux) -> bool {
        self.view(mux);
        self.live
    }
}
