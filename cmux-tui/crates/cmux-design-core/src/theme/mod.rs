//! Theme rules: the scope tree, the store and the appearance cascade ([`scope`]), and the
//! colours and looks drawn from a theme ([`colors`]).
//!
//! Ops: `theme.NAME`; each sub-area answers its own names and passes the rest on.

pub mod colors;
pub mod scope;

use crate::ops::{OpError, OpResult};
use serde_json::Value;

type SubCall = fn(&str, &Value) -> OpResult;

const AREAS: &[SubCall] = &[scope::call, colors::call];

/// Runs `theme.NAME`.
pub fn call(name: &str, request: &Value) -> OpResult {
    for area in AREAS {
        match area(name, request) {
            Err(OpError::Unknown) => continue,
            done => return done,
        }
    }
    Err(OpError::Unknown)
}
