//! Translations of the catalog's text, by string table and key, in every language the app
//! ships. The data is `strings.json` in this crate (table, then key, then language): edit
//! it there. A language a string lacks shows the English.

use crate::Text;

/// The app's languages, English first. [`lookup`] takes an index into this list.
pub const LOCALES: &[&str] = &[
    "en", "ja", "ar", "bs", "da", "de", "es", "fr", "it", "km", "ko", "nb", "pl", "pt-BR", "ru",
    "th", "tr", "uk", "vi", "zh-Hans", "zh-Hant",
];

// `STRING_ROWS` and `OFFSETS`, written by build.rs: one row per (table, key), sorted by table and key,
// of `LOCALES.len() + 2` offsets into `BLOB` (table, key, a value per language; each string ends where
// the next starts). Offsets, not `&str`s: a table of references costs dyld a rebase per pointer at launch.
include!(concat!(env!("OUT_DIR"), "/strings.rs"));
static BLOB: &str = include_str!(concat!(env!("OUT_DIR"), "/strings_blob.txt"));

const ROW_WIDTH: usize = LOCALES.len() + 2;

/// The `slot`th string of `row` (0 the table, 1 the key, then a language each).
fn cell(row: usize, slot: usize) -> &'static str {
    let at = row * ROW_WIDTH + slot;
    match (OFFSETS.get(at), OFFSETS.get(at + 1)) {
        (Some(&start), Some(&end)) => BLOB.get(start as usize..end as usize).unwrap_or(""),
        _ => "",
    }
}

/// The index of `locale` in [`LOCALES`]: an exact match (`pt-BR`, `zh-Hant`), else its
/// language (`ja-JP` -> `ja`, `zh-Hans-CN` -> `zh-Hans`), else English.
pub fn locale_index(locale: &str) -> usize {
    let normalized = locale.replace('_', "-");
    let mut parts: Vec<&str> = normalized.split('-').collect();
    while !parts.is_empty() {
        let prefix = parts.join("-");
        if let Some(index) = LOCALES.iter().position(|known| known.eq_ignore_ascii_case(&prefix)) {
            return index;
        }
        parts.pop();
    }
    0
}

/// The translation of `table`/`key` in the language at `index`, if the table has one.
pub fn lookup(table: &str, key: &str, index: usize) -> Option<&'static str> {
    if index >= LOCALES.len() {
        return None;
    }
    let (mut low, mut high) = (0, STRING_ROWS);
    while low < high {
        let mid = low + (high - low) / 2;
        match (cell(mid, 0), cell(mid, 1)).cmp(&(table, key)) {
            std::cmp::Ordering::Less => low = mid + 1,
            std::cmp::Ordering::Greater => high = mid,
            std::cmp::Ordering::Equal => {
                let value = cell(mid, 2 + index);
                return (!value.is_empty()).then_some(value);
            }
        }
    }
    None
}

/// `text` in the language at `index`, falling back to English, with its argument filled in.
pub fn resolve(text: &Text, index: usize) -> String {
    let format = if text.key.is_empty() || index == 0 {
        text.en
    } else {
        lookup(text.table, text.key, index).unwrap_or(text.en)
    };
    let value = match text.arg {
        Some(arg) => fill(format, arg),
        None => format.to_owned(),
    };
    match text.strip {
        Some((table, key, en)) => {
            let prefix = if index == 0 { en } else { lookup(table, key, index).unwrap_or(en) };
            value.replace(prefix, "")
        }
        None => value,
    }
}

/// Puts `arg` where `format` has its one `%@`, `%lld`, `%d` or positional `%1$@`.
fn fill(format: &str, arg: &str) -> String {
    for placeholder in ["%1$@", "%1$lld", "%@", "%lld", "%d"] {
        if let Some((before, after)) = format.split_once(placeholder) {
            return format!("{before}{arg}{after}");
        }
    }
    format.to_owned()
}

/// Every string, as (table, key, its value in each of [`LOCALES`]).
pub fn entries() -> impl Iterator<Item = (&'static str, &'static str, Vec<&'static str>)> {
    (0..STRING_ROWS).map(|row| {
        (cell(row, 0), cell(row, 1), (0..LOCALES.len()).map(|i| cell(row, 2 + i)).collect())
    })
}
