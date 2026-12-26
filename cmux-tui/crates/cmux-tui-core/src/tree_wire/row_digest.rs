//! A `list-workspaces` row's digest (`h`, `list-workspaces-row-digest-v1`), so a client that
//! holds rows can say which (`list-workspaces {have}`, `list-workspaces-have-v1`) and be sent
//! only the rows that differ, whatever the daemon remembers: after a restart its cursor ring is
//! gone, and a phone that held 1,004 rows read all of them again, 651 KB (2026-12-14).
//!
//! A restart also numbers every screen, pane, split and tab again (mux/restore.rs), so every row
//! differs from the one a client holds, though only in those numbers. The digest is in two
//! parts: one of the row with its slot numbers set to 0, one of the slot numbers. A row whose
//! first part is the one the client holds is that row but for its slot numbers, and is answered
//! as those numbers alone ([`slots`], in [`visit_slots`]'s order): about 30 bytes, not the row.
//!
//! The places of the slot numbers are fixed by the capability's name ([`visit_slots`]). A number
//! anywhere else stays in the first part: a field added later that holds a slot number makes
//! its row differ after a restart, and the row is sent whole. So a client that sets exactly
//! these places from the numbers it is sent holds the row the daemon has.

use base64::Engine as _;
use serde_json::Value;
use sha2::Digest as _;

/// The field of a row that carries its digest.
pub(crate) const ROW_DIGEST_FIELD: &str = "h";
/// The characters of a digest: 12 of the row without its slot numbers (72 bits), 8 of the
/// numbers (48 bits). The numbers' part was 4 characters: two numberings of one row would share
/// it once in 16.8 million, and a restart numbers every row again, so once in 16,800 restarts of
/// 1,000 workspaces a client would have kept a row's old numbers. At 8 it is once in 2.8e11.
pub(crate) const ROW_DIGEST_CHARS: usize = 20;
pub(crate) const STABLE_CHARS: usize = 12;

/// Calls `visit` with each place of `row` that holds a slot number, in a fixed order. For each
/// screen: `id`, `active_pane`, `zoomed_pane`, its `layout` (a leaf's `pane`; a split's `split`,
/// then `a`, then `b`; a stack's `panes`, then `expanded`), each of its `columns` (`id`, its
/// `layout`, then each of its `rows`: `id`, `layout`), then each pane: `id`, then each tab's
/// `surface`. A place that is missing or holds no unsigned number is skipped.
pub(crate) fn visit_slots(row: &mut Value, visit: &mut dyn FnMut(&mut Value)) {
    fn number(object: &mut Value, key: &str, visit: &mut dyn FnMut(&mut Value)) {
        if let Some(value) = object.get_mut(key).filter(|value| value.is_u64()) {
            visit(value);
        }
    }
    fn each<'a>(object: &'a mut Value, key: &str) -> impl Iterator<Item = &'a mut Value> {
        object.get_mut(key).and_then(Value::as_array_mut).into_iter().flatten()
    }
    fn layout(node: Option<&mut Value>, visit: &mut dyn FnMut(&mut Value)) {
        let Some(node) = node.filter(|node| node.is_object()) else { return };
        match node.get("type").and_then(Value::as_str) {
            Some("leaf") => number(node, "pane", visit),
            Some("split") => {
                number(node, "split", visit);
                layout(node.get_mut("a"), visit);
                layout(node.get_mut("b"), visit);
            }
            Some("stack") => {
                for pane in each(node, "panes").filter(|pane| pane.is_u64()) {
                    visit(pane);
                }
                number(node, "expanded", visit);
            }
            _ => {}
        }
    }
    for screen in each(row, "screens") {
        number(screen, "id", visit);
        number(screen, "active_pane", visit);
        number(screen, "zoomed_pane", visit);
        layout(screen.get_mut("layout"), visit);
        for column in each(screen, "columns") {
            number(column, "id", visit);
            layout(column.get_mut("layout"), visit);
            for line in each(column, "rows") {
                number(line, "id", visit);
                layout(line.get_mut("layout"), visit);
            }
        }
        for pane in each(screen, "panes") {
            number(pane, "id", visit);
            for tab in each(pane, "tabs") {
                number(tab, "surface", visit);
            }
        }
    }
}

/// The slot numbers of `row`, in [`visit_slots`]'s order.
pub(crate) fn slots(row: &Value) -> Vec<u64> {
    let mut row = row.clone();
    let mut numbers = Vec::new();
    visit_slots(&mut row, &mut |slot| numbers.extend(slot.as_u64()));
    numbers
}

fn characters(bytes: &[u8], characters: usize) -> String {
    let mut text = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes);
    text.truncate(characters);
    text
}

/// `value` as JSON with each object's keys sorted, whatever order the build's maps keep: the
/// same row is the same text in every daemon build.
fn canonical(value: &Value, text: &mut String) {
    match value {
        Value::Array(items) => {
            text.push('[');
            for (index, item) in items.iter().enumerate() {
                if index > 0 {
                    text.push(',');
                }
                canonical(item, text);
            }
            text.push(']');
        }
        Value::Object(fields) => {
            let mut keys = fields.keys().collect::<Vec<_>>();
            keys.sort_unstable();
            text.push('{');
            for (index, key) in keys.into_iter().enumerate() {
                if index > 0 {
                    text.push(',');
                }
                text.push_str(&Value::String(key.clone()).to_string());
                text.push(':');
                canonical(&fields[key], text);
            }
            text.push('}');
        }
        scalar => text.push_str(&scalar.to_string()),
    }
}

/// The digest of `row` as a connection reads it (a row already in its shape), whatever `h` it
/// carries: [`ROW_DIGEST_CHARS`] characters.
pub(crate) fn row_digest(row: &Value) -> String {
    let mut stable = row.clone();
    if let Some(fields) = stable.as_object_mut() {
        fields.remove(ROW_DIGEST_FIELD);
    }
    let mut numbers = Vec::new();
    visit_slots(&mut stable, &mut |slot| {
        numbers.extend(slot.as_u64());
        *slot = Value::from(0u64);
    });
    let numbers = numbers.iter().map(u64::to_string).collect::<Vec<_>>().join(",");
    let mut text = String::new();
    canonical(&stable, &mut text);
    let mut digest = characters(&sha2::Sha256::digest(text.as_bytes()), STABLE_CHARS);
    digest.push_str(&characters(
        &sha2::Sha256::digest(numbers.as_bytes()),
        ROW_DIGEST_CHARS - STABLE_CHARS,
    ));
    digest
}

/// Sets `row`'s `h` to its digest.
pub(crate) fn stamp(row: &mut Value) {
    let digest = row_digest(row);
    if let Some(fields) = row.as_object_mut() {
        fields.insert(ROW_DIGEST_FIELD.to_string(), Value::String(digest));
    }
}

/// How a row a client holds (its digest `held`) compares with the row now (its digest `now`).
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Held {
    /// The same row, whatever its slot numbers: the client is sent the numbers.
    Renumbered,
    /// Another row.
    Changed,
}

/// Never "the same row, numbers and all": the phone addresses a terminal and a pane by their
/// slot numbers (`attach-surface`, `send`, `close-pane`), so a row told "as you hold it" on the
/// strength of a digest of the numbers could leave it a number that is another terminal's now.
/// The numbers are sent for every row held, about 40 bytes a row; the digest's last characters
/// are carried and no longer decide anything.
pub(crate) fn compare(held: &str, now: &str) -> Held {
    if held.len() != ROW_DIGEST_CHARS || now.len() != ROW_DIGEST_CHARS || !held.is_ascii() {
        return Held::Changed;
    }
    match (held.get(..STABLE_CHARS), now.get(..STABLE_CHARS)) {
        (Some(held), Some(now)) if held == now => Held::Renumbered,
        _ => Held::Changed,
    }
}
