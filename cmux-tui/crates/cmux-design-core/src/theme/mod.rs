//! The theme a page and the shell share: the web theme (CmuxNextDesign `WebTheme` and the theme
//! files it reads), the scope tree, the store and the appearance cascade ([`scope`]), and the
//! colours and looks drawn from a theme ([`colors`]).
//!
//! Ops: `theme.NAME`. Each submodule answers the names it owns; [`call`] asks them in turn.

pub mod colors;
pub mod scope;
pub mod web;

use crate::ops::{OpError, OpResult};
use serde_json::Value;

type SubCall = fn(&str, &Value) -> OpResult;

const AREAS: &[SubCall] = &[web::call, scope::call, colors::call];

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
