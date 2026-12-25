//! Secure text fields (passwords, tokens). They hide what they hold, so an
//! agent that cannot tell its text landed types it again and the secret
//! doubles (slack-app-level-token typed its token twice). Background
//! type_text into one replaces its value instead (set_value: cleared, set
//! once, read back by its length), and the tree shows how much it holds.

use super::{MacDesktop, actions, roles};
use crate::desktop::*;

/// Whether type_text sets this field's value instead of typing into it:
/// background text into a secure field. Text with newlines or tabs still goes
/// as keys (a submit or a move to the next field).
fn is_set(role: &str, subrole: Option<&str>, has_keys: bool, background: bool) -> bool {
    background && !has_keys && roles::is_secure(role, subrole)
}

/// What the tree shows for a secure field: how much it holds, never the text,
/// so an agent can tell a filled password field from an empty one.
pub(super) fn shown(count: Option<f64>) -> String {
    match count {
        Some(n) if n >= 2.0 => format!("{} characters, hidden", n as u64),
        Some(n) if n >= 1.0 => "1 character, hidden".into(),
        _ => String::new(),
    }
}

/// type_text: into a named secure field its value is set once; anything
/// else (or a field set_value refused before writing) is typed as before.
pub(super) fn type_text(
    d: &MacDesktop,
    window_id: &str,
    element_id: Option<&str>,
    text: &str,
    delivery: Delivery,
) -> DResult<ActionOutcome> {
    match type_once(d, window_id, element_id, text, delivery)? {
        Some(out) => Ok(out),
        None => actions::type_text(d, window_id, element_id, text, delivery),
    }
}

fn type_once(
    d: &MacDesktop,
    window_id: &str,
    element_id: Option<&str>,
    text: &str,
    delivery: Delivery,
) -> DResult<Option<ActionOutcome>> {
    let Some(id) = element_id else { return Ok(None) };
    let el = d.element(&d.target(window_id)?, id)?;
    let role = el.string("AXRole").unwrap_or_default();
    let has_keys = text.contains(['\n', '\r', '\t']);
    let background = delivery == Delivery::Background;
    if !is_set(&role, el.string("AXSubrole").as_deref(), has_keys, background) {
        return Ok(None);
    }
    match actions::set_value(d, window_id, id, text) {
        Ok(out) => Ok(Some(out)),
        Err(DesktopError::Unsupported(_)) => Ok(None),
        Err(e) => Err(e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// slack-app-level-token: the password field showed an empty value after
    /// it was typed into, the agent typed it again and the token doubled.
    #[test]
    fn a_secure_field_shows_its_length_never_its_text() {
        assert_eq!(shown(None), "");
        assert_eq!(shown(Some(0.0)), "");
        assert_eq!(shown(Some(1.0)), "1 character, hidden");
        assert_eq!(shown(Some(24.0)), "24 characters, hidden");
    }

    /// Background text into a secure field replaces its value, so typing it
    /// twice leaves it once; keys (a newline submits) and other fields type
    /// as before.
    #[test]
    fn a_secure_field_is_set_not_appended() {
        assert!(is_set("AXTextField", Some("AXSecureTextField"), false, true));
        assert!(is_set("AXSecureTextField", None, false, true));
        assert!(!is_set("AXTextField", Some("AXSecureTextField"), true, true));
        assert!(!is_set("AXTextField", Some("AXSecureTextField"), false, false));
        assert!(!is_set("AXTextField", None, false, true));
    }
}
