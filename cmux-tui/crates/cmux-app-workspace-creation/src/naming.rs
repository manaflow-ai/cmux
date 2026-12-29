//! The daemon's default name for the next workspace (`SidebarMapping.defaultWorkspaceName`, cmux-tui
//! `Mux::default_workspace_name`): the app sends it with the create, so the row's title at the press
//! is the daemon's.

use serde::{Deserialize, Serialize};
use std::collections::HashSet;

/// The prefix of the daemon's default workspace names.
pub const DEFAULT_NAME_PREFIX: &str = "workspace-";

/// The kind of the home workspace, which the numbering leaves out.
pub const HOME_KIND: &str = "home";

/// The number of a default name (`workspace-N`, ASCII digits only, at least one); nil for any other
/// name or a number past `i64`.
pub fn default_name_number(name: &str) -> Option<i64> {
    let digits = name.strip_prefix(DEFAULT_NAME_PREFIX)?;
    if digits.is_empty() {
        return None;
    }
    let mut acc = 0i64;
    for &b in digits.as_bytes() {
        if !b.is_ascii_digit() {
            return None;
        }
        acc = acc.checked_mul(10)?.checked_add(i64::from(b - b'0'))?;
    }
    Some(acc)
}

fn format_default_name(number: i64) -> String {
    let mut digits = [0u8; 20];
    let mut pos = digits.len();
    let mut n = number.unsigned_abs();
    loop {
        pos = pos.saturating_sub(1);
        if let Some(slot) = digits.get_mut(pos) {
            *slot = b'0' + (n % 10) as u8;
        }
        n /= 10;
        if n == 0 {
            break;
        }
    }
    let num_bytes = digits.get(pos..).unwrap_or_default();
    let mut out = String::with_capacity(DEFAULT_NAME_PREFIX.len() + num_bytes.len());
    out.push_str(DEFAULT_NAME_PREFIX);
    if number < 0 {
        out.push('-');
    }
    for &b in num_bytes {
        out.push(b as char);
    }
    out
}

/// Returns `(number, canonical_bit)` where `canonical_bit` is `Some(1..=128)` when `name` is the
/// exact canonical decimal string `workspace-<n>` with no leading zeros.
#[inline]
fn parse_default_name(name: &str) -> Option<(i64, Option<u32>)> {
    let digits = name.strip_prefix(DEFAULT_NAME_PREFIX)?;
    let bytes = digits.as_bytes();
    let first = *bytes.first()?;
    let mut acc = 0i64;
    for &b in bytes {
        if !b.is_ascii_digit() {
            return None;
        }
        acc = acc.checked_mul(10)?.checked_add(i64::from(b - b'0'))?;
    }
    let canonical = if first != b'0' && (1..=128).contains(&acc) { Some(acc as u32) } else { None };
    Some((acc, canonical))
}

fn next_workspace_name_from<'a>(
    existing: impl Iterator<Item = &'a str> + Clone,
    reserved: &[String],
) -> String {
    let mut existing_count = 0usize;
    let mut highest = 0i64;
    let mut canonical_bits = 0u128;
    for name in existing.clone() {
        existing_count += 1;
        if let Some((number, canonical)) = parse_default_name(name) {
            highest = highest.max(number);
            if let Some(n) = canonical {
                canonical_bits |= 1u128 << (n - 1);
            }
        }
    }
    let mut unlisted_count = 0usize;
    if !reserved.is_empty() {
        let mut fallback_set: Option<HashSet<&'a str>> = None;
        for name in reserved {
            let candidate = name.as_str();
            let parsed = parse_default_name(candidate);
            let is_listed = match parsed {
                Some((_, Some(n))) => (canonical_bits & (1u128 << (n - 1))) != 0,
                _ if existing_count <= 8 => existing.clone().any(|listed| listed == candidate),
                _ => {
                    let set = fallback_set.get_or_insert_with(|| {
                        let mut s = HashSet::with_capacity(existing_count);
                        for listed in existing.clone() {
                            s.insert(listed);
                        }
                        s
                    });
                    set.contains(candidate)
                }
            };
            if !is_listed {
                unlisted_count += 1;
                if let Some((number, _)) = parsed {
                    highest = highest.max(number);
                }
            }
        }
    }
    let count = i64::try_from(existing_count.saturating_add(unlisted_count)).unwrap_or(i64::MAX);
    format_default_name(highest.max(count).saturating_add(1))
}

/// The daemon's default for the next workspace: one more than the highest `workspace-N` name and than
/// the count of workspaces. `existing` are the machine's listed names (home left out); `reserved`
/// are names given to creates the daemon has not listed yet, so a key-repeat burst numbers each
/// create once, in press order. A reserved name the machine lists already counts once.
pub fn default_workspace_name(existing: &[String], reserved: &[String]) -> String {
    next_workspace_name_from(existing.iter().map(String::as_str), reserved)
}

/// One listed workspace, as the store has it.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct ListedWorkspace {
    /// Its name.
    pub name: String,
    /// Its kind (`home` is left out of the numbering).
    pub kind: Option<String>,
}

/// `default_workspace_name` for a machine's listed `workspaces` but its home workspace
/// (`SidebarMapping.nextWorkspaceName`).
pub fn next_workspace_name(workspaces: &[ListedWorkspace], reserved: &[String]) -> String {
    let existing = workspaces
        .iter()
        .filter(|workspace| workspace.kind.as_deref() != Some(HOME_KIND))
        .map(|workspace| workspace.name.as_str());
    next_workspace_name_from(existing, reserved)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_name_number_and_canonical_bitset_parity() {
        assert_eq!(default_name_number("workspace-0"), Some(0));
        assert_eq!(default_name_number("workspace-05"), Some(5));
        assert_eq!(default_name_number("workspace-9223372036854775807"), Some(i64::MAX));
        assert_eq!(default_name_number("workspace-9223372036854775808"), None);
        assert_eq!(default_name_number("workspace-"), None);
        assert_eq!(default_name_number("workspace--1"), None);

        // Leading-zero "workspace-05" must not collide with canonical "workspace-5".
        let existing: Vec<String> = (1..=12)
            .map(|i| if i == 5 { "workspace-05".to_owned() } else { format!("workspace-{i}") })
            .collect();
        let reserved = vec![
            "workspace-5".to_owned(),
            "workspace-05".to_owned(),
            "workspace-128".to_owned(),
            "workspace-200".to_owned(),
            "custom-name".to_owned(),
        ];
        assert_eq!(default_workspace_name(&existing, &reserved), "workspace-201");

        // Verify count increments when canonical "workspace-5" is not listed (only "workspace-05" is).
        let existing_small = vec!["workspace-05".to_owned()];
        let reserved_small = vec!["workspace-5".to_owned(), "workspace-05".to_owned()];
        assert_eq!(default_workspace_name(&existing_small, &reserved_small), "workspace-6");

        // When highest < count, count + 1 wins and leading-zero non-collision is preserved.
        let existing_names: Vec<String> = (1..=10).map(|i| format!("proj-{i}")).collect();
        let reserved_names =
            vec!["proj-1".to_owned(), "workspace-1".to_owned(), "proj-11".to_owned()];
        assert_eq!(default_workspace_name(&existing_names, &reserved_names), "workspace-13");
    }
}
