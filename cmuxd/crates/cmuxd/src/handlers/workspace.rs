use crate::runtime::DaemonRuntime;
use cmuxd_kernel::KernelCommand;
use cmuxd_proto::{KernelEvent, MethodSpec, WorkspaceId};
use cmuxd_rpc::RpcRouter;
use serde::Deserialize;
use serde_json::json;
use std::sync::Arc;

#[derive(Deserialize, Default)]
struct CreateWorkspaceParams {
    #[serde(default = "default_ws_title")]
    title: String,
    #[serde(default = "default_cwd")]
    cwd: String,
}

fn default_ws_title() -> String {
    "workspace".to_string()
}

fn default_cwd() -> String {
    std::env::current_dir()
        .map(|p| p.display().to_string())
        .unwrap_or_else(|_| "/tmp".to_string())
}

#[derive(Deserialize, Default)]
struct EmptyParams {}

#[derive(Deserialize)]
struct WorkspaceTargetParams {
    workspace_id: WorkspaceId,
}

pub fn register(router: &mut RpcRouter, rt: Arc<DaemonRuntime>) {
    let rt_c = Arc::clone(&rt);
    router.register_typed(
        "workspace.create",
        MethodSpec::new(
            "workspace.create",
            "workspace",
            "Create a workspace with an initial screen and pane",
            json!({
                "type": "object",
                "properties": {
                    "title": { "type": "string" },
                    "cwd": { "type": "string" }
                }
            }),
        ),
        move |_ctx, p: CreateWorkspaceParams| {
            let rt = Arc::clone(&rt_c);
            async move {
                let evs = rt.apply_command(KernelCommand::CreateWorkspace {
                    title: p.title,
                    cwd: p.cwd,
                })?;
                if let Some(rec) = evs.first()
                    && let KernelEvent::WorkspaceCreated {
                        workspace_id,
                        screen_id,
                        pane_id,
                        title,
                        cwd,
                    } = &rec.event
                {
                    return Ok(json!({
                        "workspace_id": workspace_id,
                        "screen_id": screen_id,
                        "pane_id": pane_id,
                        "title": title,
                        "cwd": cwd,
                        "seq": rec.seq.as_u64()
                    }));
                }
                Ok(json!({ "events": evs }))
            }
        },
    );

    let rt_l = Arc::clone(&rt);
    router.register_typed(
        "workspace.list",
        MethodSpec::new(
            "workspace.list",
            "workspace",
            "List all workspaces",
            json!({}),
        ),
        move |_ctx, _: EmptyParams| {
            let rt = Arc::clone(&rt_l);
            async move {
                let store = rt.kernel.lock().unwrap();
                let list: Vec<_> = store
                    .state
                    .workspace_order
                    .iter()
                    .filter_map(|id| store.state.workspaces.get(id))
                    .cloned()
                    .collect();
                Ok(json!({
                    "active_workspace": store.state.active_workspace,
                    "workspaces": list
                }))
            }
        },
    );

    let rt_f = Arc::clone(&rt);
    router.register_typed(
        "workspace.focus",
        MethodSpec::new(
            "workspace.focus",
            "workspace",
            "Focus a workspace by ID",
            json!({ "type": "object", "required": ["workspace_id"] }),
        ),
        move |_ctx, p: WorkspaceTargetParams| {
            let rt = Arc::clone(&rt_f);
            async move {
                let evs = rt.apply_command(KernelCommand::FocusWorkspace {
                    workspace_id: p.workspace_id.clone(),
                })?;
                Ok(json!({
                    "workspace_id": p.workspace_id,
                    "seq": evs.last().map(|e| e.seq.as_u64()).unwrap_or(0)
                }))
            }
        },
    );

    let rt_x = Arc::clone(&rt);
    router.register_typed(
        "workspace.close",
        MethodSpec::new(
            "workspace.close",
            "workspace",
            "Close a workspace and its panes/tabs",
            json!({ "type": "object", "required": ["workspace_id"] }),
        ),
        move |_ctx, p: WorkspaceTargetParams| {
            let rt = Arc::clone(&rt_x);
            async move {
                let evs = rt.apply_command(KernelCommand::CloseWorkspace {
                    workspace_id: p.workspace_id.clone(),
                })?;
                Ok(json!({
                    "closed": p.workspace_id,
                    "seq": evs.last().map(|e| e.seq.as_u64()).unwrap_or(0)
                }))
            }
        },
    );

    // v1 CLI compatibility aliases
    router.register_alias(
        "list-workspaces",
        "workspace.list",
        "v1 compat alias for workspace.list",
    );
    router.register_alias(
        "new-workspace",
        "workspace.create",
        "v1 compat alias for workspace.create",
    );
}
