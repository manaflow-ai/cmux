//! The pure reducer of the local feed owner.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use crate::model::{
    FeedError, Item, ItemState, ListFilter, MAX_ALIASES, MAX_ITEMS, Notice, RETENTION_MS,
};

/// Every item the local owner holds, oldest first.
///
/// The daemon applies each op to a copy and installs the copy after its
/// commit, so a copy must cost the same with 1 item or [`MAX_ITEMS`]: items
/// are shared, and an op copies only the items it changes
/// ([`Arc::make_mut`]). No side index either, which every copy would clone.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Feed {
    items: Vec<Arc<Item>>,
}

/// Rows an op changed: the store writes `upserts` and deletes `removed` in
/// the same transaction as the op's commit.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Changes {
    pub upserts: Vec<Item>,
    pub removed: Vec<String>,
}

impl Changes {
    pub fn is_empty(&self) -> bool {
        self.upserts.is_empty() && self.removed.is_empty()
    }

    fn upsert(&mut self, item: &Item) {
        self.removed.retain(|id| id != &item.id);
        match self.upserts.iter_mut().find(|existing| existing.id == item.id) {
            Some(existing) => *existing = item.clone(),
            None => self.upserts.push(item.clone()),
        }
    }

    fn remove(&mut self, id: &str) {
        self.upserts.retain(|item| item.id != id);
        if !self.removed.iter().any(|removed| removed == id) {
            self.removed.push(id.to_string());
        }
    }

    fn merge(&mut self, other: Changes) {
        for item in &other.upserts {
            self.upsert(item);
        }
        for id in &other.removed {
            self.remove(id);
        }
    }
}

/// What `post` did with a notice.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PostOutcome {
    /// A new item.
    Created(Item),
    /// Folded into the newest unread open item of the same terminal (B7).
    Coalesced(Item),
    /// An item already carries this dedupe key; nothing changed.
    Deduped(Item),
}

impl PostOutcome {
    pub fn item(&self) -> &Item {
        match self {
            PostOutcome::Created(item)
            | PostOutcome::Coalesced(item)
            | PostOutcome::Deduped(item) => item,
        }
    }
}

impl Feed {
    /// A feed from stored items in any order; they are kept oldest first.
    pub fn from_items(mut items: Vec<Item>) -> Self {
        items.sort_by(|a, b| a.created_at_ms.cmp(&b.created_at_ms).then_with(|| a.id.cmp(&b.id)));
        Self { items: items.into_iter().map(Arc::new).collect() }
    }

    /// Every item, oldest first.
    pub fn items(&self) -> impl ExactSizeIterator<Item = &Item> + DoubleEndedIterator + Clone {
        self.items.iter().map(|item| &**item)
    }

    pub fn len(&self) -> usize {
        self.items.len()
    }

    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    pub fn get(&self, id: &str) -> Option<&Item> {
        self.items().find(|item| item.id == id)
    }

    pub fn find_key(&self, key: &str) -> Option<&Item> {
        self.items().find(|item| item.has_key(key))
    }

    /// Items that match `filter`, oldest first.
    pub fn list(&self, filter: &ListFilter) -> Vec<&Item> {
        self.items().filter(|item| filter.matches(item)).collect()
    }

    /// `feed.post` of a notice. Dedupe first (the key of any item, coalesced
    /// keys included), then coalescing (B7): a notice for a terminal whose
    /// newest item is still unread and open updates that item (latest text
    /// wins, count + 1). The caller decides this before its commit and writes
    /// the returned changes in it. Pruning runs in the same op.
    pub fn post(&mut self, notice: Notice) -> Result<(PostOutcome, Changes), FeedError> {
        let at_ms = notice.at_ms;
        let (outcome, mut changes) = self.post_unpruned(notice)?;
        changes.merge(self.prune(at_ms));
        Ok((outcome, changes))
    }

    /// [`Self::post`] without the prune: the store's ledger pass posts old
    /// entries with their own times, and a prune at such a time must not
    /// drop items from the pass's copy while it still matches against it.
    pub fn post_unpruned(&mut self, notice: Notice) -> Result<(PostOutcome, Changes), FeedError> {
        validate_notice(&notice)?;
        let coalesce_terminal =
            notice.coalesce.then_some(notice.context.terminal.as_deref()).flatten();
        let mut id_taken = false;
        let mut last_terminal_index = None;
        for (index, item) in self.items.iter().enumerate() {
            if item.has_key(&notice.dedupe_key) {
                return Ok((PostOutcome::Deduped((**item).clone()), Changes::default()));
            }
            if item.id == notice.id {
                id_taken = true;
            }
            if coalesce_terminal.is_some_and(|t| item.context.terminal.as_deref() == Some(t)) {
                last_terminal_index = Some(index);
            }
        }
        if id_taken {
            return Err(FeedError::Invalid(format!("feed item id {} is taken", notice.id)));
        }
        let mut changes = Changes::default();
        let target = last_terminal_index.filter(|&index| {
            self.items
                .get(index)
                .is_some_and(|item| item.state == ItemState::Open && item.is_unread())
        });
        let outcome = match target.and_then(|index| self.items.get_mut(index)) {
            Some(slot) => {
                let item = Arc::make_mut(slot);
                // A program's own notice (OSC 9/777/7501) for the event its agent's hook just
                // posted is the same event told twice (Claude Code reports both): the hook's
                // text, which names the agent and carries its details, stays.
                let echo = is_terminal_echo(item, &notice);
                if !echo {
                    item.title = notice.title;
                    item.body = notice.body;
                    item.level = notice.level;
                    item.source = notice.source;
                    item.actor = notice.actor;
                    item.context = notice.context;
                    item.count = item.count.saturating_add(1);
                    // An echo leaves the time alone: the window stays measured from the
                    // agent's own notice, so a program's frequent notices cannot hold it open.
                    item.updated_at_ms = notice.at_ms.max(item.updated_at_ms);
                }
                item.aliases.push(notice.dedupe_key);
                if item.aliases.len() > MAX_ALIASES {
                    let excess = item.aliases.len() - MAX_ALIASES;
                    item.aliases.drain(..excess);
                }
                changes.upsert(item);
                PostOutcome::Coalesced(item.clone())
            }
            None => {
                let item = Item {
                    id: notice.id,
                    dedupe_key: notice.dedupe_key,
                    aliases: Vec::new(),
                    title: notice.title,
                    body: notice.body,
                    level: notice.level,
                    source: notice.source,
                    context: notice.context,
                    actor: notice.actor,
                    created_at_ms: notice.at_ms,
                    updated_at_ms: notice.at_ms,
                    read_at_ms: notice.read.then_some(notice.at_ms),
                    state: ItemState::Open,
                    home: None,
                    count: 1,
                };
                changes.upsert(&item);
                let outcome = PostOutcome::Created(item.clone());
                self.items.push(Arc::new(item));
                outcome
            }
        };
        Ok((outcome, changes))
    }

    /// `feed.read` of explicit items, all or nothing: a moved item refuses
    /// with `owner.unreachable` (B5, retryable), a handing-off one with
    /// `feed.moving`. Reading a read item changes nothing.
    pub fn read(&mut self, ids: &[String], at_ms: u64) -> Result<Changes, FeedError> {
        if ids.is_empty() {
            return Ok(Changes::default());
        }
        let mut changes = Changes::default();
        if ids.len() > 8 {
            let by_id: HashMap<&str, &Item> =
                self.items.iter().map(|item| (item.id.as_str(), &**item)).collect();
            for id in ids {
                let item = by_id
                    .get(id.as_str())
                    .copied()
                    .ok_or_else(|| FeedError::NotFound(id.clone()))?;
                refuse_unowned(item)?;
            }
            let wanted: HashSet<&str> = ids.iter().map(String::as_str).collect();
            for shared in &mut self.items {
                if shared.read_at_ms.is_some() || !wanted.contains(shared.id.as_str()) {
                    continue;
                }
                let item = Arc::make_mut(shared);
                item.read_at_ms = Some(at_ms);
                item.updated_at_ms = item.updated_at_ms.max(at_ms);
                changes.upserts.push(item.clone());
            }
            return Ok(changes);
        }
        for id in ids {
            let item = self.get(id).ok_or_else(|| FeedError::NotFound(id.clone()))?;
            refuse_unowned(item)?;
        }
        // Each item is visited once, so its change is pushed without a
        // dedupe scan of the changes so far.
        for shared in &mut self.items {
            if shared.read_at_ms.is_some() || !ids.contains(&shared.id) {
                continue;
            }
            let item = Arc::make_mut(shared);
            item.read_at_ms = Some(at_ms);
            item.updated_at_ms = item.updated_at_ms.max(at_ms);
            changes.upserts.push(item.clone());
        }
        Ok(changes)
    }

    /// Read every unread item of `terminal` that this owner still owns
    /// (`ack-tab-notifications`). Returns the changes and the errors for the
    /// unread items it could not read (moved or handing off).
    pub fn read_terminal(&mut self, terminal: &str, at_ms: u64) -> (Changes, Vec<FeedError>) {
        self.read_where(at_ms, |item| item.context.terminal.as_deref() == Some(terminal))
    }

    /// [`Self::read_terminal`] for any context: read every unread item
    /// `matches` selects that this owner still owns.
    pub fn read_where(
        &mut self,
        at_ms: u64,
        matches: impl Fn(&Item) -> bool,
    ) -> (Changes, Vec<FeedError>) {
        let mut changes = Changes::default();
        let mut refused = Vec::new();
        for shared in &mut self.items {
            if !shared.is_unread() || !matches(shared) {
                continue;
            }
            if let Err(error) = refuse_unowned(shared) {
                refused.push(error);
                continue;
            }
            let item = Arc::make_mut(shared);
            item.read_at_ms = Some(at_ms);
            item.updated_at_ms = item.updated_at_ms.max(at_ms);
            // Each item is visited once: no dedupe scan of the changes.
            changes.upserts.push(item.clone());
        }
        (changes, refused)
    }

    /// Section 5 rule 3a: freeze an open item for the move. Repeating it on
    /// a handing-off item is a no-op; a moved item refuses.
    pub fn handoff_begin(&mut self, id: &str, at_ms: u64) -> Result<(Item, Changes), FeedError> {
        let item = self.item_mut(id)?;
        let mut changes = Changes::default();
        match item.state {
            ItemState::Open => {
                item.state = ItemState::HandingOff;
                item.updated_at_ms = item.updated_at_ms.max(at_ms);
                changes.upsert(item);
            }
            ItemState::HandingOff => {}
            ItemState::Moved => {
                return Err(FeedError::InvalidState {
                    item: id.to_string(),
                    state: item.state,
                    op: "handoff begin",
                });
            }
        }
        Ok((item.clone(), changes))
    }

    /// Section 5 rule 3d: the new owner committed the item. Repeating it
    /// with the same home is a no-op; an open item (never frozen) refuses,
    /// and so does a moved item with another home.
    pub fn handoff_done(
        &mut self,
        id: &str,
        home: &str,
        at_ms: u64,
    ) -> Result<(Item, Changes), FeedError> {
        if home.is_empty() || home.len() > 128 {
            return Err(FeedError::Invalid("home must be 1 to 128 bytes".into()));
        }
        let item = self.item_mut(id)?;
        let mut changes = Changes::default();
        match item.state {
            ItemState::HandingOff => {
                item.state = ItemState::Moved;
                item.home = Some(home.to_string());
                item.updated_at_ms = item.updated_at_ms.max(at_ms);
                changes.upsert(item);
            }
            ItemState::Moved if item.home.as_deref() == Some(home) => {}
            state => {
                return Err(FeedError::InvalidState {
                    item: id.to_string(),
                    state,
                    op: "handoff done",
                });
            }
        }
        Ok((item.clone(), changes))
    }

    /// The handoff abort: the cloud owner answered `feed.adopt.cancel` with
    /// `cancelled: true`, so its tombstone refuses any delayed `feed.adopt`
    /// with key `adopt:<item>` and this owner may take the item back. Never
    /// call it on a timeout or a lost reply (section 5 rule 3e): only that
    /// answer makes the unfreeze single-writer safe. Repeating it on an open
    /// item is a no-op; a moved item refuses (the cloud owns it; the caller
    /// sends handoff done instead, as on `cancelled: false`).
    pub fn handoff_abort(&mut self, id: &str, at_ms: u64) -> Result<(Item, Changes), FeedError> {
        let item = self.item_mut(id)?;
        let mut changes = Changes::default();
        match item.state {
            ItemState::HandingOff => {
                item.state = ItemState::Open;
                item.updated_at_ms = item.updated_at_ms.max(at_ms);
                changes.upsert(item);
            }
            ItemState::Open => {}
            ItemState::Moved => {
                return Err(FeedError::InvalidState {
                    item: id.to_string(),
                    state: item.state,
                    op: "handoff abort",
                });
            }
        }
        Ok((item.clone(), changes))
    }

    /// Drop read and moved items older than [`RETENTION_MS`], then the
    /// oldest items past [`MAX_ITEMS`] (read or moved first, then open).
    /// Items handing off are never dropped: the move must finish.
    pub fn prune(&mut self, now_ms: u64) -> Changes {
        let mut changes = Changes::default();
        let expired = |item: &Item| {
            (item.state == ItemState::Moved || item.read_at_ms.is_some())
                && now_ms.saturating_sub(item.updated_at_ms) >= RETENTION_MS
        };
        // Ids are unique and each leaves once, so removals are pushed with no
        // dedupe scan, and one pass picks the overflow (no remove and rescan
        // per dropped item: a first post after a load past the cap drops
        // many).
        self.items.retain(|item| {
            if expired(item) {
                changes.removed.push(item.id.clone());
                false
            } else {
                true
            }
        });
        let mut excess = self.items.len().saturating_sub(MAX_ITEMS);
        if excess == 0 {
            return changes;
        }
        let mut dropped = vec![false; self.items.len()];
        for settled_first in [true, false] {
            for (item, dropped) in self.items.iter().zip(dropped.iter_mut()) {
                if excess == 0 {
                    break;
                }
                let eligible = item.state != ItemState::HandingOff
                    && (!settled_first
                        || item.state == ItemState::Moved
                        || item.read_at_ms.is_some());
                if eligible && !*dropped {
                    *dropped = true;
                    changes.removed.push(item.id.clone());
                    excess = excess.saturating_sub(1);
                }
            }
        }
        let mut keep = dropped.into_iter().map(|dropped| !dropped);
        self.items.retain(|_| keep.next().unwrap_or(true));
        changes
    }

    fn item_mut(&mut self, id: &str) -> Result<&mut Item, FeedError> {
        self.items
            .iter_mut()
            .find(|item| item.id == id)
            .map(Arc::make_mut)
            .ok_or_else(|| FeedError::NotFound(id.into()))
    }
}

fn refuse_unowned(item: &Item) -> Result<(), FeedError> {
    match item.state {
        ItemState::Open => Ok(()),
        ItemState::HandingOff => Err(FeedError::Moving(item.id.clone())),
        ItemState::Moved => Err(FeedError::OwnerUnreachable {
            item: item.id.clone(),
            home: item.home.clone().unwrap_or_else(|| "cloud".into()),
        }),
    }
}

/// How long after an agent's notice a program's own notice on the same terminal is taken
/// for the same event (the phone's Feed uses the same window, `TerminalFeed.echoWindow`).
pub const ECHO_WINDOW_MS: u64 = 10_000;

/// Whether `notice`, a terminal program's own notice, repeats the agent notice `item` stands
/// for: the same terminal (the caller's coalescing target), within [`ECHO_WINDOW_MS`].
fn is_terminal_echo(item: &Item, notice: &Notice) -> bool {
    item.source == "agent"
        && notice.source == "terminal"
        && notice.at_ms.abs_diff(item.updated_at_ms) <= ECHO_WINDOW_MS
}

fn validate_notice(notice: &Notice) -> Result<(), FeedError> {
    if notice.id.is_empty() || notice.id.len() > 128 {
        return Err(FeedError::Invalid("item id must be 1 to 128 bytes".into()));
    }
    if notice.dedupe_key.is_empty() || notice.dedupe_key.len() > 256 {
        return Err(FeedError::Invalid("dedupe key must be 1 to 256 bytes".into()));
    }
    Ok(())
}

#[cfg(test)]
#[path = "reduce_echo_tests.rs"]
mod echo_tests;
