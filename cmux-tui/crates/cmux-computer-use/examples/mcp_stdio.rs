//! Measurement-only: cmux Computer Use as a stdio MCP server straight over
//! the Linux desktop (no daemon), for a local cueval run. CU_POLICY_JSON is
//! the PolicyConfig (camelCase), e.g. {"mode": "fullAccess"}.

#[cfg(not(target_os = "linux"))]
fn main() {}

#[cfg(target_os = "linux")]
fn main() {
    use cmux_computer_use::engine::{CallContext, Engine, EngineParts};
    use cmux_computer_use::platform::linux;
    use cmux_computer_use::policy::{OriginKind, PolicyConfig};
    use serde_json::{Value, json};
    use std::io::{BufRead, Write};
    use std::sync::Arc;

    let desktop = linux::open().expect("linux desktop");
    let mut parts = EngineParts::new(desktop);
    if let Ok(p) = std::env::var("CU_POLICY_JSON") {
        parts.config = serde_json::from_str::<PolicyConfig>(&p).expect("CU_POLICY_JSON");
    }
    let engine = Arc::new(Engine::new(parts));
    let ctx = CallContext {
        session: "cueval".into(),
        label: "cueval".into(),
        call_id: None,
        origin: OriginKind::Local,
        tag: None,
    };
    let stdin = std::io::stdin();
    let mut out = std::io::stdout();
    for line in stdin.lock().lines() {
        let Ok(line) = line else { break };
        let Ok(req) = serde_json::from_str::<Value>(&line) else { continue };
        let Some(id) = req.get("id").cloned() else { continue };
        let method = req["method"].as_str().unwrap_or("");
        let result = match method {
            "initialize" => json!({
                "protocolVersion": req["params"]["protocolVersion"].as_str().unwrap_or("2025-06-18"),
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "cmux-computer-use", "version": "local"}
            }),
            "tools/list" => cmux_computer_use::tools::mcp_list(),
            "tools/call" => {
                let name = req["params"]["name"].as_str().unwrap_or("");
                let args = req["params"].get("arguments").cloned().unwrap_or(json!({}));
                engine.call(&ctx, name, &args).to_mcp()
            }
            _ => json!({}),
        };
        let reply = json!({"jsonrpc": "2.0", "id": id, "result": result});
        let _ = writeln!(out, "{reply}");
        let _ = out.flush();
    }
}
