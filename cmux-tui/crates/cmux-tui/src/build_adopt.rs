//! Stubbed legacy build adoption module.

#![allow(dead_code)]

use std::path::Path;

use cmux_agent_pane_policy::build_identity::BuildIdentity;

pub(crate) fn acpmux_for_cli(_build: &BuildIdentity, _home: &Path) {}

pub(crate) fn chief_for_cli(_root: &Path) {}

pub(crate) fn run(_args: &[String]) -> i32 {
    0
}
