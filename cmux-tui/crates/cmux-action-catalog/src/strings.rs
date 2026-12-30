//! Translations of the catalog's text, by string table and key, in every language the app
//! ships. The data is `strings.json` in this crate (table, then key, then language): edit
//! it there. A language a string lacks shows the English.

use std::sync::OnceLock;

use crate::Text;

/// The app's languages, English first. [`lookup`] takes an index into this list.
pub const LOCALES: &[&str] = &[
    "en", "ja", "ar", "bs", "da", "de", "es", "fr", "it", "km", "ko", "nb", "pl", "pt-BR", "ru",
    "th", "tr", "uk", "vi", "zh-Hans", "zh-Hant",
];

const LOCALE_COUNT: usize = LOCALES.len();

// `ROW_COUNT`, `KEYS_ZST`, and `LOCALE_ZST`: per-locale zstd-19 blobs written by build.rs.
include!(concat!(env!("OUT_DIR"), "/strings.rs"));

fn inflate_utf8(packed: &[u8], raw_len: usize) -> &'static str {
    let text = zstd::bulk::decompress(packed, raw_len)
        .ok()
        .and_then(|bytes| String::from_utf8(bytes).ok())
        .unwrap_or_default();
    Box::leak(text.into_boxed_str())
}

type KeyPair = (&'static str, &'static str);
type EntryRow = (&'static str, &'static str, [&'static str; LOCALE_COUNT]);

fn key_index() -> &'static [KeyPair] {
    static KEYS: OnceLock<Box<[KeyPair]>> = OnceLock::new();
    KEYS.get_or_init(|| {
        if ROW_COUNT == 0 {
            return Box::new([]);
        }
        let raw = inflate_utf8(KEYS_ZST.0, KEYS_ZST.1);
        let mut rows = Vec::with_capacity(ROW_COUNT);
        let mut parts = raw.split('\0');
        while let (Some(table), Some(key)) = (parts.next(), parts.next()) {
            rows.push((table, key));
        }
        rows.into_boxed_slice()
    })
}

fn locale_values(index: usize) -> Option<&'static [&'static str]> {
    static LOCALES_DATA: [OnceLock<Box<[&'static str]>>; LOCALE_COUNT] =
        [const { OnceLock::new() }; LOCALE_COUNT];
    let cell = LOCALES_DATA.get(index)?;
    let &(packed, raw_len) = LOCALE_ZST.get(index)?;
    Some(cell.get_or_init(|| {
        if ROW_COUNT == 0 {
            return Box::new([]);
        }
        let raw = inflate_utf8(packed, raw_len);
        raw.split('\0').collect::<Vec<_>>().into_boxed_slice()
    }))
}

/// The index of `locale` in [`LOCALES`]: an exact match (`pt-BR`, `zh-Hant`), else its
/// language (`ja-JP` -> `ja`, `zh-Hans-CN` -> `zh-Hans`), else English.
pub fn locale_index(locale: &str) -> usize {
    if locale.is_empty() {
        return 0;
    }
    let normalized;
    let mut prefix: &str = if locale.as_bytes().contains(&b'_') {
        normalized = locale.replace('_', "-");
        normalized.as_str()
    } else {
        locale
    };
    loop {
        if let Some(index) = LOCALES.iter().position(|known| known.eq_ignore_ascii_case(prefix)) {
            return index;
        }
        match prefix.rfind('-') {
            Some(pos) => prefix = prefix.get(..pos).unwrap_or(""),
            None => return 0,
        }
    }
}

/// The translation of `table`/`key` in the language at `index`, if the table has one.
pub fn lookup(table: &str, key: &str, index: usize) -> Option<&'static str> {
    let found = key_index().binary_search_by(|(t, k)| (*t, *k).cmp(&(table, key))).ok()?;
    let value = *locale_values(index)?.get(found)?;
    (!value.is_empty()).then_some(value)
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
            if value.contains(prefix) { value.replace(prefix, "") } else { value }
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
pub fn entries() -> impl Iterator<Item = (&'static str, &'static str, &'static [&'static str])> {
    static ALL: OnceLock<Box<[EntryRow]>> = OnceLock::new();
    let rows = ALL.get_or_init(|| {
        let keys = key_index();
        let cols: [&'static [&'static str]; LOCALE_COUNT] =
            std::array::from_fn(|idx| locale_values(idx).unwrap_or(&[]));
        keys.iter()
            .enumerate()
            .map(|(row_idx, &(table, key))| {
                let values = std::array::from_fn(|loc| {
                    cols.get(loc).and_then(|col| col.get(row_idx)).copied().unwrap_or("")
                });
                (table, key, values)
            })
            .collect::<Vec<_>>()
            .into_boxed_slice()
    });
    rows.iter().map(|(table, key, values)| (*table, *key, values.as_slice()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn packed_strings_match_lookup_across_all_locales() {
        let mut count = 0usize;
        let mut prev: Option<(&str, &str)> = None;
        for (table, key, values) in entries() {
            assert_eq!(values.len(), LOCALES.len());
            if let Some(prev_key) = prev {
                assert!(prev_key < (table, key), "keys must stay sorted");
            }
            prev = Some((table, key));
            for (loc_idx, &expected) in values.iter().enumerate() {
                let want = (!expected.is_empty()).then_some(expected);
                assert_eq!(lookup(table, key, loc_idx), want, "{table}/{key} locale {loc_idx}");
            }
            count += 1;
        }
        assert!(count > 2_000, "expected >2000 packed catalog strings, got {count}");
        assert_eq!(lookup("ActionCatalog", "__missing__", 0), None);
        assert_eq!(lookup("ActionCatalog", "action.agentPane.switchModel", LOCALES.len()), None);
    }
}
