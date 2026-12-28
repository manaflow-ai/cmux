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
    use cmux_layout_reducer::sidebar_doc::model::WorkspaceRef;
    use serde_json::json;

    fn read_string(strings: &Strings, id: u32) -> Result<&str, &'static str> {
        let count = usize::try_from(strings.count).map_err(|_| "count")?;
        let idx = usize::try_from(id).map_err(|_| "id")?;
        if idx >= count {
            return Err("id out of bounds");
        }
        // SAFETY: `offsets` has `count + 1` initialized entries owned by `Out`.
        let offsets = unsafe { std::slice::from_raw_parts(strings.offsets, count + 1) };
        let start = usize::try_from(*offsets.get(idx).ok_or("start")?).map_err(|_| "start")?;
        let end = usize::try_from(*offsets.get(idx + 1).ok_or("end")?).map_err(|_| "end")?;
        let total = usize::try_from(*offsets.get(count).ok_or("total")?).map_err(|_| "total")?;
        // SAFETY: `bytes` has `total` initialized UTF-8 bytes owned by `Out`.
        let bytes = unsafe { std::slice::from_raw_parts(strings.bytes, total) };
        let slice = bytes.get(start..end).ok_or("slice")?;
        std::str::from_utf8(slice).map_err(|_| "utf8")
    }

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

    #[test]
    fn out_reuses_buffers_across_populated_shrunk_and_empty_calls() -> Result<(), &'static str> {
        let mut out = Out::default();

        // 1. Out::rows: 2 rows -> 1 different row -> None (failed/empty)
        let first_rows = vec![
            Row {
                key: "k1".into(),
                kind: "folder".into(),
                section: "pinned".into(),
                parent: None,
                item: Some("i1".into()),
                reference: Some(WorkspaceRef::new("s1", "w1")),
                depth: 0,
                dimmed: true,
                collapsed: true,
                archived: false,
            },
            Row {
                key: "k2".into(),
                kind: "workspace".into(),
                section: "pinned".into(),
                parent: Some("k1".into()),
                item: Some("i2".into()),
                reference: None,
                depth: 1,
                dimmed: false,
                collapsed: false,
                archived: true,
            },
        ];
        // SAFETY: pointer returned by `out.rows` is valid until the next `out.rows` call.
        let r1 = unsafe { &*out.rows(Some(&first_rows)) };
        assert_eq!(r1.ok, 1);
        assert_eq!(r1.row_count, 2);
        // SAFETY: `r1.rows` points to `r1.row_count` initialized entries.
        let s1 = unsafe { std::slice::from_raw_parts(r1.rows, 2) };
        let row0 = s1.first().ok_or("row0")?;
        let row1 = s1.get(1).ok_or("row1")?;
        assert_eq!(read_string(&r1.strings, row0.key)?, "k1");
        assert_eq!(read_string(&r1.strings, row0.ref_session)?, "s1");
        assert_eq!(read_string(&r1.strings, row1.parent)?, "k1");
        assert_eq!(row1.ref_session, NONE);
        assert_eq!(row0.flags, ROW_DIMMED | ROW_COLLAPSED);
        assert_eq!(row1.flags, ROW_ARCHIVED);

        let second_rows = vec![Row {
            key: "other".into(),
            kind: "workspace".into(),
            section: "active".into(),
            parent: None,
            item: None,
            reference: None,
            depth: 0,
            dimmed: false,
            collapsed: false,
            archived: false,
        }];
        // SAFETY: valid until next `out.rows` call.
        let r2 = unsafe { &*out.rows(Some(&second_rows)) };
        assert_eq!(r2.ok, 1);
        assert_eq!(r2.row_count, 1);
        assert_eq!(r2.strings.count, 3);
        // SAFETY: `r2.rows` has 1 initialized entry.
        let s2 = unsafe { std::slice::from_raw_parts(r2.rows, 1) };
        let only = s2.first().ok_or("only")?;
        assert_eq!(read_string(&r2.strings, only.key)?, "other");
        assert_eq!(only.parent, NONE);
        assert_eq!(only.item, NONE);

        // SAFETY: valid until next `out.rows` call.
        let r3 = unsafe { &*out.rows(None) };
        assert_eq!(r3.ok, 0);
        assert_eq!(r3.row_count, 0);
        assert_eq!(r3.strings.count, 0);

        // 2. Out::acceptance: 2 entries -> 1 entry -> None
        let mut acc1 = BTreeMap::new();
        acc1.insert(
            "a1".into(),
            Acceptance { before: true, into: false, after: true, refusal: Some("locked".into()) },
        );
        acc1.insert(
            "a2".into(),
            Acceptance { before: false, into: true, after: false, refusal: None },
        );
        // SAFETY: valid until next `out.acceptance` call.
        let a1 = unsafe { &*out.acceptance(Some(&acc1)) };
        assert_eq!(a1.ok, 1);
        assert_eq!(a1.count, 2);
        // SAFETY: `a1.entries` has 2 entries.
        let ae1 = unsafe { std::slice::from_raw_parts(a1.entries, 2) };
        let first_acc = ae1.first().ok_or("ae0")?;
        let second_acc = ae1.get(1).ok_or("ae1")?;
        assert_eq!(read_string(&a1.strings, first_acc.key)?, "a1");
        assert_eq!(read_string(&a1.strings, first_acc.refusal)?, "locked");
        assert_eq!(second_acc.refusal, NONE);

        let mut acc2 = BTreeMap::new();
        acc2.insert(
            "b1".into(),
            Acceptance { before: true, into: true, after: true, refusal: None },
        );
        // SAFETY: valid until next `out.acceptance` call.
        let a2 = unsafe { &*out.acceptance(Some(&acc2)) };
        assert_eq!(a2.ok, 1);
        assert_eq!(a2.count, 1);
        assert_eq!(a2.strings.count, 1);
        // SAFETY: `a2.entries` has 1 entry.
        let ae2 = unsafe { std::slice::from_raw_parts(a2.entries, 1) };
        assert_eq!(read_string(&a2.strings, ae2.first().ok_or("b1")?.key)?, "b1");

        // SAFETY: valid until next `out.acceptance` call.
        let a3 = unsafe { &*out.acceptance(None) };
        assert_eq!(a3.ok, 0);
        assert_eq!(a3.count, 0);
        assert_eq!(a3.strings.count, 0);

        // 3. Out::reply: populated refusal + ops -> error fallback -> clean reply with neither
        let rep1_val = json!({
            "ok": false,
            "stale": true,
            "refetch": true,
            "revision": "42",
            "refusal": "stale_revision",
            "ops": [{"op": "move", "id": "w1"}]
        });
        // SAFETY: valid until next `out.reply` call.
        let rep1 = unsafe { &*out.reply(&rep1_val) };
        assert_eq!(
            (rep1.ok, rep1.stale, rep1.refetch, rep1.has_revision, rep1.revision),
            (0, 1, 1, 1, 42)
        );
        assert!(!rep1.refusal.is_null());
        // SAFETY: `rep1.refusal` points to `rep1.refusal_len` UTF-8 bytes.
        assert_eq!(
            unsafe { std::slice::from_raw_parts(rep1.refusal, rep1.refusal_len) },
            b"stale_revision"
        );
        assert!(!rep1.ops.is_null());
        // SAFETY: `rep1.ops` points to `rep1.ops_len` bytes.
        assert_eq!(
            unsafe { std::slice::from_raw_parts(rep1.ops, rep1.ops_len) },
            br#"[{"id":"w1","op":"move"}]"#
        );

        let rep2_val = json!({ "error": "boom" });
        // SAFETY: valid until next `out.reply` call.
        let rep2 = unsafe { &*out.reply(&rep2_val) };
        assert_eq!((rep2.ok, rep2.has_revision, rep2.revision), (0, 0, 0));
        // SAFETY: `rep2.refusal` points to `rep2.refusal_len` bytes.
        assert_eq!(unsafe { std::slice::from_raw_parts(rep2.refusal, rep2.refusal_len) }, b"error");
        assert!(rep2.ops.is_null());
        assert_eq!(rep2.ops_len, 0);

        let rep3_val = json!({ "ok": true });
        // SAFETY: valid until next `out.reply` call.
        let rep3 = unsafe { &*out.reply(&rep3_val) };
        assert_eq!(
            (rep3.ok, rep3.stale, rep3.refetch, rep3.has_revision, rep3.revision),
            (1, 0, 0, 0, 0)
        );
        assert!(rep3.refusal.is_null());
        assert_eq!(rep3.refusal_len, 0);
        assert!(rep3.ops.is_null());
        assert_eq!(rep3.ops_len, 0);
        Ok(())
    }
}
