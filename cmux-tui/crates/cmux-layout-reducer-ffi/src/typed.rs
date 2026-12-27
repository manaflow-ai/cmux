//! Typed replies of the sidebar mirror (bead cx-x5jpp): fixed-size C structs
//! plus one interned UTF-8 string table, so the app reads the rows, the
//! acceptance table and a call's status with no JSON decode on its main
//! thread. Each reply lives in the mirror and stays valid until the next
//! typed call on the same mirror (or its free); the caller copies what it
//! keeps.

use cmux_layout_reducer::sidebar_doc::{accept::Acceptance, view::Row};
use serde_json::Value;
use std::collections::BTreeMap;

/// No string: an absent optional field.
pub const NONE: u32 = u32::MAX;

pub const ROW_DIMMED: u8 = 1;
pub const ROW_COLLAPSED: u8 = 2;
pub const ROW_ARCHIVED: u8 = 4;
pub const ACCEPT_BEFORE: u8 = 1;
pub const ACCEPT_INTO: u8 = 2;
pub const ACCEPT_AFTER: u8 = 4;

/// The strings of one reply: string `i` is `bytes[offsets[i]..offsets[i + 1]]`
/// (`offsets` has `count + 1` entries).
#[repr(C)]
pub struct Strings {
    pub bytes: *const u8,
    pub offsets: *const u32,
    pub count: u32,
}

/// One row of `view`; string fields index the reply's table.
#[repr(C)]
pub struct CRow {
    pub key: u32,
    pub kind: u32,
    pub section: u32,
    pub parent: u32,
    pub item: u32,
    pub ref_session: u32,
    pub ref_workspace: u32,
    pub depth: u8,
    pub flags: u8,
    pub reserved: u16,
}

/// `view`'s reply. `ok` is 0 when the request could not be read (no rows).
#[repr(C)]
pub struct CRows {
    pub ok: u8,
    pub rows: *const CRow,
    pub row_count: u32,
    pub strings: Strings,
}

/// One entry of the acceptance table, by row key.
#[repr(C)]
pub struct CAcceptance {
    pub key: u32,
    pub refusal: u32,
    pub flags: u8,
    pub reserved: [u8; 3],
}

/// `drag_begin`'s reply. `ok` is 0 when the request could not be read.
#[repr(C)]
pub struct CAcceptanceTable {
    pub ok: u8,
    pub entries: *const CAcceptance,
    pub count: u32,
    pub strings: Strings,
}

/// The status of `load`, `apply_batch` and `apply_intent`: the fields the
/// JSON reply has (`ok`, `stale`, `refetch`, `refusal` or `error`,
/// `revision`), and for an intent its stamped ops as a JSON array (bytes the
/// app sends on to the daemon, never decodes).
#[repr(C)]
pub struct CReply {
    pub ok: u8,
    pub stale: u8,
    pub refetch: u8,
    pub has_revision: u8,
    pub revision: u64,
    /// UTF-8, not NUL-terminated; null with length 0 for none.
    pub refusal: *const u8,
    pub refusal_len: usize,
    pub ops: *const u8,
    pub ops_len: usize,
}

fn hash_bytes(bytes: &[u8]) -> usize {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for &byte in bytes {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    #[allow(
        clippy::cast_possible_truncation,
        reason = "hash bits are masked to a power-of-two table index"
    )]
    {
        (hash ^ (hash >> 32)) as usize
    }
}

struct Table {
    bytes: Vec<u8>,
    offsets: Vec<u32>,
    /// Open-addressed linear-probing table storing `id + 1` (`0` = empty).
    /// Comparing directly against `bytes[start..end]` avoids allocating a
    /// `String` key per interned entry and lets the table be reused across calls.
    slots: Vec<u32>,
    count: usize,
}

impl Default for Table {
    fn default() -> Self {
        Table { bytes: Vec::new(), offsets: vec![0], slots: Vec::new(), count: 0 }
    }
}

impl Table {
    fn clear(&mut self) {
        self.bytes.clear();
        self.offsets.clear();
        self.offsets.push(0);
        self.slots.fill(0);
        self.count = 0;
    }

    fn entry_bytes(&self, id: usize) -> Option<&[u8]> {
        let start = usize::try_from(*self.offsets.get(id)?).ok()?;
        let end = usize::try_from(*self.offsets.get(id.checked_add(1)?)?).ok()?;
        self.bytes.get(start..end)
    }

    fn grow(&mut self) {
        let new_cap = self.slots.len().saturating_mul(2).max(64);
        let mut slots = vec![0_u32; new_cap];
        let mask = new_cap.saturating_sub(1);
        for id in 0..self.count {
            let Some(raw) = self.entry_bytes(id) else { continue };
            let mut idx = hash_bytes(raw) & mask;
            loop {
                if slots.get(idx).copied().unwrap_or(1) == 0 {
                    if let Some(slot) = slots.get_mut(idx) {
                        *slot = u32::try_from(id).unwrap_or(u32::MAX).saturating_add(1);
                    }
                    break;
                }
                idx = idx.wrapping_add(1) & mask;
            }
        }
        self.slots = slots;
    }

    fn intern(&mut self, text: &str) -> u32 {
        let raw = text.as_bytes();
        if self.slots.is_empty() || self.count.saturating_mul(2) >= self.slots.len() {
            self.grow();
        }
        let mask = self.slots.len().saturating_sub(1);
        let mut idx = hash_bytes(raw) & mask;
        loop {
            let entry = self.slots.get(idx).copied().unwrap_or(0);
            if entry == 0 {
                break;
            }
            let id = entry.saturating_sub(1);
            if self.entry_bytes(id as usize) == Some(raw) {
                return id;
            }
            idx = idx.wrapping_add(1) & mask;
        }
        let id = u32::try_from(self.count).unwrap_or(u32::MAX);
        self.bytes.extend_from_slice(raw);
        self.offsets.push(u32::try_from(self.bytes.len()).unwrap_or(u32::MAX));
        if let Some(slot) = self.slots.get_mut(idx) {
            *slot = id.saturating_add(1);
        }
        self.count = self.count.saturating_add(1);
        id
    }

    fn optional(&mut self, text: Option<&str>) -> u32 {
        text.map_or(NONE, |text| self.intern(text))
    }

    fn c(&self) -> Strings {
        Strings {
            bytes: self.bytes.as_ptr(),
            offsets: self.offsets.as_ptr(),
            count: u32::try_from(self.count).unwrap_or(u32::MAX),
        }
    }
}

/// The buffers behind the mirror's last typed replies.
#[derive(Default)]
pub struct Out {
    rows_table: Table,
    rows: Vec<CRow>,
    rows_reply: Option<CRows>,
    accept_table: Table,
    entries: Vec<CAcceptance>,
    accept_reply: Option<CAcceptanceTable>,
    refusal: String,
    ops: Vec<u8>,
    reply: Option<CReply>,
}

impl Out {
    pub fn rows(&mut self, rows: Option<&[Row]>) -> *const CRows {
        self.rows_table.clear();
        self.rows.clear();
        let slice = rows.unwrap_or_default();
        self.rows.reserve(slice.len());
        for row in slice {
            let reference = row.reference.as_ref();
            self.rows.push(CRow {
                key: self.rows_table.intern(&row.key),
                kind: self.rows_table.intern(&row.kind),
                section: self.rows_table.intern(&row.section),
                parent: self.rows_table.optional(row.parent.as_deref()),
                item: self.rows_table.optional(row.item.as_deref()),
                ref_session: self.rows_table.optional(reference.map(|r| r.session_id.as_str())),
                ref_workspace: self.rows_table.optional(reference.map(|r| r.workspace_id.as_str())),
                depth: row.depth,
                flags: if row.dimmed { ROW_DIMMED } else { 0 }
                    | if row.collapsed { ROW_COLLAPSED } else { 0 }
                    | if row.archived { ROW_ARCHIVED } else { 0 },
                reserved: 0,
            });
        }
        self.rows_reply = Some(CRows {
            ok: u8::from(rows.is_some()),
            rows: self.rows.as_ptr(),
            row_count: u32::try_from(self.rows.len()).unwrap_or(u32::MAX),
            strings: self.rows_table.c(),
        });
        self.rows_reply.as_ref().map_or(std::ptr::null(), std::ptr::from_ref)
    }

    pub fn acceptance(
        &mut self,
        accepted: Option<&BTreeMap<String, Acceptance>>,
    ) -> *const CAcceptanceTable {
        self.accept_table.clear();
        self.entries.clear();
        if let Some(accepted) = accepted {
            self.entries.reserve(accepted.len());
            for (key, acceptance) in accepted {
                self.entries.push(CAcceptance {
                    key: self.accept_table.intern(key),
                    refusal: self.accept_table.optional(acceptance.refusal.as_deref()),
                    flags: if acceptance.before { ACCEPT_BEFORE } else { 0 }
                        | if acceptance.into { ACCEPT_INTO } else { 0 }
                        | if acceptance.after { ACCEPT_AFTER } else { 0 },
                    reserved: [0; 3],
                });
            }
        }
        self.accept_reply = Some(CAcceptanceTable {
            ok: u8::from(accepted.is_some()),
            entries: self.entries.as_ptr(),
            count: u32::try_from(self.entries.len()).unwrap_or(u32::MAX),
            strings: self.accept_table.c(),
        });
        self.accept_reply.as_ref().map_or(std::ptr::null(), std::ptr::from_ref)
    }

    /// The typed status of a JSON reply (the same fields the JSON entries
    /// answer, so both entry kinds agree).
    pub fn reply(&mut self, value: &Value) -> *const CReply {
        let flag = |name: &str| u8::from(value.get(name).and_then(Value::as_bool) == Some(true));
        let rev_val = value.get("revision");
        let revision = rev_val
            .and_then(Value::as_str)
            .and_then(|text| text.parse::<u64>().ok())
            .or_else(|| rev_val.and_then(Value::as_u64));
        self.refusal.clear();
        if let Some(text) = value.get("refusal").and_then(Value::as_str) {
            self.refusal.push_str(text);
        } else if value.get("error").is_some() {
            self.refusal.push_str("error");
        }
        self.ops.clear();
        if let Some(ops) = value.get("ops").filter(|ops| ops.is_array())
            && serde_json::to_writer(&mut self.ops, ops).is_err()
        {
            self.ops.clear();
        }
        let bytes = |data: &[u8]| if data.is_empty() { std::ptr::null() } else { data.as_ptr() };
        self.reply = Some(CReply {
            ok: flag("ok"),
            stale: flag("stale"),
            refetch: flag("refetch"),
            has_revision: u8::from(revision.is_some()),
            revision: revision.unwrap_or_default(),
            refusal: bytes(self.refusal.as_bytes()),
            refusal_len: self.refusal.len(),
            ops: bytes(&self.ops),
            ops_len: self.ops.len(),
        });
        self.reply.as_ref().map_or(std::ptr::null(), std::ptr::from_ref)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn table_interns_deduplicates_grows_and_reuses_buffers_across_clear() {
        let mut table = Table::default();
        let mut ids = Vec::new();
        for i in 0..200_u32 {
            let s = format!("row-{i}");
            let id = table.intern(&s);
            assert_eq!(id, i);
            assert_eq!(table.intern(&s), id);
            ids.push((id, s));
        }
        for (id, s) in &ids {
            assert_eq!(table.entry_bytes(*id as usize), Some(s.as_bytes()));
        }
        let bytes_cap = table.bytes.capacity();
        let slots_cap = table.slots.capacity();
        table.clear();
        assert_eq!(table.count, 0);
        assert_eq!(table.bytes.capacity(), bytes_cap);
        assert_eq!(table.slots.capacity(), slots_cap);
        assert_eq!(table.intern("row-0"), 0);
        assert_eq!(table.intern("row-1"), 1);
        assert_eq!(table.intern("row-0"), 0);
    }
}
