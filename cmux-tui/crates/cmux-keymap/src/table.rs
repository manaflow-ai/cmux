//! The embedded keymap table (`schemas/keymap/key-styles.json`), parsed once.

use crate::{KeyStyle, ListCommand, Stroke};
use serde::Deserialize;
use std::collections::HashMap;
use std::sync::OnceLock;

/// `schemas/keymap/key-styles.json`, the one table the web surfaces import too.
pub const KEY_STYLES_JSON: &str = include_str!("../../../../schemas/keymap/key-styles.json");

const MAC_DIRECT_LEN: usize = 128;

#[derive(Deserialize)]
struct StylesFile {
    commands: Vec<String>,
    styles: HashMap<String, Vec<RowFile>>,
    keys: Vec<KeyFile>,
}

#[derive(Deserialize)]
struct RowFile {
    keys: Vec<String>,
    command: String,
    #[serde(default, rename = "inText")]
    in_text: bool,
}

#[derive(Deserialize)]
struct KeyFile {
    code: String,
    qwerty: String,
    mac: u16,
}

/// One list-layer row: a stroke sequence and the command it gives.
#[derive(Debug, Clone)]
pub(crate) struct Row {
    pub strokes: Vec<Stroke>,
    pub command: ListCommand,
    pub in_text: bool,
    pub first_mods_bit: u16,
}

/// One key style's rows plus precomputed fast-reject masks and `inText` indices.
#[derive(Debug, Default)]
pub(crate) struct StyleTable {
    pub rows: Vec<Row>,
    pub in_text_indices: Vec<usize>,
    pub all_first_mods_mask: u16,
    pub in_text_first_mods_mask: u16,
}

impl StyleTable {
    fn from_rows(rows: Vec<Row>) -> Self {
        let mut in_text_indices = Vec::new();
        let mut all_first_mods_mask = 0u16;
        let mut in_text_first_mods_mask = 0u16;
        for (index, row) in rows.iter().enumerate() {
            all_first_mods_mask |= row.first_mods_bit;
            if row.in_text {
                in_text_indices.push(index);
                in_text_first_mods_mask |= row.first_mods_bit;
            }
        }
        StyleTable { rows, in_text_indices, all_first_mods_mask, in_text_first_mods_mask }
    }
}

#[derive(Debug, Clone)]
pub(crate) struct PhysicalKey {
    pub code: String,
    pub qwerty: String,
    pub mac: u16,
}

#[derive(Debug)]
pub(crate) struct Table {
    pub standard: StyleTable,
    pub vim: StyleTable,
    pub emacs: StyleTable,
    pub keys: Vec<PhysicalKey>,
    mac_to_key: [u16; MAC_DIRECT_LEN],
    has_high_mac: bool,
    code_index: Vec<u16>,
    code_mask: usize,
}

impl Default for Table {
    fn default() -> Self {
        Table {
            standard: StyleTable::default(),
            vim: StyleTable::default(),
            emacs: StyleTable::default(),
            keys: Vec::new(),
            mac_to_key: [u16::MAX; MAC_DIRECT_LEN],
            has_high_mac: false,
            code_index: Vec::new(),
            code_mask: 0,
        }
    }
}

#[inline]
fn hash_code(bytes: &[u8]) -> usize {
    let mut h: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x100000001b3);
    }
    h as usize
}

impl Table {
    fn build(standard: Vec<Row>, vim: Vec<Row>, emacs: Vec<Row>, keys: Vec<PhysicalKey>) -> Self {
        let mut mac_to_key = [u16::MAX; MAC_DIRECT_LEN];
        let mut has_high_mac = false;
        let cap = keys.len().saturating_mul(2).max(16).next_power_of_two();
        let code_mask = cap.saturating_sub(1);
        let mut code_index = vec![u16::MAX; cap];

        for (index, key) in keys.iter().enumerate() {
            let Ok(idx16) = u16::try_from(index) else {
                has_high_mac = true;
                continue;
            };
            if idx16 == u16::MAX {
                has_high_mac = true;
                continue;
            }
            if let Some(slot) = mac_to_key.get_mut(usize::from(key.mac)) {
                if *slot == u16::MAX {
                    *slot = idx16;
                }
            } else {
                has_high_mac = true;
            }
            let start = hash_code(key.code.as_bytes()) & code_mask;
            for step in 0..cap {
                let pos = (start.wrapping_add(step)) & code_mask;
                if let Some(slot) = code_index.get_mut(pos) {
                    if *slot == u16::MAX {
                        *slot = idx16;
                        break;
                    }
                    if let Some(existing) = keys.get(usize::from(*slot))
                        && existing.code == key.code
                    {
                        break;
                    }
                }
            }
        }

        Table {
            standard: StyleTable::from_rows(standard),
            vim: StyleTable::from_rows(vim),
            emacs: StyleTable::from_rows(emacs),
            keys,
            mac_to_key,
            has_high_mac,
            code_index,
            code_mask,
        }
    }

    pub fn style(&self, style: KeyStyle) -> &StyleTable {
        match style {
            KeyStyle::Standard => &self.standard,
            KeyStyle::Vim => &self.vim,
            KeyStyle::Emacs => &self.emacs,
        }
    }

    #[inline]
    pub fn find_by_mac(&self, mac: u16) -> Option<&PhysicalKey> {
        if let Some(&idx) = self.mac_to_key.get(usize::from(mac)) {
            if idx == u16::MAX {
                return None;
            }
            return self.keys.get(usize::from(idx));
        }
        if self.has_high_mac {
            return self.keys.iter().find(|k| k.mac == mac);
        }
        None
    }

    #[inline]
    pub fn find_by_code(&self, code: &str) -> Option<&PhysicalKey> {
        if self.code_index.is_empty() {
            return None;
        }
        let start = hash_code(code.as_bytes()) & self.code_mask;
        for step in 0..self.code_index.len() {
            let pos = (start.wrapping_add(step)) & self.code_mask;
            let &idx = self.code_index.get(pos)?;
            if idx == u16::MAX {
                return None;
            }
            if let Some(key) = self.keys.get(usize::from(idx))
                && key.code == code
            {
                return Some(key);
            }
        }
        None
    }
}

/// Parses the table, naming every row, stroke or command it cannot read.
fn parse() -> Result<Table, Vec<String>> {
    let file: StylesFile =
        serde_json::from_str(KEY_STYLES_JSON).map_err(|e| vec![format!("key-styles.json: {e}")])?;
    let mut problems = Vec::new();
    let ids: Vec<&str> = ListCommand::ALL.iter().map(|c| c.id()).collect();
    if file.commands.iter().map(String::as_str).ne(ids.iter().copied()) {
        problems.push(format!(
            "commands {:?} differ from ListCommand::ALL {ids:?}; keep them in one order",
            file.commands
        ));
    }
    let mut style_rows = |name: &str| -> Vec<Row> {
        let Some(rows) = file.styles.get(name) else {
            problems.push(format!("styles.{name} is missing"));
            return Vec::new();
        };
        let mut out = Vec::new();
        for row in rows {
            let Some(command) = ListCommand::from_id(&row.command) else {
                problems.push(format!("styles.{name}: unknown command {:?}", row.command));
                continue;
            };
            let strokes: Option<Vec<Stroke>> = row.keys.iter().map(|k| Stroke::parse(k)).collect();
            match strokes {
                Some(strokes) if !strokes.is_empty() => {
                    let first_mods_bit =
                        strokes.first().map_or(0u16, |s| 1u16.wrapping_shl(s.mods.bits()));
                    out.push(Row { strokes, command, in_text: row.in_text, first_mods_bit });
                }
                _ => problems.push(format!("styles.{name}: unreadable keys {:?}", row.keys)),
            }
        }
        out
    };
    let standard = style_rows("standard");
    let vim = style_rows("vim");
    let emacs = style_rows("emacs");
    for name in file.styles.keys() {
        if KeyStyle::from_setting_exact(name).is_none() {
            problems.push(format!("styles.{name} is not a KeyStyle"));
        }
    }
    let keys = file
        .keys
        .into_iter()
        .map(|k| PhysicalKey { code: k.code, qwerty: k.qwerty, mac: k.mac })
        .collect();
    let table = Table::build(standard, vim, emacs, keys);
    if problems.is_empty() { Ok(table) } else { Err(problems) }
}

/// The parsed table. An unreadable table (which [`check_table`] and the tests catch) leaves
/// every style empty and no physical keys, so keys pass to the surface instead of panicking.
pub(crate) fn table() -> &'static Table {
    static TABLE: OnceLock<Table> = OnceLock::new();
    TABLE.get_or_init(|| parse().unwrap_or_default())
}

/// Whether the embedded table parses completely: every style, command and stroke. The tests
/// call it; a problem here means the JSON and this crate disagree.
pub fn check_table() -> Result<(), Vec<String>> {
    parse().map(|_| ())
}
