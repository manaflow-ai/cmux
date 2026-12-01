//! Part of `Hub`; see `hub/mod.rs`. An Antigravity subagent's own work, once its turn ended: the
//! child conversation agy ran it in is found in agy's store and loaded with `agy acp`
//! (`crate::antigravity_children`), and its updates go into the chat's log as that subagent's
//! (`_meta.acpmux.subagent`). Its pane then draws them as it draws a Claude subagent's, live from
//! the log or from its own records (`_acpmux/events {subagent}`).

use super::*;
use crate::antigravity_children::{child_conversation, conversations_dir, load_conversation};

/// How many `agy acp` loads run at once, across every chat.
const LOADS_AT_ONCE: usize = 2;
static LOADS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(LOADS_AT_ONCE);
/// Child records written between two yields of the runtime's thread.
const APPENDS_PER_YIELD: usize = 256;

impl Hub {
    /// The turn that started `session`'s Antigravity subagents ended as `outcome` (`completed`,
    /// `cancelled` or `failed`): each ends so, since agy says no end of its own (a client ends a
    /// foreground subagent with a completed or cancelled turn, never a failed one, and the
    /// daemon's own list kept them with no end). Then their child work is read, in a task of its
    /// own: a store read off the runtime's threads, then one `agy acp` per child, one at a time.
    pub(super) fn read_antigravity_children(
        self: &Arc<Self>,
        session: &Arc<Session>,
        outcome: &str,
    ) {
        let ids =
            session.subagents.lock().unwrap_or_else(|e| e.into_inner()).take_antigravity_unread();
        if ids.is_empty() {
            return;
        }
        self.end_antigravity_subagents(session, &ids, outcome);
        let meta = session.read_meta(|m| m.clone());
        // Only agy's own command loads an agy conversation.
        if !meta.harness.contains("antigravity") {
            return;
        }
        let (Some(parent), Some(home)) =
            (meta.agent_session_id.clone(), std::env::var_os("HOME").map(PathBuf::from))
        else {
            return;
        };
        let dir = conversations_dir(&home);
        let (hub, session) = (Arc::clone(self), Arc::clone(session));
        // Owned by the hub's scope: its close ends a load still running (check-spawn-owner).
        self.scope.spawn_named("antigravity-children", async move {
            // At most `LOADS_AT_ONCE` agy processes load children at once, across every chat.
            let Ok(_turn) = LOADS.acquire().await else { return };
            for id in ids {
                let (store, chat, call) = (dir.clone(), parent.clone(), id.clone());
                let child =
                    tokio::task::spawn_blocking(move || child_conversation(&store, &chat, &call))
                        .await
                        .ok()
                        .flatten();
                let Some(child) = child else {
                    tracing::info!(session = %session.id, subagent = %id, "antigravity subagent: no child conversation in agy's store");
                    continue;
                };
                match hub.load_antigravity_child(&meta, &child).await {
                    Ok(updates) => {
                        hub.append_antigravity_child(&session, &id, &child, updates).await
                    }
                    Err(e) => {
                        tracing::warn!(session = %session.id, subagent = %id, child = %child, error = %e, "antigravity subagent: its child did not load");
                    }
                }
            }
        });
    }

    /// Child conversation `child`'s replayed updates, from an `agy acp` started as `meta`'s own
    /// spawn starts its agent (lockdown, the profile, preset and chat env, the login env and its
    /// scrub, a remote origin's env policy), signed in as it is.
    async fn load_antigravity_child(
        &self,
        meta: &SessionMeta,
        child: &str,
    ) -> anyhow::Result<Vec<Value>> {
        let (profile, defaults) = {
            let cfg = self.config.read().await;
            let profile =
                super::resolve::session_profile(&cfg, &meta.harness, &meta.cwd, meta.remote_origin)
                    .map_err(|e| anyhow::anyhow!(e))?;
            (profile, cfg.defaults_for(&meta.harness))
        };
        let profile = self
            .spawn_profile_for(meta, &profile, &defaults.env)
            .await
            .map_err(|e| anyhow::anyhow!(e.message))?;
        let (command, scratch) =
            crate::agent::harness_command_ready(&meta.harness, &profile, &meta.cwd, None, None)
                .await?;
        if scratch.is_some() {
            anyhow::bail!("this launch needs an agent start of its own");
        }
        let family = crate::config::derive_family(&meta.harness, &profile);
        // The launch as one owned process: its program, arguments, folder and whole env (a
        // remote origin's env starts from a cleared base, `agent::command_env_cleared`).
        let std = command.as_std();
        let cleared = std.get_envs().any(|(k, _)| k == crate::agent::REMOTE_ENV_CLEARED_KEY);
        let env_list = if cleared {
            crate::agent::command_env_cleared(&command)
        } else {
            crate::agent::command_env(&command)
        };
        let mut process = cmux_process::Command::new(std.get_program());
        process
            .args(std.get_args())
            .env_clear()
            .envs(env_list.iter().cloned())
            .current_dir(&meta.cwd);
        let env: HashMap<String, String> = env_list.into_iter().collect();
        let authenticate = |init: &Value| {
            crate::acp_key_auth::authenticate_params(&family, init, |k| env.get(k).cloned())
        };
        load_conversation(process, authenticate, &meta.cwd, child).await
    }

    /// Writes each of `ids`' end, `state`, into `session`'s log as a harness would: a
    /// `subagent_state_update` the tree annotates (its name, task, last words).
    fn end_antigravity_subagents(&self, session: &Session, ids: &[String], state: &str) {
        let (records, before, after) = {
            let mut tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
            let before = tree.running_count();
            let records: Vec<Value> = ids
                .iter()
                .map(|id| {
                    let update = json!({"sessionUpdate": "subagent_state_update",
                                        "subagentSessionId": id, "state": state});
                    let mut params = json!({"sessionId": session.id, "update": update});
                    tree.annotate_live(&mut params, true);
                    json!({"jsonrpc": "2.0", "method": method::SESSION_UPDATE, "params": params})
                })
                .collect();
            (records, before, tree.running_count())
        };
        for record in records {
            self.append(session, "in", "subagent_state_update", record);
        }
        if after != before {
            self.subagents_running(session, after);
        }
        self.refresh_work_below(session);
    }

    /// Writes child `updates` into `session`'s log as subagent `subagent`'s, under the child
    /// conversation's own session id as a native subagent session's updates arrive: never read as
    /// the chat's own work (`hosts/journal.rs` folds the chat's turn by its session id). It lets
    /// the runtime's thread go every `APPENDS_PER_YIELD` records.
    async fn append_antigravity_child(
        &self,
        session: &Session,
        subagent: &str,
        child: &str,
        updates: Vec<Value>,
    ) {
        for (i, update) in updates.into_iter().enumerate() {
            if i > 0 && i.checked_rem(APPENDS_PER_YIELD) == Some(0) {
                tokio::task::yield_now().await;
            }
            let kind = update
                .get("sessionUpdate")
                .and_then(Value::as_str)
                .unwrap_or("session_update")
                .to_owned();
            let mut params = json!({"sessionId": child, "update": update});
            crate::protocol::merge_mux_meta(&mut params, json!({"subagent": subagent}));
            self.append(
                session,
                "in",
                &kind,
                json!({"jsonrpc": "2.0", "method": method::SESSION_UPDATE, "params": params}),
            );
        }
    }
}
