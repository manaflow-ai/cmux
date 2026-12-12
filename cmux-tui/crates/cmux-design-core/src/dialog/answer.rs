//! A dialog's answer (CmuxNextDesign/Dialog/CmuxDialogAnswer.swift) and the words every dialog
//! shares (CmuxDialogStrings.swift).
//!
//! Stays in Swift: the `String(localized:)` lookups (these are the English defaults).

use super::keys::{Role, Spec};
use super::values::{Value, Values};
use serde::{Deserialize, Serialize};

/// `CmuxDialogAnswer`: the button pressed and every field's value.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Answer {
    pub button: String,
    pub role: Role,
    #[serde(default)]
    pub values: Values,
    /// Nobody pressed a button (the scope closed, the app quit, the owner withdrew it).
    #[serde(default)]
    pub is_dismissal: bool,
}

impl Answer {
    /// `isCancel`.
    pub fn is_cancel(&self) -> bool {
        self.role == Role::Cancel
    }

    /// `text(_:)`: a text field's value; none for a missing or check-box field.
    pub fn text(&self, field: &str) -> Option<&str> {
        match self.values.get(field) {
            Some(Value::Text(text)) => Some(text),
            _ => None,
        }
    }

    /// `isOn(_:)`: a check box's value; false for a missing or text field.
    pub fn is_on(&self, field: &str) -> bool {
        matches!(self.values.get(field), Some(Value::Bool(true)))
    }

    /// `dismissed(_:values:)`: the cancel button, else a synthetic "cancel".
    pub fn dismissed(spec: &Spec, values: Values) -> Self {
        let cancel = spec.cancel_button();
        Self {
            button: cancel.map_or_else(|| "cancel".to_owned(), |b| b.id.clone()),
            role: cancel.map_or(Role::Cancel, |b| b.role),
            values,
            is_dismissal: true,
        }
    }
}

/// `CmuxDialogStrings.ok`.
pub const OK: &str = "OK";
/// `CmuxDialogStrings.cancel`.
pub const CANCEL: &str = "Cancel";
/// `CmuxDialogStrings.keyReturn`.
pub const KEY_RETURN: &str = "Return";
/// `CmuxDialogStrings.keyEscape`.
pub const KEY_ESCAPE: &str = "Escape";

/// `CmuxDialogStrings.keyCommand(_:)`: "Command-D".
pub fn key_command(letter: &str) -> String {
    format!("Command-{letter}")
}

/// `CmuxDialogStrings.from(_:)`: the line naming the web origin that asked.
pub fn from(origin: &str) -> String {
    format!("From {origin}")
}
