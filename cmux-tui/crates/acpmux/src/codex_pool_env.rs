//! The Codex pool's split of a launch's env (`codex_pool.rs`): what the shared app-server runs
//! with, which with the program and arguments is the pool key, and what goes to each of the
//! chat's threads. Two chats share a server only when their server halves are the same.

use serde_json::json;
use std::collections::{BTreeMap, HashMap, HashSet};

use super::THREAD_ENV;

/// The workspace a chat shows in: where it is, not what its Codex runs (`session_env.rs`,
/// `POOL_KEY_IGNORES`).
const WORKSPACE_ENV: &str = "CMUX_WORKSPACE_ID";

/// Whether `name` is the chat's own whatever [`THREAD_ENV`] lists: the marks a chat's processes
/// are found and ended by (`STARTER_SESSION_MARKS`, as a daemon drops its starter's), and its
/// workspace.
///
/// The daemon's list is made before two of them are set: the agent host adds its
/// `ACPMUX_HOST_NONCE` when it starts the relay, and the workspace comes with the profile's
/// env. Left in the server half they made every chat's key its own, so no two chats shared a
/// server (113 chats, 113 servers), and a shared server would carry the nonce of the chat that
/// started it: ending that chat's leftovers (`agent_host::end_left_behind`, the processes
/// with its nonce) would end the server under every other chat. In the thread half each chat's
/// commands carry that chat's own nonce and workspace, and the server none.
pub fn chats_own(name: &str) -> bool {
    name == WORKSPACE_ENV || crate::starter_session_marks::STARTER_SESSION_MARKS.contains(&name)
}

/// The env names `after` sets that `before` does not, or sets to another value: the per-chat
/// variables of a launch.
pub fn changed_names(
    before: &[(String, Option<String>)],
    after: &[(String, Option<String>)],
) -> Vec<String> {
    let old: HashMap<&str, &Option<String>> = before.iter().map(|(k, v)| (k.as_str(), v)).collect();
    let mut names: Vec<String> = after
        .iter()
        .filter(|(k, v)| v.is_some() && old.get(k.as_str()).is_none_or(|o| *o != v))
        .map(|(k, _)| k.clone())
        .collect();
    names.sort();
    names.dedup();
    names
}

/// The launch's split env: what the server runs with (and its key hashes), and what goes to
/// the chat's threads.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SplitEnv {
    pub server: BTreeMap<String, String>,
    pub thread: BTreeMap<String, String>,
}

/// Split `env` by the [`THREAD_ENV`] list it carries and the names that are always the chat's
/// own ([`chats_own`]).
pub fn split_env(env: impl IntoIterator<Item = (String, String)>) -> SplitEnv {
    let env: BTreeMap<String, String> = env.into_iter().collect();
    let names: HashSet<String> = env
        .get(THREAD_ENV)
        .map(|list| {
            list.split(',').map(str::trim).filter(|n| !n.is_empty()).map(str::to_owned).collect()
        })
        .unwrap_or_default();
    let mut split = SplitEnv { server: BTreeMap::new(), thread: BTreeMap::new() };
    for (k, v) in env {
        if k == THREAD_ENV {
            continue;
        }
        if names.contains(&k) || chats_own(&k) {
            split.thread.insert(k, v);
        } else {
            split.server.insert(k, v);
        }
    }
    split
}

/// The pool's name for a launch: the same user, program, arguments and server env share one.
pub fn key(
    uid: u32,
    program: &str,
    args: &[String],
    server_env: &BTreeMap<String, String>,
) -> String {
    let bytes = serde_json::to_vec(&json!([uid, program, args, server_env])).unwrap_or_default();
    let digest = ring::digest::digest(&ring::digest::SHA256, &bytes);
    digest.as_ref().iter().take(12).map(|b| format!("{b:02x}")).collect()
}
