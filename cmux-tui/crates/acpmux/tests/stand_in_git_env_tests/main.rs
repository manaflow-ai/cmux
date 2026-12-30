//! Consolidated env-mutating integration tests running under `daemon_env::Process::stand_in().tools(&["git"])`.

#![allow(clippy::duplicate_mod, clippy::needless_borrow)]

#[path = "../support/daemon_env.rs"]
mod daemon_env;

const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in().tools(&["git"]);

pub(crate) mod env_guard;

mod model_races;
mod model_races_peer;
mod probe_home_repo;
