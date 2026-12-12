use crate::runtime::DaemonRuntime;
use cmuxd_kernel::KernelCommand;
use cmuxd_proto::{
    AgentSessionId, ErrorEnvelope, KernelEvent, MethodSpec, PaneId, SplitDirection, SplitPlacement,
    TabId, TabKind, TerminalId,
};
use cmuxd_rpc::RpcRouter;
use serde::Deserialize;
use serde_json::json;
use std::sync::Arc;

#[derive(Deserialize)]
struct SplitPaneParams {
    #[serde(default)]
    pane_id: Option<PaneId>,
    #[serde(default = "default_split_dir")]
    direction: SplitDirection,
    #[serde(default)]
    placement: SplitPlacement,
    #[serde(default = "default_ratio")]
    ratio_bps: u16,
}

fn default_split_dir() -> SplitDirection {
    SplitDirection::Vertical
}

fn default_ratio() -> u16 {
    5_000
}

#[derive(Deserialize)]
struct PaneTargetParams {
    pane_id: PaneId,
}

#[derive(Deserialize, Default)]
struct EmptyParams {}

#[derive(Deserialize)]
struct CreateTabParams {
    #[serde(default)]
    pane_id: Option<PaneId>,
    #[serde(default = "default_tab_kind")]
    kind: TabKind,
    #[serde(default = "default_tab_title")]
    title: String,
    #[serde(default)]
    terminal_id: Option<TerminalId>,
    #[serde(default)]
    agent_session_id: Option<AgentSessionId>,
}

fn default_tab_kind() -> TabKind {
    TabKind::Terminal
}

fn default_tab_title() -> String {
    "tab".to_string()
}

#[derive(Deserialize)]
struct TabTargetParams {
    tab_id: TabId,
}

#[derive(Deserialize, Default)]
struct UndoTabParams {
    #[serde(default)]
    pane_id: Option<PaneId>,
}

pub fn register(router: &mut RpcRouter, rt: Arc<DaemonRuntime>) {
    let rt_sp = Arc::clone(&rt);
    router.register_typed(
        "pane.split",
        MethodSpec::new(
            "pane.split",
            "pane",
            "Split a pane horizontally or vertically",
            json!({
                "type": "object",
                "properties": {
                    "pane_id": { "type": "string" },
                    "direction": { "enum": ["horizontal", "vertical"] },
                    "ratio_bps": { "type": "integer" }
                }
            }),
        ),
        move |_ctx, p: SplitPaneParams| {
            let rt = Arc::clone(&rt_sp);
            async move {
                let target = p
                    .pane_id
                    .or_else(|| rt.lock_kernel().state.active_pane_id())
                    .ok_or_else(|| ErrorEnvelope::not_found("no active pane to split"))?;
                let evs = rt.apply_command(KernelCommand::SplitPane {
                    pane_id: target,
                    direction: p.direction,
                    placement: p.placement,
                    ratio_bps: p.ratio_bps,
                })?;
                if let Some(rec) = evs.first()
                    && let KernelEvent::PaneSplit {
                        workspace_id,
                        screen_id,
                        source_pane_id,
                        new_pane_id,
                        split_id,
                        direction,
                        placement,
                        ratio_bps,
                    } = &rec.event
                {
                    return Ok(json!({
                        "workspace_id": workspace_id,
                        "screen_id": screen_id,
                        "source_pane_id": source_pane_id,
                        "pane_id": new_pane_id,
                        "split_id": split_id,
                        "direction": direction,
                        "placement": placement,
                        "ratio_bps": ratio_bps,
                        "seq": rec.seq.as_u64()
                    }));
                }
                Ok(json!({ "events": evs }))
            }
        },
    );

    let rt_pl = Arc::clone(&rt);
    router.register_typed(
        "pane.list",
        MethodSpec::new("pane.list", "pane", "List all live panes", json!({})),
        move |_ctx, _: EmptyParams| {
            let rt = Arc::clone(&rt_pl);
            async move {
                let store = rt.lock_kernel();
                let panes: Vec<_> = store.state.panes.values().cloned().collect();
                Ok(json!({
                    "active_pane": store.state.active_pane_id(),
                    "panes": panes
                }))
            }
        },
    );

    let rt_pf = Arc::clone(&rt);
    router.register_typed(
        "pane.focus",
        MethodSpec::new(
            "pane.focus",
            "pane",
            "Focus a pane by ID",
            json!({ "type": "object", "required": ["pane_id"] }),
        ),
        move |_ctx, p: PaneTargetParams| {
            let rt = Arc::clone(&rt_pf);
            async move {
                let evs = rt.apply_command(KernelCommand::FocusPane {
                    pane_id: p.pane_id.clone(),
                })?;
                Ok(json!({
                    "pane_id": p.pane_id,
                    "seq": evs.last().map(|e| e.seq.as_u64()).unwrap_or(0)
                }))
            }
        },
    );

    let rt_pc = Arc::clone(&rt);
    router.register_typed(
        "pane.close",
        MethodSpec::new(
            "pane.close",
            "pane",
            "Close a split pane",
            json!({ "type": "object", "required": ["pane_id"] }),
        ),
        move |_ctx, p: PaneTargetParams| {
            let rt = Arc::clone(&rt_pc);
            async move {
                let evs = rt.apply_command(KernelCommand::ClosePane {
                    pane_id: p.pane_id.clone(),
                })?;
                Ok(json!({
                    "closed": p.pane_id,
                    "seq": evs.last().map(|e| e.seq.as_u64()).unwrap_or(0)
                }))
            }
        },
    );

    let rt_tc = Arc::clone(&rt);
    router.register_typed(
        "tab.create",
        MethodSpec::new(
            "tab.create",
            "tab",
            "Create a terminal or agent tab inside a pane",
            json!({
                "type": "object",
                "properties": {
                    "pane_id": { "type": "string" },
                    "kind": { "enum": ["terminal", "agent"] },
                    "title": { "type": "string" }
                }
            }),
        ),
        move |_ctx, p: CreateTabParams| {
            let rt = Arc::clone(&rt_tc);
            async move {
                let target = p
                    .pane_id
                    .or_else(|| rt.lock_kernel().state.active_pane_id())
                    .ok_or_else(|| ErrorEnvelope::not_found("no active pane for new tab"))?;
                let evs = rt.apply_command(KernelCommand::CreateTab {
                    pane_id: target,
                    kind: p.kind,
                    title: p.title,
                    terminal_id: p.terminal_id,
                    agent_session_id: p.agent_session_id,
                })?;
                if let Some(rec) = evs.first()
                    && let KernelEvent::TabCreated {
                        workspace_id,
                        pane_id,
                        tab_id,
                        kind,
                        title,
                        ..
                    } = &rec.event
                {
                    return Ok(json!({
                        "workspace_id": workspace_id,
                        "pane_id": pane_id,
                        "tab_id": tab_id,
                        "kind": kind,
                        "title": title,
                        "seq": rec.seq.as_u64()
                    }));
                }
                Ok(json!({ "events": evs }))
            }
        },
    );

    let rt_tl = Arc::clone(&rt);
    router.register_typed(
        "tab.list",
        MethodSpec::new("tab.list", "tab", "List all tabs", json!({})),
        move |_ctx, _: EmptyParams| {
            let rt = Arc::clone(&rt_tl);
            async move {
                let store = rt.lock_kernel();
                let tabs: Vec<_> = store.state.tabs.values().cloned().collect();
                Ok(json!({ "tabs": tabs }))
            }
        },
    );

    let rt_tx = Arc::clone(&rt);
    router.register_typed(
        "tab.close",
        MethodSpec::new(
            "tab.close",
            "tab",
            "Close a tab and push it onto the undo stack",
            json!({ "type": "object", "required": ["tab_id"] }),
        ),
        move |_ctx, p: TabTargetParams| {
            let rt = Arc::clone(&rt_tx);
            async move {
                let evs = rt.apply_command(KernelCommand::CloseTab {
                    tab_id: p.tab_id.clone(),
                })?;
                Ok(json!({
                    "closed": p.tab_id,
                    "seq": evs.last().map(|e| e.seq.as_u64()).unwrap_or(0)
                }))
            }
        },
    );

    let rt_tu = Arc::clone(&rt);
    router.register_typed(
        "tab.undo",
        MethodSpec::new(
            "tab.undo",
            "tab",
            "Reopen the most recently closed tab",
            json!({}),
        ),
        move |_ctx, p: UndoTabParams| {
            let rt = Arc::clone(&rt_tu);
            async move {
                let evs = rt.apply_command(KernelCommand::UndoCloseTab { pane_id: p.pane_id })?;
                Ok(json!({ "events": evs }))
            }
        },
    );
}
