//! Part of `Hub`; see `hub/mod.rs`. An Antigravity subagent's own work, once its turn ended: the
//! child conversation agy ran it in is found in agy's store and loaded with `agy acp`
//! (`crate::antigravity_children`), and its updates go into the chat's log as that subagent's
//! (`_meta.acpmux.subagent`). Its pane then draws them as it draws a Claude subagent's, live from
//! the log or from its own records (`_acpmux/events {subagent}`).

use super::*;
use crate::antigravity_children::{child_conversation, conversations_dir, load_conversation};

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
        let (harness, argv, cwd, parent) = session.read_meta(|m| {
            (m.harness.clone(), m.harness_argv.clone(), m.cwd.clone(), m.agent_session_id.clone())
        });
        // Only agy's own command loads an agy conversation.
        if !harness.contains("antigravity") {
            return;
        }
        let (Some((program, args)), Some(parent), Some(home)) =
            (argv.split_first(), parent, std::env::var_os("HOME").map(PathBuf::from))
        else {
            return;
        };
        let dir = conversations_dir(&home);
        let (program, args) = (program.clone(), args.to_vec());
        let (hub, session) = (Arc::clone(self), Arc::clone(session));
        tokio::spawn(async move {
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
                match load_conversation(&program, &args, &cwd, &child).await {
                    Ok(updates) => hub.append_antigravity_child(&session, &id, updates),
                    Err(e) => {
                        tracing::warn!(session = %session.id, subagent = %id, child = %child, error = %e, "antigravity subagent: its child did not load");
                    }
                }
            }
        });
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

    /// Writes child `updates` into `session`'s log as subagent `subagent`'s, as a native
    /// subagent session's updates arrive.
    fn append_antigravity_child(&self, session: &Session, subagent: &str, updates: Vec<Value>) {
        for update in updates {
            let kind = update
                .get("sessionUpdate")
                .and_then(Value::as_str)
                .unwrap_or("session_update")
                .to_owned();
            let mut params = json!({"sessionId": session.id, "update": update});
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
