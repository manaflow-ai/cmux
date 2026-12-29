//! Local ids, registry ids and the `options.kinds` rules.

use std::fmt;

use crate::error::BackendError;

/// Longest local id (the `{0,63}` of the pattern plus the first letter).
pub const MAX_LOCAL_ID: usize = 64;

/// Most kinds one implementation declares (`options.kinds.maxItems`).
const MAX_KINDS: usize = 16;

/// Branchless ASCII byte classifier for trailing [`LocalId`] characters (`[a-zA-Z0-9-]`).
#[inline]
const fn is_local_id_rest_byte(b: u8) -> bool {
    ((b | 0x20).wrapping_sub(b'a') < 26) | (b.wrapping_sub(b'0') < 10) | (b == b'-')
}

#[inline]
fn is_valid_local_id(value: &str) -> bool {
    let bytes = value.as_bytes();
    if bytes.len() > MAX_LOCAL_ID {
        return false;
    }
    let Some((&first, rest)) = bytes.split_first() else {
        return false;
    };
    first.is_ascii_lowercase() && rest.iter().fold(true, |ok, &b| ok & is_local_id_rest_byte(b))
}

#[inline]
fn parse_app_parts(value: &str) -> Option<(&str, &str)> {
    let rest = value.strip_prefix("app:")?;
    let (app, kind) = rest.rsplit_once('/')?;
    (!app.is_empty() && is_valid_local_id(kind)).then_some((app, kind))
}

/// A local id (`options.kinds` entry), the interface schema's pattern
/// `^[a-z][a-zA-Z0-9-]{0,63}$`: at most 64 ASCII characters.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct LocalId(String);

impl LocalId {
    pub fn new(value: &str) -> Result<Self, BackendError> {
        if is_valid_local_id(value) {
            Ok(Self(value.to_owned()))
        } else {
            Err(BackendError::invalid(format!("{value:?} is not a local id")))
        }
    }

    #[inline]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for LocalId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// A registry id: `local-pty` (built in) or `app:<app id>/<kind>`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct BackendId(String);

impl BackendId {
    /// The built-in PTY backend.
    pub const LOCAL_PTY: &'static str = "local-pty";

    pub fn app(app: &str, kind: &LocalId) -> Self {
        let kind_str = kind.as_str();
        let cap =
            "app:".len().saturating_add(app.len()).saturating_add(1).saturating_add(kind_str.len());
        let mut out = String::with_capacity(cap);
        out.push_str("app:");
        out.push_str(app);
        out.push('/');
        out.push_str(kind_str);
        Self(out)
    }

    pub fn local_pty() -> Self {
        Self(Self::LOCAL_PTY.to_owned())
    }

    /// The app id and kind of an `app:<app id>/<kind>` id (`None` for a
    /// built-in id). The app id itself contains a `/` (`cmux/cloud`).
    #[inline]
    pub fn app_parts(&self) -> Option<(&str, &str)> {
        parse_app_parts(&self.0)
    }

    /// Parses a registry id; anything that is neither `local-pty` nor a
    /// well-formed app id is `invalid`.
    pub fn parse(value: &str) -> Result<Self, BackendError> {
        if value == Self::LOCAL_PTY || parse_app_parts(value).is_some() {
            Ok(Self(value.to_owned()))
        } else {
            Err(BackendError::invalid(format!("{value:?} is not a terminal backend id")))
        }
    }

    #[inline]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for BackendId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// `options.kinds`: 1 to 16 unique local ids. Anything else is refused.
pub fn check_kinds(kinds: &[LocalId]) -> Result<(), BackendError> {
    for (i, kind) in kinds.iter().enumerate() {
        if kinds.get(..i).is_some_and(|prev| prev.contains(kind)) {
            return Err(BackendError::invalid(format!("kind {kind} is declared twice")));
        }
    }
    if (1..=MAX_KINDS).contains(&kinds.len()) {
        Ok(())
    } else {
        Err(BackendError::invalid("options.kinds needs 1 to 16 kinds"))
    }
}

/// Default deny: `kind` must be one of `kinds`.
#[inline]
pub fn allow_kind(kinds: &[LocalId], kind: &str) -> Result<(), BackendError> {
    if kinds.iter().any(|k| k.as_str() == kind) {
        Ok(())
    } else {
        Err(BackendError::Denied { reason: format!("kind {kind:?} is not served here") })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn local_id_rest_mask_matches_ascii_alnum_or_hyphen_for_all_bytes() {
        for b in 0u8..=255 {
            assert_eq!(
                is_local_id_rest_byte(b),
                b.is_ascii_alphanumeric() || b == b'-',
                "mismatch for byte {b:#04x}"
            );
        }
    }

    #[test]
    fn local_id_validation_bounds_and_characters() {
        assert!(LocalId::new("a").is_ok());
        assert!(LocalId::new("ssh-Container9").is_ok());
        let max_valid = format!("a{}", "z".repeat(MAX_LOCAL_ID - 1));
        assert!(LocalId::new(&max_valid).is_ok());
        let too_long = format!("a{}", "z".repeat(MAX_LOCAL_ID));
        assert!(LocalId::new(&too_long).is_err());

        for bad in ["", "A", "0abc", "-abc", "a_b", "a/b", "a b", "a\u{00e9}"] {
            assert!(LocalId::new(bad).is_err(), "expected invalid: {bad:?}");
        }
    }

    #[test]
    fn backend_id_app_parse_and_parts_parity() {
        let pty = BackendId::parse("local-pty").expect("local-pty");
        assert_eq!(pty, BackendId::local_pty());
        assert_eq!(pty.app_parts(), None);

        let kind = LocalId::new("ssh-1").expect("kind");
        let built = BackendId::app("cmux/cloud", &kind);
        assert_eq!(built.as_str(), "app:cmux/cloud/ssh-1");
        assert_eq!(built.app_parts(), Some(("cmux/cloud", "ssh-1")));
        assert_eq!(BackendId::parse("app:cmux/cloud/ssh-1").expect("parse"), built);

        for bad in ["", "other", "app:", "app:/ssh", "app:cmux/BAD", "app:cmux/"] {
            assert!(BackendId::parse(bad).is_err(), "expected invalid: {bad:?}");
        }
    }

    #[test]
    fn check_kinds_and_allow_kind_rules() {
        assert!(check_kinds(&[]).is_err());
        let one = vec![LocalId::new("ssh").expect("ssh")];
        assert!(check_kinds(&one).is_ok());
        assert!(allow_kind(&one, "ssh").is_ok());
        assert!(matches!(allow_kind(&one, "other"), Err(BackendError::Denied { .. })));

        let dup = vec![LocalId::new("ssh").expect("ssh"), LocalId::new("ssh").expect("ssh")];
        let err = check_kinds(&dup).unwrap_err();
        assert!(err.to_string().contains("declared twice"));

        let sixteen: Vec<LocalId> =
            (0..16).map(|i| LocalId::new(&format!("k{i}")).expect("k")).collect();
        assert!(check_kinds(&sixteen).is_ok());
        let mut seventeen = sixteen;
        seventeen.push(LocalId::new("k16").expect("k16"));
        assert!(check_kinds(&seventeen).is_err());
    }
}
