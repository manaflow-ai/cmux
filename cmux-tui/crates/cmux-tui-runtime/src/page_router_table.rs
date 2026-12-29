//! The page router table (`spec/page-router.json`, RFD 0278): which v2
//! operations each cmux app page may call, with what confirmation, and
//! which routed namespaces go to a store rather than the catalog.
//!
//! Embedded at build time so the daemon, the CLI and the app read one
//! table with no file on disk to miss or go stale.

use std::collections::HashMap;
use std::sync::OnceLock;

use serde::Deserialize;
use serde_json::{Value, json};

static PAGE_ROUTER_JSON: cmux_embed::PackedStr =
    cmux_embed::packed_str!(include_str!("../../../spec/page-router.json"));

/// Advertised by `identify`: page ids on connections, the per-page allow
/// list, and the routed v2 namespaces.
pub const PAGE_ROUTER_CAPABILITY: &str = "page-router-v1";

/// Advertised by `identify`: a page relay's `client-hello` reply carries
/// `page_events`, and a page relay whose page names events may `subscribe`
/// and hears only those events.
pub const PAGE_EVENTS_CAPABILITY: &str = "page-events-v1";

#[derive(Deserialize)]
struct RawTable {
    #[serde(default)]
    pages: HashMap<String, RawPageEntry>,
    #[serde(default)]
    namespaces: HashMap<String, RawNamespaceEntry>,
}

#[derive(Deserialize)]
struct RawPageEntry {
    #[serde(default)]
    read: Vec<String>,
    #[serde(default)]
    gesture: Vec<String>,
    #[serde(default)]
    confirm: Vec<String>,
    #[serde(default)]
    events: Vec<String>,
}

#[derive(Deserialize)]
struct RawNamespaceEntry {
    owner: String,
    #[serde(default)]
    read: Vec<String>,
    #[serde(default)]
    mutation: Vec<String>,
}

/// Fast non-cryptographic 64-bit hash for static compile-time embedded tables
/// (no attacker-controlled insertions; table is built once from `spec/page-router.json`).
#[inline]
fn fast_hash(bytes: &[u8]) -> u64 {
    let mut hash = 0xcbf2_9ce4_8422_2325_u64 ^ (bytes.len() as u64);
    let mut chunks = bytes.chunks_exact(8);
    for chunk in &mut chunks {
        if let &[b0, b1, b2, b3, b4, b5, b6, b7] = chunk {
            let word = u64::from_le_bytes([b0, b1, b2, b3, b4, b5, b6, b7]);
            hash = (hash ^ word).wrapping_mul(0x517c_c1b7_2722_0a95);
        }
    }
    for &byte in chunks.remainder() {
        hash = (hash ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3);
    }
    hash ^ (hash >> 32)
}

/// Compact power-of-2 open-addressed hash table over static `Box<str>` keys.
/// Avoids SipHash overhead on every lookup while keeping O(1) probe counts.
struct StaticSlot<V> {
    hash: u64,
    key: Box<str>,
    value: V,
}

struct StaticStrMap<V> {
    slots: Box<[Option<StaticSlot<V>>]>,
    mask: usize,
}

impl<V> StaticStrMap<V> {
    fn from_pairs(pairs: Vec<(Box<str>, V)>) -> Self {
        if pairs.is_empty() {
            return Self { slots: Box::new([]), mask: 0 };
        }
        let cap = pairs.len().saturating_mul(2).next_power_of_two().max(4);
        let mask = cap.saturating_sub(1);
        let mut slots: Vec<Option<StaticSlot<V>>> = Vec::with_capacity(cap);
        slots.resize_with(cap, || None);
        for (key, value) in pairs {
            let hash = fast_hash(key.as_bytes());
            let mut idx = usize::try_from(hash & (mask as u64)).unwrap_or(0);
            while let Some(slot) = slots.get_mut(idx) {
                if slot.is_none() {
                    *slot = Some(StaticSlot { hash, key, value });
                    break;
                }
                idx = idx.wrapping_add(1) & mask;
            }
        }
        Self { slots: slots.into_boxed_slice(), mask }
    }

    #[inline]
    fn get(&self, key: &str) -> Option<&V> {
        if self.slots.is_empty() {
            return None;
        }
        let hash = fast_hash(key.as_bytes());
        let mut idx = usize::try_from(hash & (self.mask as u64)).unwrap_or(0);
        loop {
            match self.slots.get(idx) {
                Some(Some(slot)) => {
                    if slot.hash == hash && slot.key.as_ref() == key {
                        return Some(&slot.value);
                    }
                    idx = idx.wrapping_add(1) & self.mask;
                }
                _ => return None,
            }
        }
    }
}

struct PageEntry {
    read: Vec<String>,
    gesture: Vec<String>,
    confirm: Vec<String>,
    events: Vec<String>,
    grants: StaticStrMap<PageGrant>,
}

struct NamespaceEntry {
    owner: Box<str>,
    ops: StaticStrMap<bool>,
}

struct IndexedTable {
    pages: StaticStrMap<PageEntry>,
    namespaces: StaticStrMap<NamespaceEntry>,
}

fn table() -> &'static IndexedTable {
    static TABLE: OnceLock<IndexedTable> = OnceLock::new();
    TABLE.get_or_init(|| {
        let raw: RawTable =
            serde_json::from_str(&PAGE_ROUTER_JSON.inflate()).unwrap_or_else(|error| {
                eprintln!("cmux-tui: embedded spec/page-router.json failed to parse: {error}");
                RawTable { pages: HashMap::new(), namespaces: HashMap::new() }
            });
        let mut page_pairs = Vec::with_capacity(raw.pages.len());
        for (page_name, entry) in raw.pages {
            let mut grants_map: HashMap<Box<str>, PageGrant> = HashMap::new();
            // Insert lowest precedence first so read > gesture > confirm matches original order.
            for op in &entry.confirm {
                grants_map.insert(op.as_str().into(), PageGrant::Confirm);
            }
            for op in &entry.gesture {
                grants_map.insert(op.as_str().into(), PageGrant::Gesture);
            }
            for op in &entry.read {
                grants_map.insert(op.as_str().into(), PageGrant::Read);
            }
            let grants = StaticStrMap::from_pairs(grants_map.into_iter().collect());
            page_pairs.push((
                page_name.into_boxed_str(),
                PageEntry {
                    read: entry.read,
                    gesture: entry.gesture,
                    confirm: entry.confirm,
                    events: entry.events,
                    grants,
                },
            ));
        }

        let mut ns_pairs = Vec::with_capacity(raw.namespaces.len());
        for (namespace, entry) in raw.namespaces {
            let mut ops_map: HashMap<Box<str>, bool> = HashMap::new();
            for op in entry.mutation {
                ops_map.insert(op.into_boxed_str(), true);
            }
            for op in entry.read {
                ops_map.insert(op.into_boxed_str(), false);
            }
            let ops = StaticStrMap::from_pairs(ops_map.into_iter().collect());
            ns_pairs.push((
                namespace.into_boxed_str(),
                NamespaceEntry { owner: entry.owner.into_boxed_str(), ops },
            ));
        }

        IndexedTable {
            pages: StaticStrMap::from_pairs(page_pairs),
            namespaces: StaticStrMap::from_pairs(ns_pairs),
        }
    })
}

/// What a page may do with one operation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PageGrant {
    /// The page may call it.
    Read,
    /// The page may call it only with the person's gesture: a host
    /// confirmation for exactly this request (`origin.confirmation.issue`),
    /// which the host mints on one real key or pointer event.
    Gesture,
    /// The page may call it only after the person approved it on a native
    /// sheet: the same confirmation, which the host mints only after the
    /// sheet (never on a click alone).
    Confirm,
    /// Not on the page's list (or the page has no entry).
    None,
}

/// A page id: 1 to 64 characters of `[a-z0-9-]`, starting with a letter.
pub fn valid_page_id(id: &str) -> bool {
    let bytes = id.as_bytes();
    (1..=64).contains(&bytes.len())
        && bytes.first().is_some_and(u8::is_ascii_lowercase)
        && bytes
            .iter()
            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || *byte == b'-')
}

/// The page id of a host's page origin: `cmux-page://cmux.<page>` (the
/// app's pages; the web view sets the Origin, page script cannot change it).
pub fn page_from_origin(origin: &str) -> Option<String> {
    const PREFIX: &[u8] = b"cmux-page://cmux.";
    let bytes = origin.as_bytes();
    let head = bytes.get(..PREFIX.len())?;
    if !head.eq_ignore_ascii_case(PREFIX) {
        return None;
    }
    let tail = bytes.get(PREFIX.len()..)?;
    if !(1..=64).contains(&tail.len()) {
        return None;
    }
    if !tail.first().is_some_and(u8::is_ascii_alphabetic) {
        return None;
    }
    let mut has_upper = false;
    for &b in tail {
        if b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' {
            continue;
        }
        if b.is_ascii_uppercase() {
            has_upper = true;
            continue;
        }
        return None;
    }
    let tail_str = origin.get(PREFIX.len()..)?;
    if !has_upper {
        return Some(tail_str.to_owned());
    }
    Some(tail_str.to_ascii_lowercase())
}

/// Whether `page` is a page of the table (`page-credential {page}`).
pub fn known_page(page: &str) -> bool {
    table().pages.get(page).is_some()
}

/// What `page` may do with `operation` (its wire name).
pub fn grant(page: &str, operation: &str) -> PageGrant {
    let Some(entry) = table().pages.get(page) else { return PageGrant::None };
    entry.grants.get(operation).copied().unwrap_or(PageGrant::None)
}

/// `page`'s entry for the `client-hello` reply: `{read, gesture, confirm}`
/// (all empty for a page with no entry).
pub fn page_operations(page: &str) -> Value {
    match table().pages.get(page) {
        Some(entry) => {
            json!({"read": entry.read, "gesture": entry.gesture, "confirm": entry.confirm})
        }
        None => json!({"read": [], "gesture": [], "confirm": []}),
    }
}

/// The subscribe events a page relay of `page` hears (`page-router-v1`
/// events): empty for a page with no entry or no events, and such a relay
/// gets no event stream.
pub fn page_events(page: &str) -> &'static [String] {
    table().pages.get(page).map_or(&[], |entry| entry.events.as_slice())
}

/// The refusal reason of a grant without the person's confirmation.
pub const fn missing_confirmation_reason(grant: PageGrant) -> Option<&'static str> {
    match grant {
        PageGrant::Read => None,
        PageGrant::Gesture => Some("gesture_required"),
        PageGrant::Confirm => Some("confirmation_required"),
        PageGrant::None => Some("page_not_allowed"),
    }
}

/// A routed v2 operation (not a catalog operation): its namespace's owner.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Routed {
    pub owner: &'static str,
    pub mutation: bool,
}

/// The route of `operation`, when a routed namespace names it.
pub fn routed(operation: &str) -> Option<Routed> {
    let (namespace, _) = operation.split_once('.')?;
    let entry = table().namespaces.get(namespace)?;
    let &mutation = entry.ops.get(operation)?;
    Some(Routed { owner: entry.owner.as_ref(), mutation })
}
