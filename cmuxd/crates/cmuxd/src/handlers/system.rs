use crate::runtime::{DaemonRuntime, process_rss_bytes};
use cmuxd_proto::{EventSeq, MethodSpec, PROTOCOL_VERSION};
use cmuxd_rpc::RpcRouter;
use serde::Deserialize;
use serde_json::{Value, json};
use std::sync::Arc;

#[derive(Deserialize, Default)]
struct EmptyParams {}

#[derive(Deserialize, Default)]
struct SubscribeParams {
    #[serde(default)]
    after_seq: u64,
}

pub fn register(router: &mut RpcRouter, rt: Arc<DaemonRuntime>) {
    router.register_typed(
        "ping",
        MethodSpec::new("ping", "system", "Liveness probe returning pong", json!({})),
        |_ctx, _: EmptyParams| async move { Ok(json!({ "pong": true })) },
    );

    let rt_id = Arc::clone(&rt);
    router.register_typed(
        "identify",
        MethodSpec::new(
            "identify",
            "system",
            "Identify daemon implementation, protocol version, and socket path",
            json!({}),
        ),
        move |ctx, _: EmptyParams| {
            let rt = Arc::clone(&rt_id);
            async move {
                let head_seq = rt.kernel.lock().unwrap().state.head_seq.as_u64();
                Ok(json!({
                    "daemon": "cmuxd",
                    "version": env!("CARGO_PKG_VERSION"),
                    "protocol_version": PROTOCOL_VERSION,
                    "pid": std::process::id(),
                    "socket_path": rt.socket_path.display().to_string(),
                    "client_id": ctx.client_id.as_str(),
                    "head_seq": head_seq,
                    "capabilities": [
                        "microkernel-v2",
                        "event-sourced-journal",
                        "pty-runtime",
                        "unified-agent-engine",
                        "noise-xx-transport",
                        "schema-catalog"
                    ]
                }))
            }
        },
    );

    let rt_stats = Arc::clone(&rt);
    router.register_typed(
        "daemon.stats",
        MethodSpec::new(
            "daemon.stats",
            "system",
            "Return live RSS, uptime, event_seq, and entity counts",
            json!({}),
        ),
        move |_ctx, _: EmptyParams| {
            let rt = Arc::clone(&rt_stats);
            async move {
                let (workspaces, panes, tabs, event_seq) = {
                    let store = rt.kernel.lock().unwrap();
                    (
                        store.state.workspaces.len(),
                        store.state.panes.len(),
                        store.state.tabs.len(),
                        store.state.head_seq.as_u64(),
                    )
                };
                let terminals = rt.terminals.list().len();
                let agents = rt.agents.list_sessions().len();
                Ok(json!({
                    "daemon": "cmuxd",
                    "version": env!("CARGO_PKG_VERSION"),
                    "protocol_version": PROTOCOL_VERSION,
                    "pid": std::process::id(),
                    "rss_bytes": process_rss_bytes(),
                    "uptime_ms": rt.uptime_ms(),
                    "event_seq": event_seq,
                    "counts": {
                        "workspaces": workspaces,
                        "panes": panes,
                        "tabs": tabs,
                        "terminals": terminals,
                        "agents": agents
                    }
                }))
            }
        },
    );

    let rt_sub = Arc::clone(&rt);
    router.register_typed(
        "events.subscribe",
        MethodSpec::new(
            "events.subscribe",
            "system",
            "Replay kernel events strictly after `after_seq` and return head cursor",
            json!({ "type": "object", "properties": { "after_seq": { "type": "integer" } } }),
        ),
        move |_ctx, p: SubscribeParams| {
            let rt = Arc::clone(&rt_sub);
            async move {
                let slice = rt.events_after(EventSeq(p.after_seq));
                Ok(json!({
                    "after_seq": p.after_seq,
                    "head_seq": slice.head_seq.as_u64(),
                    "truncated": slice.truncated,
                    "events": slice.events
                }))
            }
        },
    );
    router.register_alias(
        "events.replay",
        "events.subscribe",
        "Replay kernel events strictly after `after_seq`",
    );
    router.register_alias("status", "daemon.stats", "Alias for daemon.stats");
}

/// Register `methods.list` after all domain handlers have been mounted.
pub fn register_methods_list(router: &mut RpcRouter) {
    let mut specs = router.catalog().methods;
    specs.push(MethodSpec::new(
        "methods.list",
        "system",
        "Export machine-readable JSON catalog of all registered RPC methods",
        json!({}),
    ));
    let catalog = cmuxd_proto::ProtocolCatalog::new(specs);
    let catalog_val: Value = serde_json::to_value(&catalog).unwrap_or_else(|_| json!({}));

    router.register_typed(
        "methods.list",
        MethodSpec::new(
            "methods.list",
            "system",
            "Export machine-readable JSON catalog of all registered RPC methods",
            json!({}),
        ),
        move |_ctx, _: EmptyParams| {
            let val = catalog_val.clone();
            async move { Ok(val) }
        },
    );
}
