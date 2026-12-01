//! Stubbed Auto placement (acpmux/cloud placement removed; defaults to local).

#![allow(dead_code)]

use super::super::GlobalArgs;
use super::{Route, Start};

pub(super) const AUTO: &str = "auto";

pub(super) fn applies(_start: &Start) -> bool {
    false
}

pub(super) fn route(_global: &GlobalArgs, _start: &Start) -> Route {
    Route::Here
}
