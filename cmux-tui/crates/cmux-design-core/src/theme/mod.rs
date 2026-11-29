//! The theme a page and the shell share: the web theme (CmuxNextDesign `WebTheme` and the theme
//! files it reads) and the theme scope and colors.
//!
//! Ops: `theme.NAME`. Each submodule answers the names it owns; [`call`] asks them in turn.

use crate::ops::{OpError, OpResult};
use serde_json::Value;

pub mod web;

type SubCall = fn(&str, &Value) -> OpResult;

const AREAS: &[SubCall] = &[web::call];

/// Runs `theme.NAME`.
pub fn call(name: &str, request: &Value) -> OpResult {
    for area in AREAS {
        match area(name, request) {
            Err(OpError::Unknown) => continue,
            other => return other,
        }
    }
    Err(OpError::Unknown)
}
