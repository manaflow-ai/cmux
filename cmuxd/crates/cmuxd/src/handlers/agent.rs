use crate::runtime::DaemonRuntime;
use cmuxd_agent::{AgentStartSpec, McpServerSpec};
use cmuxd_kernel::KernelCommand;
use cmuxd_proto::{
    AgentKind, AgentSessionId, ErrorEnvelope, MethodSpec, PermissionDecision, TabId,
};
use cmuxd_rpc::RpcRouter;
use serde::Deserialize;
use serde_json::json;
use std::sync::Arc;

#[derive(Deserialize)]
struct StartAgentParams {
    #[serde(default = "default_agent_kind")]
    kind: AgentKind,
    #[serde(default = "default_agent_title")]
    title: String,
    #[serde(default = "default_cwd")]
    cwd: String,
    #[serde(default)]
    command: Option<String>,
    #[serde(default)]
    args: Vec<String>,
    #[serde(default)]
    model: Option<String>,
    #[serde(default)]
    effort: Option<String>,
    #[serde(default)]
    permission_mode: Option<String>,
    #[serde(default)]
    external_session_id: Option<String>,
    #[serde(default)]
    workspace_id: Option<String>,
    #[serde(default)]
    mcp_servers: Vec<McpServerSpec>,
    #[serde(default)]
    sandbox_enabled: bool,
    #[serde(default)]
    tab_id: Option<TabId>,
}

fn default_agent_kind() -> AgentKind {
    AgentKind::Mock
}

fn default_agent_title() -> String {
    "agent".to_string()
}

fn default_cwd() -> String {
    std::env::current_dir()
        .map(|p| p.display().to_string())
        .unwrap_or_else(|_| "/tmp".to_string())
}

#[derive(Deserialize)]
struct SendAgentParams {
    session_id: AgentSessionId,
    prompt: String,
}

#[derive(Deserialize)]
struct ApproveAgentParams {
    session_id: AgentSessionId,
    request_id: String,
    #[serde(default = "default_allow")]
    decision: PermissionDecision,
}

fn default_allow() -> PermissionDecision {
    PermissionDecision::Allow
}

#[derive(Deserialize)]
struct TargetAgentParams {
    session_id: AgentSessionId,
}

#[derive(Deserialize)]
struct RenameAgentParams {
    session_id: AgentSessionId,
    title: String,
}

#[derive(Deserialize)]
struct ArchiveAgentParams {
    session_id: AgentSessionId,
    #[serde(default = "default_true")]
    archived: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Deserialize)]
struct DeleteAgentParams {
    session_id: AgentSessionId,
    #[serde(default)]
    purge: bool,
}

#[derive(Deserialize)]
struct ConfigAgentParams {
    session_id: AgentSessionId,
    #[serde(default)]
    model: Option<String>,
    #[serde(default)]
    effort: Option<String>,
    #[serde(default)]
    permission_mode: Option<String>,
}

#[derive(Deserialize, Default)]
struct SearchAgentParams {
    #[serde(default)]
    query: String,
    #[serde(default = "default_limit")]
    limit: usize,
}

fn default_limit() -> usize {
    50
}

#[derive(Deserialize)]
struct TranscriptParams {
    session_id: AgentSessionId,
    #[serde(default)]
    after_seq: u64,
}

#[derive(Deserialize, Default)]
struct EmptyParams {}

pub fn register(router: &mut RpcRouter, rt: Arc<DaemonRuntime>) {
    register_core(router, Arc::clone(&rt));
    register_manage(router, rt);
}

fn register_core(router: &mut RpcRouter, rt: Arc<DaemonRuntime>) {
    let rt_st = Arc::clone(&rt);
    router.register_typed(
        "agent.start",
        MethodSpec::new(
            "agent.start",
            "agent",
            "Start a managed ACP / Claude Code / Codex / Mock agent session",
            json!({
                "type": "object",
                "properties": {
                    "kind": { "enum": ["acp_stdio", "claude_code", "codex", "mock"] },
                    "title": { "type": "string" },
                    "cwd": { "type": "string" },
                    "command": { "type": "string" },
                    "model": { "type": "string" },
                    "effort": { "type": "string" },
                    "permission_mode": { "type": "string" },
                    "external_session_id": { "type": "string" }
                }
            }),
        ),
        move |_ctx, p: StartAgentParams| {
            let rt = Arc::clone(&rt_st);
            async move {
                let status = rt
                    .agents
                    .start_session(AgentStartSpec {
                        session_id: AgentSessionId::new(""),
                        kind: p.kind,
                        title: p.title.clone(),
                        cwd: p.cwd.clone(),
                        command: p.command,
                        args: p.args,
                        env: vec![],
                        model: p.model,
                        effort: p.effort,
                        permission_mode: p.permission_mode,
                        external_session_id: p.external_session_id,
                        workspace_id: p.workspace_id,
                        mcp_servers: p.mcp_servers,
                        sandbox_enabled: p.sandbox_enabled,
                    })
                    .map_err(ErrorEnvelope::internal)?;
                let _ = rt.apply_command(KernelCommand::RegisterAgent {
                    session_id: Some(status.session_id.clone()),
                    kind: p.kind,
                    tab_id: p.tab_id,
                    title: p.title,
                    cwd: p.cwd,
                })?;
                Ok(json!(status))
            }
        },
    );

    let rt_sd = Arc::clone(&rt);
    router.register_typed(
        "agent.send",
        MethodSpec::new(
            "agent.send",
            "agent",
            "Queue a prompt turn on an agent session",
            json!({ "type": "object", "required": ["session_id", "prompt"] }),
        ),
        move |_ctx, p: SendAgentParams| {
            let rt = Arc::clone(&rt_sd);
            async move {
                let turn_id = rt
                    .agents
                    .send_prompt(&p.session_id, p.prompt)
                    .map_err(ErrorEnvelope::not_found)?;
                let _ = rt.apply_command(KernelCommand::UpdateAgentStatus {
                    session_id: p.session_id.clone(),
                    status: "running".into(),
                });
                Ok(json!({ "session_id": p.session_id, "turn_id": turn_id }))
            }
        },
    );

    let rt_ap = Arc::clone(&rt);
    router.register_typed(
        "agent.approve",
        MethodSpec::new(
            "agent.approve",
            "agent",
            "Approve or deny a pending agent tool permission request",
            json!({ "type": "object", "required": ["session_id", "request_id"] }),
        ),
        move |_ctx, p: ApproveAgentParams| {
            let rt = Arc::clone(&rt_ap);
            async move {
                rt.agents
                    .resolve_permission(&p.session_id, p.request_id.clone(), p.decision)
                    .map_err(ErrorEnvelope::not_found)?;
                Ok(json!({
                    "session_id": p.session_id,
                    "request_id": p.request_id,
                    "decision": p.decision
                }))
            }
        },
    );

    let rt_cn = Arc::clone(&rt);
    router.register_typed(
        "agent.cancel",
        MethodSpec::new(
            "agent.cancel",
            "agent",
            "Gracefully interrupt the active turn of an agent session",
            json!({ "type": "object", "required": ["session_id"] }),
        ),
        move |_ctx, p: TargetAgentParams| {
            let rt = Arc::clone(&rt_cn);
            async move {
                let cancelled = rt
                    .agents
                    .cancel_turn(&p.session_id)
                    .map_err(ErrorEnvelope::not_found)?;
                Ok(json!({ "session_id": p.session_id, "cancelled": cancelled }))
            }
        },
    );

    let rt_ss = Arc::clone(&rt);
    router.register_typed(
        "agent.status",
        MethodSpec::new(
            "agent.status",
            "agent",
            "Query status of one agent session",
            json!({ "type": "object", "required": ["session_id"] }),
        ),
        move |_ctx, p: TargetAgentParams| {
            let rt = Arc::clone(&rt_ss);
            async move {
                let st = rt
                    .agents
                    .status(&p.session_id)
                    .map_err(ErrorEnvelope::not_found)?;
                Ok(json!(st))
            }
        },
    );

    let rt_ls = Arc::clone(&rt);
    router.register_typed(
        "agent.list",
        MethodSpec::new(
            "agent.list",
            "agent",
            "List all managed agent sessions",
            json!({}),
        ),
        move |_ctx, _: EmptyParams| {
            let rt = Arc::clone(&rt_ls);
            async move { Ok(json!({ "sessions": rt.agents.list_sessions() })) }
        },
    );

    let rt_tr = Arc::clone(&rt);
    router.register_typed(
        "agent.transcript",
        MethodSpec::new(
            "agent.transcript",
            "agent",
            "Fetch structured agent transcript entries strictly after `after_seq`",
            json!({ "type": "object", "required": ["session_id"] }),
        ),
        move |_ctx, p: TranscriptParams| {
            let rt = Arc::clone(&rt_tr);
            async move {
                let entries = rt
                    .agents
                    .transcript_after(&p.session_id, p.after_seq)
                    .map_err(ErrorEnvelope::not_found)?;
                Ok(json!({ "session_id": p.session_id, "entries": entries }))
            }
        },
    );
}

fn register_manage(router: &mut RpcRouter, rt: Arc<DaemonRuntime>) {
    let rt_rn = Arc::clone(&rt);
    router.register_typed(
        "agent.rename",
        MethodSpec::new(
            "agent.rename",
            "agent",
            "Durably rename an agent session",
            json!({ "type": "object", "required": ["session_id", "title"] }),
        ),
        move |_ctx, p: RenameAgentParams| {
            let rt = Arc::clone(&rt_rn);
            async move {
                let st = rt
                    .agents
                    .rename_session(&p.session_id, p.title.clone())
                    .map_err(ErrorEnvelope::not_found)?;
                let _ = rt.apply_command(KernelCommand::RenameAgent {
                    session_id: p.session_id,
                    title: p.title,
                });
                Ok(json!(st))
            }
        },
    );

    let rt_cfg = Arc::clone(&rt);
    router.register_typed(
        "agent.config",
        MethodSpec::new(
            "agent.config",
            "agent",
            "Update model, effort, or permission mode on an agent session",
            json!({ "type": "object", "required": ["session_id"] }),
        ),
        move |_ctx, p: ConfigAgentParams| {
            let rt = Arc::clone(&rt_cfg);
            async move {
                let st = rt
                    .agents
                    .update_config(&p.session_id, p.model, p.effort, p.permission_mode)
                    .map_err(ErrorEnvelope::not_found)?;
                Ok(json!(st))
            }
        },
    );

    let rt_ar = Arc::clone(&rt);
    router.register_typed(
        "agent.archive",
        MethodSpec::new(
            "agent.archive",
            "agent",
            "Archive or unarchive an agent session",
            json!({ "type": "object", "required": ["session_id"] }),
        ),
        move |_ctx, p: ArchiveAgentParams| {
            let rt = Arc::clone(&rt_ar);
            async move {
                let st = rt
                    .agents
                    .set_archived(&p.session_id, p.archived)
                    .map_err(ErrorEnvelope::not_found)?;
                Ok(json!(st))
            }
        },
    );

    let rt_del = Arc::clone(&rt);
    router.register_typed(
        "agent.delete",
        MethodSpec::new(
            "agent.delete",
            "agent",
            "Stop and optionally purge an agent session",
            json!({ "type": "object", "required": ["session_id"] }),
        ),
        move |_ctx, p: DeleteAgentParams| {
            let rt = Arc::clone(&rt_del);
            async move {
                let deleted = rt
                    .agents
                    .delete_session(&p.session_id, p.purge)
                    .map_err(ErrorEnvelope::internal)?;
                Ok(json!({ "session_id": p.session_id, "deleted": deleted, "purged": p.purge }))
            }
        },
    );

    let rt_sr = Arc::clone(&rt);
    router.register_typed(
        "agent.search",
        MethodSpec::new(
            "agent.search",
            "agent",
            "Full-text search across persisted agent chat titles, cwds, and transcripts",
            json!({ "type": "object", "properties": { "query": { "type": "string" }, "limit": { "type": "integer" } } }),
        ),
        move |_ctx, p: SearchAgentParams| {
            let rt = Arc::clone(&rt_sr);
            async move {
                let hits = rt.agents.search_sessions(&p.query, p.limit);
                Ok(json!({ "query": p.query, "hits": hits }))
            }
        },
    );

    // Compatible `_acpmux/*` method bridge replacing v1 acpmux daemon endpoints
    router.register_alias(
        "_acpmux/list",
        "agent.list",
        "acpmux compat alias for agent.list",
    );
    router.register_alias(
        "_acpmux/start",
        "agent.start",
        "acpmux compat alias for agent.start",
    );
    router.register_alias(
        "_acpmux/send",
        "agent.send",
        "acpmux compat alias for agent.send",
    );
    router.register_alias(
        "_acpmux/cancel",
        "agent.cancel",
        "acpmux compat alias for agent.cancel",
    );
    router.register_alias(
        "_acpmux/transcript",
        "agent.transcript",
        "acpmux compat alias for agent.transcript",
    );
    router.register_alias(
        "_acpmux/search",
        "agent.search",
        "acpmux compat alias for agent.search",
    );
}
