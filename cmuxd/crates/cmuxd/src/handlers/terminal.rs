use crate::runtime::DaemonRuntime;
use cmuxd_kernel::KernelCommand;
use cmuxd_proto::{ErrorEnvelope, MethodSpec, TabId, TerminalId};
use cmuxd_rpc::RpcRouter;
use cmuxd_term::PtySpawnSpec;
use serde::Deserialize;
use serde_json::json;
use std::sync::Arc;

#[derive(Deserialize, Default)]
struct SpawnTerminalParams {
    #[serde(default)]
    program: Option<String>,
    #[serde(default)]
    args: Vec<String>,
    #[serde(default)]
    cwd: Option<String>,
    #[serde(default = "default_cols")]
    cols: u16,
    #[serde(default = "default_rows")]
    rows: u16,
    #[serde(default)]
    tab_id: Option<TabId>,
}

fn default_cols() -> u16 {
    80
}

fn default_rows() -> u16 {
    24
}

#[derive(Deserialize)]
struct WriteTerminalParams {
    terminal_id: TerminalId,
    data: String,
}

#[derive(Deserialize)]
struct ReadTerminalParams {
    terminal_id: TerminalId,
    #[serde(default = "default_read_bytes")]
    max_bytes: usize,
}

fn default_read_bytes() -> usize {
    16_384
}

#[derive(Deserialize)]
struct ResizeTerminalParams {
    terminal_id: TerminalId,
    cols: u16,
    rows: u16,
}

#[derive(Deserialize)]
struct TargetTerminalParams {
    terminal_id: TerminalId,
}

#[derive(Deserialize, Default)]
struct EmptyParams {}

pub fn register(router: &mut RpcRouter, rt: Arc<DaemonRuntime>) {
    let rt_sp = Arc::clone(&rt);
    router.register_typed(
        "terminal.spawn",
        MethodSpec::new(
            "terminal.spawn",
            "terminal",
            "Spawn a real POSIX PTY terminal session",
            json!({
                "type": "object",
                "properties": {
                    "program": { "type": "string" },
                    "args": { "type": "array", "items": { "type": "string" } },
                    "cwd": { "type": "string" },
                    "cols": { "type": "integer" },
                    "rows": { "type": "integer" },
                    "tab_id": { "type": "string" }
                }
            }),
        ),
        move |_ctx, p: SpawnTerminalParams| {
            let rt = Arc::clone(&rt_sp);
            async move {
                let mut spec = PtySpawnSpec::default();
                if let Some(prog) = p.program {
                    spec.program = prog;
                }
                spec.args = p.args;
                let cwd_str = p
                    .cwd
                    .clone()
                    .or_else(|| {
                        std::env::current_dir()
                            .ok()
                            .map(|d| d.display().to_string())
                    })
                    .unwrap_or_else(|| "/tmp".to_string());
                spec.cwd = Some(cwd_str.clone());
                spec.cols = p.cols.max(1);
                spec.rows = p.rows.max(1);

                let info = rt
                    .terminals
                    .spawn(None, spec)
                    .map_err(|e| ErrorEnvelope::internal(e.to_string()))?;
                let _ = rt.apply_command(KernelCommand::BindTerminal {
                    terminal_id: Some(info.terminal_id.clone()),
                    tab_id: p.tab_id,
                    cwd: cwd_str,
                    cols: info.cols,
                    rows: info.rows,
                })?;
                Ok(json!(info))
            }
        },
    );

    let rt_w = Arc::clone(&rt);
    router.register_typed(
        "terminal.write",
        MethodSpec::new(
            "terminal.write",
            "terminal",
            "Write UTF-8 text bytes into a live terminal PTY",
            json!({ "type": "object", "required": ["terminal_id", "data"] }),
        ),
        move |_ctx, p: WriteTerminalParams| {
            let rt = Arc::clone(&rt_w);
            async move {
                let bytes = p.data.as_bytes();
                rt.terminals
                    .write(&p.terminal_id, bytes)
                    .map_err(|e| ErrorEnvelope::not_found(e.to_string()))?;
                Ok(json!({ "terminal_id": p.terminal_id, "bytes_written": bytes.len() }))
            }
        },
    );

    let rt_r = Arc::clone(&rt);
    router.register_typed(
        "terminal.read",
        MethodSpec::new(
            "terminal.read",
            "terminal",
            "Read recent output bytes from a terminal's bounded ring buffer",
            json!({ "type": "object", "required": ["terminal_id"] }),
        ),
        move |_ctx, p: ReadTerminalParams| {
            let rt = Arc::clone(&rt_r);
            async move {
                let bytes = rt
                    .terminals
                    .read_tail_bytes(&p.terminal_id, p.max_bytes)
                    .map_err(|e| ErrorEnvelope::not_found(e.to_string()))?;
                let text = String::from_utf8_lossy(&bytes).into_owned();
                Ok(json!({
                    "terminal_id": p.terminal_id,
                    "bytes": bytes.len(),
                    "text": text
                }))
            }
        },
    );

    let rt_sz = Arc::clone(&rt);
    router.register_typed(
        "terminal.resize",
        MethodSpec::new(
            "terminal.resize",
            "terminal",
            "Resize a terminal PTY and deliver SIGWINCH",
            json!({ "type": "object", "required": ["terminal_id", "cols", "rows"] }),
        ),
        move |_ctx, p: ResizeTerminalParams| {
            let rt = Arc::clone(&rt_sz);
            async move {
                rt.terminals
                    .resize(&p.terminal_id, p.cols, p.rows)
                    .map_err(|e| ErrorEnvelope::not_found(e.to_string()))?;
                Ok(json!({ "terminal_id": p.terminal_id, "cols": p.cols, "rows": p.rows }))
            }
        },
    );

    let rt_sn = Arc::clone(&rt);
    router.register_typed(
        "terminal.snapshot",
        MethodSpec::new(
            "terminal.snapshot",
            "terminal",
            "Capture current rendered screen lines and cursor metadata",
            json!({ "type": "object", "required": ["terminal_id"] }),
        ),
        move |_ctx, p: TargetTerminalParams| {
            let rt = Arc::clone(&rt_sn);
            async move {
                let snap = rt
                    .terminals
                    .snapshot(&p.terminal_id)
                    .map_err(|e| ErrorEnvelope::not_found(e.to_string()))?;
                Ok(json!(snap))
            }
        },
    );

    let rt_cl = Arc::clone(&rt);
    router.register_typed(
        "terminal.close",
        MethodSpec::new(
            "terminal.close",
            "terminal",
            "Terminate and reap a live terminal PTY",
            json!({ "type": "object", "required": ["terminal_id"] }),
        ),
        move |_ctx, p: TargetTerminalParams| {
            let rt = Arc::clone(&rt_cl);
            async move {
                let exit_code = rt
                    .terminals
                    .close(&p.terminal_id)
                    .map_err(|e| ErrorEnvelope::not_found(e.to_string()))?;
                let _ = rt.apply_command(KernelCommand::CloseTerminal {
                    terminal_id: p.terminal_id.clone(),
                    exit_code,
                });
                Ok(json!({ "terminal_id": p.terminal_id, "exit_code": exit_code }))
            }
        },
    );

    let rt_ls = Arc::clone(&rt);
    router.register_typed(
        "terminal.list",
        MethodSpec::new(
            "terminal.list",
            "terminal",
            "List active terminals",
            json!({}),
        ),
        move |_ctx, _: EmptyParams| {
            let rt = Arc::clone(&rt_ls);
            async move { Ok(json!({ "terminals": rt.terminals.list() })) }
        },
    );

    let rt_dl = Arc::clone(&rt);
    router.register_typed(
        "terminal.delta",
        MethodSpec::new(
            "terminal.delta",
            "terminal",
            "Capture incremental dirty-row delta snapshot and cursor/mode state",
            json!({ "type": "object", "required": ["terminal_id"] }),
        ),
        move |_ctx, p: TargetTerminalParams| {
            let rt = Arc::clone(&rt_dl);
            async move {
                let delta = rt
                    .terminals
                    .delta_snapshot(&p.terminal_id)
                    .map_err(|e| ErrorEnvelope::not_found(e.to_string()))?;
                Ok(json!(delta))
            }
        },
    );

    let rt_md = Arc::clone(&rt);
    router.register_typed(
        "terminal.modes",
        MethodSpec::new(
            "terminal.modes",
            "terminal",
            "Query active terminal modes (alt-screen, mouse, bracketed paste, kitty keyboard)",
            json!({ "type": "object", "required": ["terminal_id"] }),
        ),
        move |_ctx, p: TargetTerminalParams| {
            let rt = Arc::clone(&rt_md);
            async move {
                let modes = rt
                    .terminals
                    .modes(&p.terminal_id)
                    .map_err(|e| ErrorEnvelope::not_found(e.to_string()))?;
                Ok(json!({ "terminal_id": p.terminal_id, "modes": modes }))
            }
        },
    );

    let rt_osc = Arc::clone(&rt);
    router.register_typed(
        "terminal.osc",
        MethodSpec::new(
            "terminal.osc",
            "terminal",
            "Query tracked OSC metadata (title, CWD, notifications, clipboard, OSC 133 exit)",
            json!({ "type": "object", "required": ["terminal_id"] }),
        ),
        move |_ctx, p: TargetTerminalParams| {
            let rt = Arc::clone(&rt_osc);
            async move {
                let osc = rt
                    .terminals
                    .osc_state(&p.terminal_id)
                    .map_err(|e| ErrorEnvelope::not_found(e.to_string()))?;
                Ok(json!({ "terminal_id": p.terminal_id, "osc": osc }))
            }
        },
    );

    let rt_rep = Arc::clone(&rt);
    router.register_typed(
        "terminal.replay",
        MethodSpec::new(
            "terminal.replay",
            "terminal",
            "Export base64 VT replay state and scrollback tail for reconnecting clients",
            json!({ "type": "object", "required": ["terminal_id"] }),
        ),
        move |_ctx, p: ReadTerminalParams| {
            let rt = Arc::clone(&rt_rep);
            async move {
                let (bytes, offset) = rt
                    .terminals
                    .vt_replay_bytes(&p.terminal_id, p.max_bytes.max(64 * 1024))
                    .map_err(|e| ErrorEnvelope::not_found(e.to_string()))?;
                let scrollback = rt
                    .terminals
                    .scrollback_tail(&p.terminal_id, 200)
                    .unwrap_or_default();
                Ok(json!({
                    "terminal_id": p.terminal_id,
                    "offset": offset,
                    "replay_bytes": bytes.len(),
                    "replay_text": String::from_utf8_lossy(&bytes),
                    "scrollback_tail": scrollback
                }))
            }
        },
    );

    router.register_alias(
        "send",
        "terminal.write",
        "v1 compat alias for terminal.write",
    );
}
