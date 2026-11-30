//! Part of `Hub`; see `hub/mod.rs`.

use super::person::ANSWERED_BY_SLOT;
use super::review_queue::Settled;
use super::*;
use cmux_json::JsonSet as _;

/// `mux` record on usage-limit change: `{usageLimits}`, null if none left.
pub const USAGE_LIMITS_KIND: &str = "usage_limits";

tokio::task_local! {
    /// Answer fence until `respond_answer`'s write takes it.
    static ANSWER_FENCE: std::cell::RefCell<AnswerFence>;
}

/// Cut on drop so no push waits on it (review 84 of #23322).
#[derive(Default)]
struct AnswerFence(Option<crate::agent::Fence>);

impl Drop for AnswerFence {
    fn drop(&mut self) {
        if let Some(f) = self.0.take() {
            f.cut();
        }
    }
}

/// Stores the task's answer fence; cuts it if no task or replaced.
fn keep_answer_fence(fence: crate::agent::Fence) {
    match ANSWER_FENCE.try_with(|f| f.borrow_mut().0.replace(fence.clone())) {
        Ok(None) => {}
        Ok(Some(replaced)) => {
            replaced.cut();
        }
        Err(_) => {
            fence.cut();
        }
    }
}

// A losing answer is told the first one (`respond_permission`).
#[path = "permission_settled.rs"]
pub(super) mod settled;

/// The person-readable line on a request (`toolCall._meta.acpmux.display`).
mod display;
pub(crate) use display::{ChildTags, display_may_change, drop_display_lines};

pub(super) mod external;
mod inbound;
mod pending;

#[cfg(test)]
mod delivery_tests;
#[cfg(test)]
mod inbound_close_tests;
#[cfg(test)]
mod repo_sync_tests;
#[cfg(test)]
mod review_policy_tests;

impl Hub {
    /// Answers `id` under `ANSWER_FENCE`; returns once written or cut. A cut answer
    /// is handled `again` (method, params, epoch, turn, incarnation): asked under the bound,
    /// or cancelled after a stop, new turn or withdrawal (reviews 84, 88 of #23322). It stays
    /// registered so a withdrawal is kept (review 88, round 7).
    async fn respond_answer(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
        id: Id,
        result: Result<Value, RpcError>,
        again: (String, Option<Value>, u64, Option<String>, Option<String>),
    ) {
        let fence = ANSWER_FENCE.try_with(|f| f.borrow_mut().0.take()).ok().flatten();
        let _ = child.respond_fenced(id.clone(), result, fence.as_ref()).await;
        let Some(fence) = fence else {
            self.reach_hosted_again(session, child).await;
            return;
        };
        fence.taken().await;
        // Stopped writer: agent gone. Hosted agent with down link: reach it first.
        if self.reach_hosted_again(session, child).await && fence.is_cut() {
            let (m, params, epoch, turn_id, incarnation) = again;
            let s = session.clone();
            let c = Some(child.clone());
            self.clone()
                .on_agent_request(s, id, m, params, epoch, turn_id, None, incarnation, c)
                .await;
        }
    }

    /// Whether `child` is alive, now or, if hosted with a down link, once `reach_lost_link`
    /// reaches it (the answerer doesn't wait). An untaken answer is then re-asked if cut, else
    /// resent by `ChildAgent::reattach`, never both (CROSS-LANE Q3 from c-turns: lost answer,
    /// agent waited forever). False if exited, ended or replaced.
    async fn reach_hosted_again(
        self: &Arc<Self>,
        session: &Arc<Session>,
        child: &Arc<ChildAgent>,
    ) -> bool {
        self.reach_lost_link(session, child).await
    }

    /// [`Self::on_agent_request_in`] in an `ANSWER_FENCE` scope; boxed, as a cut answer
    /// recurses for `asked_of`.
    pub(super) fn on_agent_request(
        self: Arc<Self>,
        session: Arc<Session>,
        id: Id,
        m: String,
        params: Option<Value>,
        epoch: u64,
        turn_id: Option<String>,
        ask: Option<super::permission_groups::AskInFlight>,
        host_incarnation: Option<String>,
        asked_of: Option<Arc<ChildAgent>>,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>> {
        Box::pin(async move {
            let request = self.on_agent_request_in(
                session,
                id,
                m,
                params,
                epoch,
                turn_id,
                ask,
                host_incarnation,
                asked_of,
            );
            ANSWER_FENCE.scope(Default::default(), request).await;
        })
    }

    async fn on_agent_request_in(
        self: Arc<Self>,
        session: Arc<Session>,
        id: Id,
        m: String,
        params: Option<Value>,
        epoch: u64,
        turn_id: Option<String>,
        ask: Option<super::permission_groups::AskInFlight>,
        host_incarnation: Option<String>,
        asked_of: Option<Arc<ChildAgent>>,
    ) {
        // Context captured pre-spawn: a late request can't join a new ask.
        let current = session.child.lock().await.clone();
        // Re-handled: asker only (failover reuses ids, review 88 of #23322).
        let child = match (asked_of, current) {
            (Some(asked), Some(now)) if Arc::ptr_eq(&asked, &now) => asked,
            (None, Some(now)) => now,
            _ => return,
        };
        // Grok x.ai questions, plan approvals (xai.rs).
        let again = (m.clone(), params.clone(), epoch, turn_id.clone(), host_incarnation.clone());
        if let Some(kind) = super::xai::request_kind(&m) {
            let result = self
                .handle_xai_request(&session, kind, params.unwrap_or(Value::Null), epoch, turn_id)
                .await;
            self.respond_answer(&session, &child, id, result, again).await;
            return;
        }
        // Cursor's cursor/ requests: a question or a plan approval (cursor_ext.rs).
        if let Some(kind) = super::cursor_ext::request_kind(&m) {
            let result = self
                .handle_cursor_request(
                    &session,
                    kind,
                    params.unwrap_or(Value::Null),
                    epoch,
                    turn_id,
                )
                .await;
            self.respond_answer(&session, &child, id, result, again).await;
            return;
        }
        // Claude PreToolUse gate (`policy_gate.rs`).
        if m == crate::claude_stdio::TOOL_GATE {
            let result = self.answer_tool_gate(&session, params.unwrap_or(Value::Null)).await;
            let _ = child.respond(id, Ok(result)).await;
            return;
        }
        if m == method::SESSION_REQUEST_PERMISSION {
            let mut params = params.unwrap_or(Value::Null);
            // Gemini plan: path only (`gemini_plan.rs`).
            if let Some(call) = params.get_mut("toolCall")
                && super::gemini_plan::names_plan(call)
            {
                let cwd = session.meta.lock().unwrap_or_else(|e| e.into_inner()).cwd.clone();
                super::gemini_plan::with_plan(call, &cwd, &super::gemini_plan::gemini_homes());
            }
            let result = self
                .handle_permission_for(
                    &session,
                    params,
                    epoch,
                    turn_id,
                    Some(&id),
                    host_incarnation.as_deref(),
                    ask,
                )
                .await;
            self.respond_answer(&session, &child, id, Ok(result), again).await;
            return;
        }
        // ACP fs: writes face the policy; reads refused only by deny-all or a deny rule.
        if m == "fs/write_text_file" {
            let result =
                self.handle_fs_write(&session, params.unwrap_or(Value::Null), epoch, turn_id).await;
            let _ = child.respond(id, result).await;
            return;
        }
        if m == "fs/read_text_file" {
            let result =
                self.handle_fs_read(&session, params.unwrap_or(Value::Null), epoch, turn_id).await;
            let _ = child.respond(id, result).await;
            return;
        }
        let _ = child.respond(id, Err(RpcError::method_not_found(&m))).await;
    }

    fn fs_path(session: &Session, params: &Value) -> Result<std::path::PathBuf, RpcError> {
        let raw = params
            .get("path")
            .and_then(Value::as_str)
            .ok_or_else(|| RpcError::invalid_params("path is required"))?;
        let p = std::path::PathBuf::from(raw);
        let p = if p.is_absolute() { p } else { session.read_meta(|m| m.cwd.clone()).join(p) };
        // Normalize so `src/../../secret` is judged where it lands.
        Ok(normalize_path(&p))
    }

    async fn handle_fs_write(
        self: &Arc<Self>,
        session: &Arc<Session>,
        params: Value,
        epoch: u64,
        turn_id: Option<String>,
    ) -> Result<Value, RpcError> {
        let mut path = Self::fs_path(session, &params)?;
        // Paused flush conflicts (`paused_fs.rs`).
        self.journal_notices(session)?;
        // Remote floor: no symlinks; ask and write only the resolved path.
        let web_turn = Self::web_turn(session);
        if web_turn {
            path = super::remote_floor::write_target(&path)
                .map_err(|e| RpcError::new(-32000, format!("write refused: {e}")))?;
        }
        let content = params
            .get("content")
            .and_then(Value::as_str)
            .ok_or_else(|| RpcError::invalid_params("content is required"))?
            .to_owned();
        // Show cwd-relative; harness may canonicalize (/private/var).
        let cwd = session.read_meta(|m| m.cwd.clone());
        let cwd_canon = cwd.canonicalize().unwrap_or_else(|_| cwd.clone());
        let shown = path
            .strip_prefix(&cwd)
            .or_else(|_| path.strip_prefix(&cwd_canon))
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_else(|_| path.to_string_lossy().into_owned());
        let request = json!({
            "sessionId": session.read_meta(|m| m.agent_session_id.clone()).unwrap_or_else(|| session.id.clone()),
            "toolCall": {"toolCallId": format!("fs-{}", uuid::Uuid::now_v7()), "title": format!("Write {shown}"), "kind": "edit", "status": "pending", "rawInput": {"path": path, "bytes": content.len()}, "locations": [{"path": path}]},
            "options": [
                {"optionId": "allow_once", "name": "Allow", "kind": "allow_once"},
                {"optionId": "reject_once", "name": "Reject", "kind": "reject_once"}
            ]
        });
        let outcome = self.handle_permission(session, request, epoch, turn_id).await;
        if !outcome_allows(&outcome) {
            return Err(RpcError::new(
                -32000,
                format!("write to {shown} rejected by the acpmux permission policy"),
            ));
        }
        // Paused: journal it (`paused_fs.rs`).
        if self.journal_write(session, &path, &content).await? {
            return Ok(Value::Null);
        }
        // Lease held through the write, no seed between; Stop cancels.
        let _repo_ready = super::repo_sync::wait(session, path.clone(), || {
            session.permission_epoch.load(Ordering::SeqCst) != epoch
        })
        .await?;
        if let Some(parent) = path.parent() {
            crate::home_fs::create_dirs(parent)
                .map_err(|e| RpcError::internal(format!("create {}: {e}", parent.display())))?;
        }
        let written = if web_turn {
            super::remote_floor::write_approved(&path, content.as_bytes())
        } else {
            // As `std::fs::write`: new 0666 &~umask; else truncate in place.
            crate::home_fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .mode(0o666)
                .open(&path)
                .and_then(|mut file| std::io::Write::write_all(&mut file, content.as_bytes()))
        };
        written.map_err(|e| RpcError::internal(format!("write {}: {e}", path.display())))?;
        Ok(Value::Null)
    }

    async fn handle_fs_read(
        self: &Arc<Self>,
        session: &Arc<Session>,
        params: Value,
        epoch: u64,
        turn_id: Option<String>,
    ) -> Result<Value, RpcError> {
        let mut path = Self::fs_path(session, &params)?;
        // Refuse reads from a cancelled or superseded turn, like its asks.
        if session.permission_epoch.load(Ordering::SeqCst) != epoch || stale_turn(session, &turn_id)
        {
            return Err(RpcError::new(-32000, "the turn of this read ended"));
        }
        // Web turn: resolved file; outside cwd asks first.
        let target = if Self::web_turn(session) {
            let t = super::remote_floor::read_target(&path, &session.read_meta(|m| m.cwd.clone()));
            if let Some(t) = &t {
                path.clone_from(&t.real);
            }
            Some(t)
        } else {
            None
        };
        let outside = target.as_ref().is_some_and(|t| !t.as_ref().is_some_and(|t| t.inside));
        // Only deny-all matters, which MDM's off never sets: stored policy (review 121).
        let config_policy = self.config.read().await.permission_policy;
        let policy = Self::stored_policy_for(session, config_policy);
        let probe = json!({"toolCall": {"title": format!("Read {}", path.display()), "kind": "read", "rawInput": {"path": path}}});
        let rule = session
            .read_meta(|m| m.permission_rules.clone())
            .as_ref()
            .and_then(|r| super::rules::decide(r, &probe));
        let mut denied = matches!(rule, Some(super::rules::RuleDecision::Deny))
            || (rule.is_none() && policy == PermissionPolicy::DenyAll);
        if !denied && (outside || matches!(rule, Some(super::rules::RuleDecision::Ask))) {
            // An `ask` rule prompts for the read like any other tool call.
            let request = json!({
                "sessionId": session.read_meta(|m| m.agent_session_id.clone()).unwrap_or_else(|| session.id.clone()),
                "toolCall": {"toolCallId": format!("fs-{}", uuid::Uuid::now_v7()), "title": format!("Read {}", path.display()), "kind": "read", "status": "pending", "rawInput": {"path": path}, "locations": [{"path": path}]},
                "options": [
                    {"optionId": "allow_once", "name": "Allow", "kind": "allow_once"},
                    {"optionId": "reject_once", "name": "Reject", "kind": "reject_once"}
                ]
            });
            denied = !outcome_allows(
                &self.handle_permission(session, request, epoch, turn_id.clone()).await,
            );
        }
        if denied {
            return Err(RpcError::new(
                -32000,
                format!("read of {} rejected by the acpmux permission policy", path.display()),
            ));
        }
        // Paused: journal (`paused_fs.rs`).
        self.journal_notices(session)?;
        let journaled = self.journal_read(session, &path).await?;
        let text = match journaled {
            Some(text) => text,
            None => {
                self.read_with_external_access(session, &path, epoch, turn_id, || match &target {
                    Some(Some(t)) => {
                        use std::io::Read;
                        let mut text = String::new();
                        super::remote_floor::open_read_target(t)?.read_to_string(&mut text)?;
                        Ok(text)
                    }
                    Some(None) => Err(std::io::Error::other("the path cannot be resolved")),
                    None => std::fs::read_to_string(&path),
                })
                .await?
            }
        };
        let line = params.get("line").and_then(Value::as_u64).map(|l| l.max(1) as usize);
        let limit = params.get("limit").and_then(Value::as_u64).map(|l| l as usize);
        let content = match (line, limit) {
            (None, None) => text,
            (l, n) => {
                let start = l.unwrap_or(1) - 1;
                let lines: Vec<&str> = text.lines().collect();
                let end = n.map_or(lines.len(), |n| start.saturating_add(n).min(lines.len()));
                if start >= lines.len() { String::new() } else { lines[start..end].join("\n") }
            }
        };
        Ok(json!({"content": content}))
    }

    /// `session`'s policy, else `config_policy`. While MDM or team policy forces
    /// `sessions.allowFullAccess` off, approve-all (from any source) runs as `ask`
    /// (`approve_all_allowed`).
    pub(super) fn policy_for(
        &self,
        session: &Session,
        config_policy: PermissionPolicy,
    ) -> PermissionPolicy {
        capped_policy(
            Self::stored_policy_for(session, config_policy),
            self.full_access_managed_off(),
        )
    }

    /// `policy_for` before MDM's cap, for the person rule (approve-all isn't `ask`).
    pub(super) fn stored_policy_for(
        session: &Session,
        config_policy: PermissionPolicy,
    ) -> PermissionPolicy {
        session
            .meta()
            .permission_policy
            .as_deref()
            .and_then(|p| p.parse().ok())
            .unwrap_or(config_policy)
    }

    /// Whether shell `request` only reads (`shell_readonly.rs`), in the harness env: daemon,
    /// allow-listed login, launch env (`ensure_child`). Re-adopted agents, slow probes: false.
    pub(super) async fn probe_shell_reads(&self, session: &Session, request: &Value) -> bool {
        let launched = session.launch_env.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let Some(own) = launched else { return false };
        let meta = session.meta();
        let family = self.config.read().await.family(&meta.harness);
        let mut env = probe_env(&own, remote_base, |own| {
            crate::login_env::effective_for(family.as_deref(), own)
        });
        // The agent's PATH, unless its own env names one (`apply_tokio_for`).
        if let Some(path) = crate::login_env::agent_path()
            && !own.contains_key("PATH")
        {
            env.insert("PATH".to_owned(), path.to_string_lossy().into_owned());
        }
        let (request, cwd) = (request.clone(), meta.cwd);
        let probe = tokio::task::spawn_blocking(move || {
            super::shell_readonly::request_is_read_only(&request, &cwd, &env)
        });
        matches!(
            tokio::time::timeout(super::shell_readonly::PROBE_TIMEOUT, probe).await,
            Ok(Ok(true))
        )
    }

    /// `epoch` is `permission_epoch` read when the agent's request arrived.
    pub(super) async fn handle_permission(
        self: &Arc<Self>,
        session: &Arc<Session>,
        request: Value,
        epoch: u64,
        turn_id: Option<String>,
    ) -> Value {
        self.handle_permission_for(session, request, epoch, turn_id, None, None, None).await
    }

    /// `handle_permission` for `agent_request_id`, recorded so an adopter can answer.
    pub(super) async fn handle_permission_for(
        self: &Arc<Self>,
        session: &Arc<Session>,
        mut request: Value,
        epoch: u64,
        turn_id: Option<String>,
        agent_request_id: Option<&Id>,
        agent_host_incarnation: Option<&str>,
        ask: Option<super::permission_groups::AskInFlight>,
    ) -> Value {
        // MDM's off, read once before any wait (review 123); every decision uses it, so a flapping
        // off still holds (reviews 73, 75, 77 of #23322). Lock-free.
        let off = self.off_latch();
        #[cfg(test)]
        super::full_access_bound::operation_entry(self);
        external::strip_forged(&mut request);
        // Native tools may mutate with no kind; only read-only kinds skip the barrier, moves and
        // MCP tools wait.
        if !matches!(
            request.pointer("/toolCall/kind").and_then(Value::as_str),
            Some("read" | "search" | "think" | "fetch" | "switch")
        ) && super::repo_sync::wait(session, session.read_meta(|m| m.cwd.clone()), || {
            session.permission_epoch.load(Ordering::SeqCst) != epoch
                || stale_turn(session, &turn_id)
        })
        .await
        .is_err()
        {
            return json!({"outcome":{"outcome":"cancelled"}});
        }
        // Normalize questions first (questions.rs).
        super::questions::normalize(&mut request, Self::preview_format(session));
        // Readable line for opaque tools, before display (permissions/display.rs).
        self.stamp_permission_display(session, &mut request);
        let needs_person =
            super::questions::needs_person(&request) || external::is_external(&request);
        // Read-only shell check (`shell_readonly.rs`), off-lock, off async workers.
        // Approve-reads only: approve-edits may have written the program.
        let reads_policy = {
            let cfg = self.config.read().await;
            matches!(
                capped_policy(Self::stored_policy_for(session, cfg.permission_policy), off.off()),
                PermissionPolicy::ApproveReads | PermissionPolicy::Review
            )
        };
        let shell_reads = reads_policy
            && request.pointer("/toolCall/kind").and_then(Value::as_str) == Some("execute")
            && self.probe_shell_reads(session, &request).await;
        // Read off-lock (settings file); never cache bypass here: a mode switch may drain asks
        // before this inserts, so the mode is judged under the permission lock.
        let full_access_on = off.allows_full_access();
        // Full-access mode the profile starts new chats in (`Hub::plain_session_is`), cmux's mark
        // gone: it could move there unasked (`may_move_without_person`), so widens nothing. Leo,
        // 2026-11-23, on a subagent's check in Bypass: "i also dont know why you asked me this".
        let start_full_access = {
            let meta = session.meta();
            match crate::web_modes::mode_of(&meta).filter(|m| super::start_mode::is_full_access(m))
            {
                Some(mode) if self.plain_session_is(&meta, &mode).await => Some(mode),
                _ => None,
            }
        };
        // Stand-in (`start_mode.rs` `FULL_ACCESS_STANDINS`): a harness without full
        // access (Antigravity) runs its least-asking mode, asking per MCP call (`cmux_exec` too),
        // no "always". Full-access start level, no narrower policy: full access answers them;
        // a mode cmux set (Default, Accept edits, Plan) keeps asking.
        let start_standin = {
            let meta = session.meta();
            match crate::web_modes::mode_of(&meta) {
                Some(mode) if self.is_start_standin(&meta, &mode).await => Some(mode),
                _ => None,
            }
        };
        // RFD 0158 §14 (`approval_review.rs`, off by default): cheap-model verdict, pre-lock; only
        // an otherwise undecided clear allow answers, `allow_once`.
        let auto_review = if !needs_person
            && !off.off()
            && start_full_access.is_none()
            && start_standin.is_none()
            && super::approval_review::offers_allow_once(&request)
            && super::approval_review::enabled()
        {
            let policy = {
                let cfg = self.config.read().await;
                capped_policy(Self::stored_policy_for(session, cfg.permission_policy), off.off())
            };
            let kind = request.pointer("/toolCall/kind").and_then(Value::as_str).unwrap_or("");
            let meta = session.meta();
            let rule_decided = meta
                .permission_rules
                .as_ref()
                .and_then(|r| super::rules::decide(r, &request))
                .is_some();
            let answered = shell_reads || super::approval_review::policy_answers(policy, kind);
            if super::approval_review::eligible(policy, rule_decided, answered, needs_person)
                && !Self::web_turn(session)
            {
                Some(super::approval_review::review(&request, &meta.cwd).await)
            } else {
                None
            }
        } else {
            None
        };
        let (rx, prev, grouping, permission_id, unattended) = {
            let cfg = self.config.read().await;
            let mut state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
            if session.permission_epoch.load(Ordering::SeqCst) != epoch
                || stale_turn(session, &turn_id)
            {
                return json!({"outcome":{"outcome":"cancelled"}});
            }
            if let Some(agent_request_id) = agent_request_id
                && state.cancelled_requests.remove(&super::permission_groups::AgentRequestKey::new(
                    agent_host_incarnation,
                    agent_request_id,
                ))
            {
                return json!({"outcome":{"outcome":"cancelled"}});
            }
            // Remote floor: a Web turn out of the asking table is cancelled.
            let web_turn = Self::web_turn(session);
            if web_turn && let Some(reason) = self.remote_floor_breach(session) {
                self.append(session,"mux","permission_auto",json!({"permissionId":uuid::Uuid::now_v7().to_string(),"request":request,"cancelled":true,"reason":reason}));
                drop(state);
                drop(cfg);
                // End the turn too (config reload).
                self.remote_floor_cancel(session, reason);
                return json!({"outcome":{"outcome":"cancelled"}});
            }
            let policy =
                capped_policy(Self::stored_policy_for(session, cfg.permission_policy), off.off());
            let options =
                request.get("options").and_then(Value::as_array).cloned().unwrap_or_default();
            let pick = |kinds: &[&str]| -> Option<String> {
                for k in kinds {
                    if let Some(o) =
                        options.iter().find(|o| o.get("kind").and_then(Value::as_str) == Some(k))
                    {
                        return o.get("optionId").and_then(Value::as_str).map(str::to_owned);
                    }
                }
                None
            };
            let tool_kind = request
                .get("toolCall")
                .and_then(|t| t.get("kind"))
                .and_then(Value::as_str)
                .unwrap_or("");
            let rule = session
                .meta()
                .permission_rules
                .as_ref()
                .and_then(|r| super::rules::decide(r, &request));
            let auto = match rule {
                Some(super::rules::RuleDecision::Approve) => pick(&["allow_once", "allow_always"]),
                Some(super::rules::RuleDecision::Deny) => pick(&["reject_once", "reject_always"]),
                Some(super::rules::RuleDecision::Ask) => None,
                None => match policy {
                    PermissionPolicy::ApproveAll => pick(&["allow_once", "allow_always"]),
                    PermissionPolicy::DenyAll => pick(&["reject_once", "reject_always"]),
                    PermissionPolicy::ApproveReads
                    | PermissionPolicy::ApproveEdits
                    | PermissionPolicy::Review => {
                        let edits = policy == PermissionPolicy::ApproveEdits;
                        if matches!(tool_kind, "read" | "search" | "fetch" | "think")
                            || (edits && tool_kind == "edit")
                        {
                            pick(&["allow_once", "allow_always"])
                        } else if tool_kind == "execute"
                            && shell_reads
                            && matches!(
                                policy,
                                PermissionPolicy::ApproveReads | PermissionPolicy::Review
                            )
                        {
                            // Read-only shell (`shell_readonly.rs`), once: allow_always would widen later asks.
                            pick(&["allow_once"])
                        } else {
                            None
                        }
                    }
                    PermissionPolicy::Ask => None,
                },
            };
            // Review denies what approve-reads would ask, never waiting; questions still ask, rules
            // first.
            let review_refuses = policy == PermissionPolicy::Review
                && rule.is_none()
                && auto.is_none()
                && !needs_person;
            let denied = policy == PermissionPolicy::DenyAll
                || rule == Some(super::rules::RuleDecision::Deny)
                || review_refuses;
            // Chat allowance skips Web turns, `ask` rules.
            let chat_option = if state.chat_allowed
                && !denied
                && rule != Some(super::rules::RuleDecision::Ask)
                && session.turn().is_some_and(|t| t.control != Control::Web)
                && super::permission_groups::eligible(&request)
            {
                super::permission_groups::option(&request, "allow_once")
            } else {
                None
            };
            let floored = web_turn && !denied && auto.is_some();
            // Full access answers absent a rule; the off is re-checked for a push since.
            let full_access = (full_access_on && !off.off() && rule.is_none() && !denied)
                .then(|| {
                    full_access_allow(
                        session,
                        &request,
                        start_full_access.as_deref(),
                        // A newer policy holds; a stand-in is no full-access mode.
                        start_standin.as_deref().filter(|_| {
                            super::policy_mode::narrow_policy(
                                &session.meta(),
                                cfg.permission_policy,
                            )
                            .is_none()
                        }),
                    )
                })
                .flatten();
            // The reviewer's allow (above): only for what nothing else here decided.
            let reviewed = auto_review
                .filter(|r| {
                    r.verdict == super::approval_review::Verdict::Allow
                        && rule.is_none()
                        && auto.is_none()
                        && !denied
                        && !off.off()
                        && super::approval_review::eligible(policy, false, false, needs_person)
                })
                .and_then(|_| pick(&["allow_once"]));
            let by_review = reviewed.is_some() && chat_option.is_none() && full_access.is_none();
            let auto = if denied {
                pick(&["reject_once", "reject_always"])
            } else if needs_person || web_turn {
                // Policy never answers a question: only a person does.
                None
            } else if let Some((_, option_id)) = &full_access {
                Some(option_id.clone())
            } else {
                chat_option.clone().or(auto).or(reviewed)
            };
            let permission_id = uuid::Uuid::now_v7().to_string();
            if let Some(option_id) = auto {
                if option_kind(&options, &option_id) == Some("allow_always") {
                    session.floor.harness_grant.store(true, Ordering::SeqCst);
                }
                let mut record = json!({"permissionId": permission_id, "policy": policy.to_string(), "rule": rule.map(|r| format!("{r:?}").to_lowercase()), "optionId": option_id, "chatAllowance": chat_option.is_some() && full_access.is_none(), "request": request});
                // The mode that answered it, for the transcript's "Approved: … (Full access)".
                if let Some((mode, _)) = &full_access {
                    record.set("fullAccess", json!(mode));
                    tracing::info!(session = %session.id, %mode, "full access approved a request the harness raised");
                }
                if let Some(review) = &auto_review {
                    let mut r = review.record();
                    r.set("answered", json!(by_review));
                    record.set("autoReview", r);
                }
                self.append(session, "mux", "permission_auto", record);
                return json!({"outcome": {"outcome": "selected", "optionId": option_id}});
            }
            // No safe rejection option means cancel, never fall through to an allow ask.
            if denied {
                self.append(session,"mux","permission_auto",json!({"permissionId":permission_id,"policy":policy.to_string(),"request":request,"cancelled":true}));
                return json!({"outcome":{"outcome":"cancelled"}});
            }
            let (tx, rx) = oneshot::channel();
            let grouping = if super::permission_groups::eligible(&request) && turn_id.is_some() {
                match state.register(
                    &permission_id,
                    &request,
                    turn_id.clone(),
                    epoch,
                    std::time::Instant::now(),
                ) {
                    Ok(g) => Some(g),
                    Err(error) => {
                        self.append(session,"mux","permission_auto",json!({"permissionId":permission_id,"request":request,"cancelled":true,"reason":error.message}));
                        return json!({"outcome":{"outcome":"cancelled"}});
                    }
                }
            } else {
                None
            };
            let decision_nonce = super::person::new_nonce();
            let prev = session.status();
            state.pending.insert(
                permission_id.clone(),
                PendingPermission {
                    // Who asked: acpmux itself (Grok's, Cursor's asks) or the agent.
                    ancestor_may_answer: super::questions::ancestor_answerable(
                        &request,
                        agent_request_id.is_some(),
                    ),
                    request: request.clone(),
                    reply: tx,
                    decision_nonce: decision_nonce.clone(),
                    prev_status: prev,
                    agent_request: agent_request_id.cloned(),
                    agent_host_incarnation: agent_host_incarnation.map(str::to_owned),
                },
            );
            let mut asked = json!({"permissionId":permission_id,"decisionNonce":decision_nonce,"personInstance":self.person.instance(),"request":request,"groupId":grouping.as_ref().map(|(id,_)|id),"turnId":turn_id,"agentRequestId":agent_request_id,"remoteFloor":floored});
            // A risky step on a Cloud machine offers "Fork first" (`fork_risky.rs`).
            if let Some(offer) = crate::fork_risky::offer_here(&request, &permission_id) {
                asked.set("forkOffer", offer);
            }
            if let Some(review) = &auto_review {
                asked.set("autoReview", review.record());
            }
            self.append(session, "mux", "permission_request", asked);
            self.watch_permission_stall(session, &permission_id);
            self.background_attention(session);
            self.set_waiting(session, super::WaitReason::of_request(&request));
            // Bot chats refuse unattended asks (`unattended_ask.rs`).
            let unattended = (!needs_person
                && super::unattended_ask::applies(
                    session.read_meta(|m| m.created_by.clone()).as_ref(),
                    policy,
                ))
            .then(super::unattended_ask::bound)
            .flatten()
            .map(|bound| (policy, bound));
            (rx, prev, grouping, permission_id, unattended)
        };
        // Joined its group (or none): the group's timer need not wait for it.
        drop(ask);
        if let Some((id, true)) = grouping {
            self.start_permission_group_timer(session, id);
        }
        let mut outcome = match unattended {
            Some((policy, bound)) => {
                self.await_or_refuse_unattended(
                    session,
                    &permission_id,
                    &request,
                    policy,
                    rx,
                    bound,
                )
                .await
            }
            None => rx.await.unwrap_or_else(|_| json!({"outcome":"cancelled"})),
        };
        // An ancestor's answer: written under its fence (`subsession_answer.rs`).
        if let Some(fence) = self.answer_fences.lock().unwrap().remove(&permission_id) {
            keep_answer_fence(fence);
        }
        // Audit-only `answered_by` (`hub/person.rs`).
        let answered_by = outcome.as_object_mut().and_then(|o| o.remove(ANSWERED_BY_SLOT));
        self.settle_permission(session, &permission_id, outcome.clone(), answered_by, prev);
        let mut out = json!({"outcome": outcome});
        if let Some(m) = out["outcome"].get("_meta").cloned() {
            out.set("_meta", m);
            if let Some(o) = out["outcome"].as_object_mut() {
                o.remove("_meta");
            }
        }
        out
    }

    /// Logs `outcome` for `permission_id`; once nothing else is asked, clears Waiting
    /// (`status_after_ask`, `prev`). Every prompt ends here, withdrawn trust cards too.
    pub(super) fn settle_permission(
        &self,
        session: &Session,
        permission_id: &str,
        outcome: Value,
        answered_by: Option<Value>,
        prev: SessionStatus,
    ) {
        let mut decision = json!({"permissionId": permission_id, "outcome": outcome});
        if let Some(by) = answered_by {
            decision.set("answeredBy", by);
        }
        self.append(session, "mux", "permission_decision", decision.clone());
        let mut state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
        state.settled.remember(permission_id, decision.get("answeredBy"), &decision["outcome"]);
        self.settle_after_ask(session, &state, || status_after_ask(session, prev));
    }

    /// The first open ask's kind (`subsession_send.rs` `waiting_on`): question, permission,
    /// secret, root password, MCP connect, or None. Caller holds `state`.
    pub(super) fn open_ask(
        &self,
        session: &Session,
        state: &permission_groups::PermissionState,
    ) -> Option<WaitReason> {
        let mut reason = None;
        for pending in state.pending.values() {
            match WaitReason::of_request(&pending.request) {
                WaitReason::Question => return Some(WaitReason::Question),
                other => reason = Some(other),
            }
        }
        reason
            .or_else(|| self.secrets.waiting_for(&session.id))
            .or_else(|| self.mcp_connects.waiting_in(&session.id).then_some(WaitReason::McpConnect))
    }

    /// A Waiting chat whose ask closed waits on the next, else takes `after`; `state` as in
    /// [`Self::open_ask`].
    pub(super) fn settle_after_ask(
        &self,
        session: &Session,
        state: &permission_groups::PermissionState,
        after: impl FnOnce() -> NotWaiting,
    ) {
        if session.status() != SessionStatus::Waiting {
            return;
        }
        match self.open_ask(session, state) {
            Some(reason) => self.set_waiting(session, reason),
            None => self.set_status(session, after()),
        }
    }

    /// `option_id = None` cancels; `answers` keyed by question text.
    pub async fn respond_permission(
        &self,
        session: &Session,
        permission_id: &str,
        option_id: Option<String>,
        answers: Option<Value>,
        answered_by: Option<Value>,
        answerer: super::person::Answerer<'_>,
        control: Control,
    ) -> Result<(), RpcError> {
        self.respond_permission_annotated(
            session,
            permission_id,
            option_id,
            answers,
            None,
            answered_by,
            answerer,
            control,
        )
        .await
    }

    /// Plus `annotations` (`questions::check_annotations`): only the person's, or under their
    /// proof (`person/decision_answers.rs`); never a phone's or a session's.
    pub async fn respond_permission_annotated(
        &self,
        session: &Session,
        permission_id: &str,
        option_id: Option<String>,
        answers: Option<Value>,
        annotations: Option<Value>,
        answered_by: Option<Value>,
        answerer: super::person::Answerer<'_>,
        control: Control,
    ) -> Result<(), RpcError> {
        // Web asking rule at answer time (`Hub::web_answer_check`); rechecked under lock.
        if control == Control::Web {
            let (narrows, proved) = {
                let state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
                state.pending.get(permission_id).map_or((false, false), |p| {
                    let options = p.request["options"].as_array().map_or(&[][..], Vec::as_slice);
                    let narrows = option_id.as_deref().is_none_or(|o| {
                        matches!(option_kind(options, o), Some("reject_once" | "reject_always"))
                    });
                    let (proved, signed) = self.answer_proof(
                        session,
                        permission_id,
                        p,
                        option_id.as_deref(),
                        answers.as_ref(),
                        annotations.as_ref(),
                        answered_by.is_some(),
                        &answerer,
                    );
                    (narrows, proved || signed)
                })
            };
            self.web_answer_check(session, control, narrows, proved, answerer.device)?;
        }
        let cfg = self.config.read().await;
        let (pending, answered_by, annotations) = {
            let mut guard = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
            let state = &mut *guard;
            let map = &mut state.pending;
            // Already answered: say who won and how.
            let p = map.get(permission_id).ok_or_else(|| {
                let lost = RpcError::not_found(format!("no pending permission {permission_id}"));
                match state.settled.lost(permission_id) {
                    Some(data) => lost.with_data(data),
                    None => lost,
                }
            })?;
            // Annotations, after lookup so a loser learns the winner: only person or proof, with answers.
            if annotations.is_some() && !answerer.person && answerer.decision.is_none() {
                return Err(super::person::person_required("annotations"));
            }
            if annotations.is_some() && answers.is_none() {
                return Err(RpcError::invalid_params("annotations go only with answers"));
            }
            // Legacy groups can't skip policy edits or bad options.
            if let Some(o) = &option_id {
                let offered: Vec<_> = p.request["options"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter(|x| x["optionId"] == *o)
                    .collect();
                if offered.len() != 1 {
                    return Err(RpcError::invalid_params(format!(
                        "option {o:?} was not uniquely offered for permission {permission_id}"
                    )));
                }
                let kind = offered[0]["kind"].as_str();
                // A Web answer allows once or denies once: never a lasting grant.
                if control == Control::Web && !matches!(kind, Some("allow_once" | "reject_once")) {
                    return Err(super::web_control::lasting_grant_refused(kind.unwrap_or("?")));
                }
                let is_reject = matches!(kind, Some("reject_once" | "reject_always"));
                // Web can't trust a local folder (`remote_guard.rs`).
                if control == Control::Web
                    && !is_reject
                    && super::questions::trust_cwd(&p.request).is_some()
                {
                    return Err(RpcError::invalid_params(
                        "trust.web_cannot_answer: trust the folder in the app or the CLI",
                    )
                    .with_data(json!({"reason": "trust.web_cannot_answer"})));
                }
                let denied = self.policy_for(session, cfg.permission_policy)
                    == PermissionPolicy::DenyAll
                    || session
                        .meta()
                        .permission_rules
                        .as_ref()
                        .and_then(|r| super::rules::decide(r, &p.request))
                        == Some(super::rules::RuleDecision::Deny);
                if !is_reject && denied {
                    return Err(RpcError::new(-32000, "policy_changed")
                        .with_data(json!({"reason":"policy_changed"})));
                }
                if kind == Some("allow_always") {
                    session.floor.harness_grant.store(true, Ordering::SeqCst);
                }
            }
            super::questions::check_reply(&p.request, option_id.as_deref(), answers.as_ref())?;
            let checked_annotations = match &annotations {
                Some(a) => super::questions::check_annotations(&p.request, a)?,
                None => None,
            };
            // Person rule (`person.rs`) under the prompt lock: others only cancel/reject; an allow
            // needs this prompt's decision proof, spent with it.
            if !answerer.person {
                let rejects = option_id.as_ref().is_some_and(|o| {
                    p.request["options"].as_array().into_iter().flatten().any(|x| {
                        x["optionId"] == *o
                            && matches!(x["kind"].as_str(), Some("reject_once" | "reject_always"))
                    })
                });
                let allows = option_id.is_some() && !rejects;
                // Ancestor answer (`subsession_answer.rs`): only to a recorded question
                // (`questions::ancestor_answerable`), one-time allow; never a permission or plan.
                let ancestor_answers = answerer.ancestor.is_some()
                    && answered_by.is_some()
                    && answers.is_some()
                    && p.ancestor_may_answer
                    && super::questions::trust_cwd(&p.request).is_none()
                    && option_id.as_deref().is_some_and(|o| {
                        option_kind(p.request["options"].as_array().map_or(&[], Vec::as_slice), o)
                            == Some("allow_once")
                    });
                let needs_proof = (allows || answered_by.is_some()) && !ancestor_answers;
                // Non-person annotations count only under the person's proof.
                if annotations.is_some() && !needs_proof {
                    return Err(super::person::person_required("annotations"));
                }
                if needs_proof {
                    let (proved, signed) = self.answer_proof(
                        session,
                        permission_id,
                        p,
                        option_id.as_deref(),
                        answers.as_ref(),
                        annotations.as_ref(),
                        answered_by.is_some(),
                        &answerer,
                    );
                    // Signature needs enrolled phone; rechecked at spend (`approver_spends`).
                    let spent = (proved
                        && answerer.decision.is_some_and(|(n, _)| self.person.spend_decision(n)))
                        || (signed
                            && option_id.as_deref().zip(answerer.approver).is_some_and(
                                |(o, (n, d))| {
                                    self.person.approver_spends(
                                        &session.id,
                                        permission_id,
                                        &p.request,
                                        o,
                                        n,
                                        answers.as_ref(),
                                        d,
                                    )
                                },
                            ));
                    if !spent {
                        return Err(super::person::person_required("allowing a permission"));
                    }
                }
            }
            let p = map.remove(permission_id).unwrap();
            // Winner's fence for the asker (`ANSWER_FENCE`), set under the prompt lock
            // (review 81 of #23322).
            if let Some(fence) = answerer.fence {
                self.answer_fences.lock().unwrap().insert(permission_id.to_owned(), fence.clone());
            }
            // Names the person beside any device (`author.rs`).
            let answered_by = crate::author::answered_by(answered_by, answerer.author);
            let decided = match &option_id {
                Some(o) => json!({"outcome": "selected", "optionId": o}),
                None => json!({"outcome": "cancelled"}),
            };
            // Told to a later answer at once, before the asking task logs the decision.
            state.settled.remember(permission_id, answered_by.as_ref(), &decided);
            if let Some(group) = state.finish_item(&session.id, permission_id, option_id.is_none())
            {
                self.append(session, "mux", "permission_group", json!({"group":group}));
            }
            (p, answered_by, checked_annotations)
        };
        if option_id.is_none() {
            // The caller dismissed it: the audit trail keeps it apart from a withdrawal.
            self.review_index.mark_settled(&session.id, permission_id, Settled::Caller);
        }
        let mut outcome = match option_id.as_deref() {
            Some(o) => json!({"outcome": "selected", "optionId": o}),
            None => json!({"outcome": "cancelled"}),
        };
        if let Some(a) = answers {
            let mut input =
                pending.request.pointer("/toolCall/rawInput").cloned().unwrap_or(json!({}));
            input.set("answers", a);
            if let Some(notes) = annotations {
                input.set("annotations", notes);
            }
            outcome.set("_meta", json!({"updatedInput": input}));
        } else if let Some(input) = super::plan_build::edited_input(&pending.request)
            && option_id.as_deref().is_some_and(|o| {
                let options = pending.request["options"].as_array().map_or(&[][..], Vec::as_slice);
                matches!(option_kind(options, o), Some("allow_once" | "allow_always"))
            })
        {
            // Edited plan: agent gets the edit.
            outcome.set("_meta", json!({"updatedInput": input}));
        }
        // Plan stays in sight (`approved_plan`).
        let approved = option_id.as_deref().and_then(|o| {
            let options = pending.request["options"].as_array().map_or(&[][..], Vec::as_slice);
            matches!(option_kind(options, o), Some("allow_once" | "allow_always"))
                .then(|| super::plan_build::approved_plan(&pending.request, permission_id))
                .flatten()
        });
        if let Some(by) = answered_by {
            outcome[ANSWERED_BY_SLOT] = by;
        }
        // Asker gone: cut its fence, report undelivered instead of acking.
        if pending.reply.send(outcome).is_err() {
            if let Some(fence) = answerer.fence {
                self.answer_fences.lock().unwrap().remove(permission_id);
                fence.cut();
            }
            return Err(RpcError::not_found(
                "agent_gone: the agent is no longer waiting for this answer",
            )
            .with_data(json!({"reason": "agent_gone", "sessionId": session.id,
                                  "permissionId": permission_id})));
        }
        if let Some(plan) = approved {
            self.approved_plan_set(session, plan);
        }
        Ok(())
    }

    pub(super) fn register_agent_request(
        &self,
        session: &Session,
        agent_request: &Id,
        host_incarnation: Option<&str>,
    ) {
        let key = super::permission_groups::AgentRequestKey::new(host_incarnation, agent_request);
        let mut state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
        state.active_requests.insert(key);
    }

    pub(super) fn finish_agent_request(
        &self,
        session: &Session,
        agent_request: &Id,
        host_incarnation: Option<&str>,
    ) {
        let key = super::permission_groups::AgentRequestKey::new(host_incarnation, agent_request);
        let mut state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
        state.active_requests.remove(&key);
        state.cancelled_requests.remove(&key);
    }

    /// Withdraws one request's prompt; cancel markers live only while its task
    /// runs, bounding memory.
    pub(super) fn withdraw_permission(
        &self,
        session: &Session,
        host_incarnation: Option<&str>,
        agent_request: &Value,
    ) {
        let key = super::permission_groups::AgentRequestKey::new(host_incarnation, agent_request);
        let withdrawn = {
            let mut state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
            let id = state
                .pending
                .iter()
                .find(|(_, p)| {
                    p.agent_request.as_ref() == Some(agent_request)
                        && p.agent_host_incarnation.as_deref() == host_incarnation
                })
                .map(|(id, _)| id.clone());
            let Some(id) = id else {
                if state.active_requests.contains(&key) {
                    state.cancelled_requests.insert(key);
                }
                return;
            };
            state.settled.remember(&id, None, &json!({"outcome": "cancelled"}));
            if let Some(group) = state.finish_item(&session.id, &id, true) {
                self.append(session, "mux", "permission_group", json!({"group": group}));
            }
            state.pending.remove(&id)
        };
        if let Some(p) = withdrawn {
            let _ = p.reply.send(json!({"outcome": "cancelled"}));
        }
    }

    pub(super) fn cancel_pending_permissions(&self, session: &Session) {
        let drained: Vec<_> = {
            let mut state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
            session.permission_epoch.fetch_add(1, Ordering::SeqCst);
            state.active_requests.clear();
            state.cancelled_requests.clear();
            let drained: Vec<_> = state.pending.drain().collect();
            for (id, _) in &drained {
                // Told to a later answer at once (`permission_settled.rs`): no one answered.
                state.settled.remember(id, None, &json!({"outcome": "cancelled"}));
                if let Some(group) = state.finish_item(&session.id, id, true) {
                    self.append(session, "mux", "permission_group", json!({"group":group}));
                }
            }
            drained
        };
        for (_, p) in drained {
            let _ = p.reply.send(json!({"outcome": "cancelled"}));
        }
        // A secret card waits on the same turn (`secrets.rs`).
        self.cancel_pending_secrets(session);
        // So does an MCP connect card (`mcp_connect.rs`).
        self.cancel_pending_mcp_connects(session);
    }
}

/// MDM `managed_off`: approve-all runs as `ask` (`Hub::approve_all_allowed`).
fn capped_policy(policy: PermissionPolicy, managed_off: bool) -> PermissionPolicy {
    if managed_off && super::full_access_bound::policy_is_full_access(policy) {
        return PermissionPolicy::Ask;
    }
    policy
}

/// Chat `m`'s current mode if full access (`start_mode::is_full_access`) and set by cmux
/// (`mode_set_by_cmux`: never harness-reported, `trust_wait.rs` `full_access_by_cmux`).
fn full_access_mode(m: &SessionMeta) -> Option<String> {
    let mode = crate::web_modes::mode_of(m)?;
    (m.mode_set_by_cmux.as_deref() == Some(mode.as_str())
        && super::start_mode::is_full_access(&mode))
    .then_some(mode)
}

/// The Full access mode and the one-time allow with which a chat in Full access answers `request`
/// unasked (Leo, 2026-10-25, on what Claude Code still asks in bypassPermissions, such as
/// "Dangerous rm operation on statically-unresolvable target": "i think it should... idk like if
/// it is on bypass permissions, that's not auto"): bypass means no prompts, for the harness's own
/// guards and plain tool approvals alike. Only a plain tool ask (`plain_tool_ask`: never a
/// question, a plan approval or a folder-trust card, which stay the person's), only while the
/// current mode is Full access (a chat switched out of it asks again from its next request), and
/// only with a one-time allow: never an "always" option, which writes a rule. The caller keeps
/// deny-all, rules and Web turns ahead of it. `start`: the full-access mode new chats of its
/// profile start in now, when the chat ran it as the ask began (`Hub::plain_session_is`), which
/// counts as cmux's own while the chat still runs it and no narrower mode cmux set stands.
/// `standin`: full access's stand-in the chat ran as the ask began (`Hub::is_start_standin`), on a
/// harness with no full-access mode; it counts while the chat still runs it.
fn full_access_allow(
    session: &Session,
    request: &Value,
    start: Option<&str>,
    standin: Option<&str>,
) -> Option<(String, String)> {
    if !super::permission_groups::plain_tool_ask(request) {
        return None;
    }
    let meta = session.meta();
    let mode = full_access_mode(&meta)
        .or_else(|| {
            // No mark only: a narrower pick holds.
            meta.mode_set_by_cmux
                .is_none()
                .then(|| crate::web_modes::mode_of(&meta))
                .flatten()
                .filter(|now| start == Some(now.as_str()))
        })
        .or_else(|| {
            let now = crate::web_modes::mode_of(&meta)?;
            (standin == Some(now.as_str())).then_some(now)
        })?;
    Some((mode, super::permission_groups::option(request, "allow_once")?))
}

/// The kind of the offered option `id`.
impl Hub {
    /// Whether `answerer`'s `option` for prompt `p` carries the person's proof (`.0`) or an
    /// enrolled approver's signature (`.1`, `approvers.rs`). Spends nothing.
    #[allow(clippy::too_many_arguments)]
    fn answer_proof(
        &self,
        session: &Session,
        permission_id: &str,
        p: &PendingPermission,
        option: Option<&str>,
        answers: Option<&Value>,
        annotations: Option<&Value>,
        answered_by: bool,
        answerer: &super::person::Answerer<'_>,
    ) -> (bool, bool) {
        let proved = match (option, answerer.decision) {
            (Some(o), Some((nonce, proof))) => {
                cmux_local_auth::tokens_match(nonce, &p.decision_nonce)
                    && self.person.decision_proves(
                        &session.id,
                        permission_id,
                        o,
                        nonce,
                        answers,
                        annotations,
                        proof,
                    )
            }
            _ => false,
        };
        let signed = !proved
            && !answered_by
            && annotations.is_none()
            && match (option, answerer.approver) {
                (Some(o), Some((nonce, decision))) => {
                    cmux_local_auth::tokens_match(nonce, &p.decision_nonce)
                        && self.person.approver_proves(
                            &session.id,
                            permission_id,
                            &p.request,
                            o,
                            nonce,
                            answers,
                            decision,
                        )
                }
                _ => false,
            };
        (proved, signed)
    }
}

fn option_kind<'a>(options: &'a [Value], id: &str) -> Option<&'a str> {
    options
        .iter()
        .find(|o| o.get("optionId").and_then(Value::as_str) == Some(id))
        .and_then(|o| o.get("kind").and_then(Value::as_str))
}

/// Whether a permission outcome selected an allow option.
fn outcome_allows(outcome: &Value) -> bool {
    outcome
        .pointer("/outcome/optionId")
        .and_then(Value::as_str)
        .map(|o| o.starts_with("allow"))
        .unwrap_or(false)
}

/// `path` with `.` and `..` resolved lexically (`..` at the root stays there).
fn normalize_path(path: &std::path::Path) -> std::path::PathBuf {
    use std::path::Component;
    let mut out = std::path::PathBuf::new();
    for part in path.components() {
        match part {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

/// Whether a request from turn `then` (None: between turns) is stale: another turn runs.
/// An ended turn keeps it (cx-jo8yo: subagents outlive it). Cancels bump `permission_epoch`.
pub(super) fn stale_turn(session: &Session, then: &Option<String>) -> bool {
    // Floor-cancelled turns stay cancelled, even after they end.
    if then.is_some()
        && *session.floor.floor_cancelled_turn.lock().unwrap_or_else(|e| e.into_inner()) == *then
    {
        return true;
    }
    session.turn().is_some_and(|now| Some(&now.turn_id) != then.as_ref())
}

/// Status after a chat's last ask is answered, from `prev`: running in a turn, ready
/// between turns.
pub(super) fn status_after_ask(session: &Session, prev: SessionStatus) -> super::NotWaiting {
    use super::NotWaiting;
    match (session.turn().is_some(), prev) {
        (true, _) => NotWaiting::Running,
        (false, prev) => {
            NotWaiting::of(prev).filter(|s| *s != NotWaiting::Running).unwrap_or(NotWaiting::Ready)
        }
    }
}

/// Undoes one applied full-access report count; caller holds the meta lock.
pub(super) fn settle_full_access_report(session: &Session) {
    let _ =
        session
            .floor
            .unapplied_full_access
            .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |n| n.checked_sub(1));
}

/// How long a stderr line the tail keeps is (the event log keeps the same cut).
const STDERR_LINE_CAP: usize = 4000;

/// Keeps cleaned stderr `clean` in the tail that explains a failed start; an empty
/// line never evicts.
fn remember_stderr(tail: &mut std::collections::VecDeque<String>, clean: &str) {
    if clean.is_empty() {
        return;
    }
    if tail.len() >= 6 {
        tail.pop_front();
    }
    tail.push_back(short_text(clean, STDERR_LINE_CAP));
}

#[cfg(test)]
mod stderr_tests {
    /// Feeds raw lines through one stream.
    fn feed(lines: &[String]) -> Vec<String> {
        let mut stream = crate::hub::session::SessionStderr::default();
        let mut tail = std::collections::VecDeque::new();
        for line in lines {
            super::remember_stderr(
                &mut tail,
                &stream.clean_line((1, crate::agent::StderrPipe::Stderr), line),
            );
        }
        tail.into_iter().collect()
    }

    #[test]
    fn a_long_payload_neither_grows_the_tail_nor_hides_later_lines() {
        let mut lines = vec!["\x1bPstart".to_owned()];
        lines.extend(std::iter::repeat_n("A".repeat(4096), 1000));
        lines.push(format!("{}\x1b\\", "B".repeat(5000)));
        lines.push("error: request timed out".to_owned());
        assert_eq!(feed(&lines), vec!["error: request timed out"]);
    }

    #[test]
    fn a_long_line_keeps_the_control_it_ends_in() {
        // Opener past the cut: payload follows.
        let lines = [
            format!("{} \x1b]8;;https://x", "w".repeat(4100)),
            "leaked payload".to_owned(),
            "end\x07error: request timed out".to_owned(),
        ];
        let tail = feed(&lines);
        assert!(tail.iter().all(|line| !line.contains("leaked")), "{tail:?}");
        assert_eq!(tail.last().map(String::as_str), Some("error: request timed out"));
        // Late OSC; next line's BEL closes it.
        let lines = [
            format!("\x1bP{}\x1b\\\x1b]title", "d".repeat(5000)),
            "\x07error: request timed out".to_owned(),
        ];
        assert_eq!(feed(&lines), vec!["error: request timed out"]);
    }

    #[test]
    fn a_turn_boundary_keeps_the_open_control() {
        // Tail clears each turn, stream doesn't.
        let mut stream = crate::hub::session::SessionStderr::default();
        let mut tail = std::collections::VecDeque::new();
        super::remember_stderr(
            &mut tail,
            &stream.clean_line((1, crate::agent::StderrPipe::Stderr), "\x1bPsecret"),
        );
        tail.clear();
        super::remember_stderr(
            &mut tail,
            &stream.clean_line((1, crate::agent::StderrPipe::Stderr), "leaked payload"),
        );
        super::remember_stderr(
            &mut tail,
            &stream.clean_line(
                (1, crate::agent::StderrPipe::Stderr),
                "\x1b\\error: request timed out",
            ),
        );
        assert_eq!(tail.into_iter().collect::<Vec<_>>(), vec!["error: request timed out"]);
    }

    #[test]
    fn an_old_agents_late_line_keeps_its_open_control_however_many_agents_followed() {
        let mut stream = crate::hub::session::SessionStderr::default();
        let mut tail = std::collections::VecDeque::new();
        super::remember_stderr(
            &mut tail,
            &stream.clean_line((1, crate::agent::StderrPipe::Stderr), "\x1bPsecret"),
        );
        for generation in 2..10 {
            super::remember_stderr(
                &mut tail,
                &stream.clean_line((generation, crate::agent::StderrPipe::Stderr), "ok"),
            );
        }
        super::remember_stderr(
            &mut tail,
            &stream.clean_line((1, crate::agent::StderrPipe::Stderr), "late payload"),
        );
        assert!(tail.iter().all(|line| !line.contains("payload")), "{tail:?}");
        // Its open control lasts until its own terminator, even after it exited.
        assert_eq!(stream.clean_line((1, crate::agent::StderrPipe::Stderr), "\x1b\\done"), "done");
    }

    #[test]
    fn many_agents_left_inside_a_control_never_free_an_older_ones_state() {
        let mut stream = crate::hub::session::SessionStderr::default();
        let err = |generation| (generation, crate::agent::StderrPipe::Stderr);
        for generation in 1..200 {
            assert_eq!(stream.clean_line(err(generation), "\x1bPsecret"), "");
        }
        assert_eq!(stream.clean_line(err(1), "late payload"), "");
        assert_eq!(stream.clean_line(err(1), "\x1b\\shown"), "shown");
    }

    #[test]
    fn an_agents_stdout_notes_are_their_own_stream() {
        let mut stream = crate::hub::session::SessionStderr::default();
        let out = (1, crate::agent::StderrPipe::Stdout);
        let err = (1, crate::agent::StderrPipe::Stderr);
        assert_eq!(stream.clean_line(out, "[non-json stdout] \x1bPsecret"), "[non-json stdout]");
        assert_eq!(stream.clean_line(err, "error: on stderr"), "error: on stderr");
        assert_eq!(stream.clean_line(out, "[non-json stdout] more payload"), "");
        assert_eq!(stream.clean_line(out, "[non-json stdout] \x1b\\shown"), "shown");
    }

    #[test]
    fn a_new_agent_starts_a_new_stream() {
        // Replacement agent starts clean; old late lines stay in old stream.
        let mut stream = crate::hub::session::SessionStderr::default();
        let mut tail = std::collections::VecDeque::new();
        super::remember_stderr(
            &mut tail,
            &stream.clean_line((1, crate::agent::StderrPipe::Stderr), "\x1bPsecret"),
        );
        super::remember_stderr(
            &mut tail,
            &stream.clean_line((2, crate::agent::StderrPipe::Stderr), "error: request timed out"),
        );
        super::remember_stderr(
            &mut tail,
            &stream.clean_line((1, crate::agent::StderrPipe::Stderr), "late payload"),
        );
        assert_eq!(tail.into_iter().collect::<Vec<_>>(), vec!["error: request timed out"]);
    }

    #[test]
    fn stderr_resets_do_not_evict_the_explanation() {
        let mut lines = vec!["\x1b[31mERROR failed to refresh models\x1b[0m".to_owned()];
        lines.extend(std::iter::repeat_n("\x1b[0m".to_owned(), 8));
        assert_eq!(feed(&lines), vec!["failed to refresh models"]);
    }
}

/// Fixed remote base (`agent::host_environment`).
fn remote_base() -> std::collections::BTreeMap<String, String> {
    crate::agent::host_environment()
        .into_iter()
        .filter_map(|(k, v)| Some((k.into_string().ok()?, v.into_string().ok()?)))
        .collect()
}

/// Probe env = the harness's: remote gets base + own env, no local overlay;
/// local gets `local(own)`.
fn probe_env(
    own: &std::collections::BTreeMap<String, String>,
    base: impl FnOnce() -> std::collections::BTreeMap<String, String>,
    local: impl FnOnce(
        &std::collections::BTreeMap<String, String>,
    ) -> std::collections::BTreeMap<String, String>,
) -> std::collections::BTreeMap<String, String> {
    if own.get(crate::agent::REMOTE_ENV_POLICY_KEY).map(String::as_str) == Some("1") {
        let mut env = base();
        env.extend(own.iter().map(|(k, v)| (k.clone(), v.clone())));
        env.remove(crate::agent::REMOTE_ENV_POLICY_KEY);
        return env;
    }
    local(own)
}

#[cfg(test)]
mod probe_env_tests {
    use std::collections::BTreeMap;

    #[test]
    fn a_remote_launch_probe_gets_no_local_overlay() {
        let overlay = |own: &BTreeMap<String, String>| {
            let mut env = own.clone();
            env.insert("VAULT_SECRET".into(), "local".into());
            env
        };
        let remote = BTreeMap::from([
            (crate::agent::REMOTE_ENV_POLICY_KEY.to_owned(), "1".to_owned()),
            ("OWN".to_owned(), "x".to_owned()),
        ]);
        let base = || {
            BTreeMap::from([
                ("HOME".to_owned(), "/home/u".to_owned()),
                ("SHELL".to_owned(), "/bin/zsh".to_owned()),
                ("OWN".to_owned(), "base".to_owned()),
            ])
        };
        let env = super::probe_env(&remote, base, overlay);
        assert_eq!(
            env,
            BTreeMap::from([
                ("HOME".to_owned(), "/home/u".to_owned()),
                ("OWN".to_owned(), "x".to_owned()),
                ("SHELL".to_owned(), "/bin/zsh".to_owned()),
            ]),
            "the fixed remote base (so ~/.gitconfig is seen), the launch's own env over it"
        );
        let local = BTreeMap::from([("OWN".to_owned(), "x".to_owned())]);
        let env = super::probe_env(&local, base, overlay);
        assert!(env.contains_key("VAULT_SECRET"));
        assert!(!env.contains_key("SHELL"), "a local launch takes its env from `local`");

        // The real remote base carries HOME when the daemon has one.
        if std::env::var_os("HOME").is_some() {
            assert!(super::remote_base().contains_key("HOME"));
        }
    }
}

/// Whether anything but the chat (`tx`, its own) holds an inbound sender.
fn producers_live(tx: &mpsc::Sender<Inbound>) -> bool {
    tx.strong_count() > 1
}

/// Recheck for a closed chat's agent sender dropping (no event says it);
/// only during a kill's exit.
const PRODUCERS_RECHECK: std::time::Duration = std::time::Duration::from_millis(100);

/// Next inbound item, or None: hub closing, or chat closed with nothing queued
/// and only `own` left (#41081 F1 F2).
async fn next_inbound(
    rx: &mut mpsc::Receiver<Inbound>,
    stop: &tokio_util::sync::CancellationToken,
    closed: &mut tokio::sync::watch::Receiver<bool>,
    own: &mpsc::WeakSender<Inbound>,
) -> Option<Inbound> {
    loop {
        let is_closed = *closed.borrow_and_update();
        // The chat's own sender counts as one; with the chat gone it counts none.
        if is_closed && rx.is_empty() && own.strong_count() <= 1 {
            return None;
        }
        let recheck = async {
            if is_closed {
                tokio::time::sleep(PRODUCERS_RECHECK).await;
            } else {
                std::future::pending::<()>().await;
            }
        };
        tokio::select! {
            biased;
            item = rx.recv() => return item,
            () = stop.cancelled() => return None,
            changed = closed.changed() => {
                if changed.is_err() {
                    return None;
                }
            }
            () = recheck => {}
        }
    }
}

impl Hub {
    /// "Fork first" (`fork_risky.rs`): checks the app's copy (`carried`) against the
    /// offer, logs `fork_checkpoint`; needs a waiting, offered, allowed prompt.
    pub(crate) fn fork_checkpoint(
        &self,
        session: &Session,
        permission_id: &str,
        option: Option<&str>,
        carried: &Value,
    ) -> Result<Value, RpcError> {
        let request = {
            let state = session.permissions.lock().unwrap_or_else(|e| e.into_inner());
            state.pending.get(permission_id).map(|p| p.request.clone())
        }
        .ok_or_else(|| RpcError::invalid_params("that request no longer waits"))?;
        let options = request["options"].as_array().map_or(&[][..], Vec::as_slice);
        if !option.and_then(|o| option_kind(options, o)).is_some_and(|k| k.starts_with("allow")) {
            return Err(RpcError::invalid_params("forkCheckpoint goes with an allow"));
        }
        let offer = crate::fork_risky::offer_here(&request, permission_id).ok_or_else(|| {
            RpcError::invalid_params(
                "no fork offer for this request (cloud.autoCloud off, not a Cloud machine, or not a risky step)",
            )
        })?;
        let record = crate::fork_risky::checkpoint(&offer, permission_id, carried)
            .map_err(RpcError::invalid_params)?;
        tracing::info!(session = %session.id, fork = %record["fork"], ms = %record["forkMs"], "forked before a risky step");
        self.append(session, "mux", "fork_checkpoint", record.clone());
        Ok(record)
    }
}
