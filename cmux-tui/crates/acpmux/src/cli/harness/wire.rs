//! Owns the harness doctor JSON-RPC wire and private temporary folder.

use super::*;

pub(crate) struct Wire {
    pub(crate) stdin: tokio::process::ChildStdin,
    pub(crate) lines: tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    pub(crate) next: i64,
    pub(crate) reply: String,
    pub(crate) noise: usize,
    /// A `codex app-server` profile: the hub's own bridge (`codex_app_server`) turns ACP into
    /// app-server lines and back, as a real start does (`agent.rs`), so the doctor speaks ACP to it.
    pub(crate) codex: Option<std::sync::Arc<crate::codex_app_server::Translator>>,
    /// ACP messages the bridge produced that the doctor has not read yet.
    pub(crate) inbox: std::collections::VecDeque<Value>,
}

impl Wire {
    /// A wire on a harness's pipes; a Codex app-server profile gets the bridge, whose
    /// app-server `initialize` goes out first, as at a real spawn.
    pub(crate) async fn new(
        stdin: tokio::process::ChildStdin,
        stdout: tokio::process::ChildStdout,
        codex: Option<std::sync::Arc<crate::codex_app_server::Translator>>,
    ) -> Result<Self, String> {
        let mut wire = Self {
            stdin,
            lines: BufReader::new(stdout).lines(),
            next: 1,
            reply: String::new(),
            noise: 0,
            codex,
            inbox: std::collections::VecDeque::new(),
        };
        if let Some(tr) = wire.codex.clone() {
            let first = crate::codex_app_server::split(tr.start());
            wire.route(first).await?;
        }
        Ok(wire)
    }

    async fn write_line(&mut self, msg: &Value) -> Result<(), String> {
        let mut line = msg.to_string();
        line.push('\n');
        self.stdin
            .write_all(line.as_bytes())
            .await
            .map_err(|e| format!("write to the harness: {e}"))?;
        self.stdin.flush().await.map_err(|e| format!("write to the harness: {e}"))
    }

    /// The bridge's output: lines for the app-server go to it, ACP messages wait to be read.
    async fn route(&mut self, split: crate::codex_app_server::Split) -> Result<(), String> {
        for line in &split.server {
            self.write_line(line).await?;
        }
        self.inbox.extend(split.hub.into_iter().map(crate::codex_app_server::into_value));
        Ok(())
    }

    pub(crate) async fn send(&mut self, msg: Value) -> Result<(), String> {
        match self.codex.clone() {
            Some(tr) => self.route(crate::codex_app_server::split(tr.from_client(&msg))).await,
            None => self.write_line(&msg).await,
        }
    }

    /// The next ACP message (through the bridge for a Codex app-server), None at the
    /// deadline; Err when the harness closed or its pipe failed.
    async fn next_message(
        &mut self,
        deadline: tokio::time::Instant,
        method: &str,
    ) -> Result<Option<Value>, String> {
        loop {
            if let Some(msg) = self.inbox.pop_front() {
                return Ok(Some(msg));
            }
            let line = match tokio::time::timeout_at(deadline, self.lines.next_line()).await {
                Err(_) => return Ok(None),
                Ok(Err(e)) => return Err(format!("read from the harness: {e}")),
                Ok(Ok(None)) => {
                    return Err(format!("the harness exited before it answered {method}"));
                }
                Ok(Ok(Some(line))) => line,
            };
            if line.trim().is_empty() {
                continue;
            }
            let Ok(msg) = serde_json::from_str::<Value>(line.trim()) else {
                self.noise += 1;
                continue;
            };
            match self.codex.clone() {
                Some(tr) => {
                    self.route(crate::codex_app_server::split(tr.from_server(&msg))).await?
                }
                None => return Ok(Some(msg)),
            }
        }
    }

    /// One request; answers the harness's own requests (permission asks are
    /// cancelled, anything else is refused) and collects reply text.
    pub(crate) async fn call(
        &mut self,
        method: &str,
        params: Value,
        limit: Duration,
    ) -> Result<Value, String> {
        let id = self.next;
        self.next += 1;
        self.send(json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params})).await?;
        let deadline = tokio::time::Instant::now() + limit;
        loop {
            let Some(msg) = self.next_message(deadline, method).await? else {
                return Err(format!("no answer to {method} in {} s", limit.as_secs()));
            };
            let incoming = msg.get("method").and_then(Value::as_str).map(str::to_owned);
            match (msg.get("id").cloned(), incoming.as_deref()) {
                (Some(rid), Some("session/request_permission")) => {
                    let answer = json!({"outcome": {"outcome": "cancelled"}});
                    self.send(json!({"jsonrpc": "2.0", "id": rid, "result": answer})).await?;
                }
                (Some(rid), Some(_)) => {
                    let error = json!({"code": -32601, "message": "cmux harness doctor and login do not serve this method"});
                    self.send(json!({"jsonrpc": "2.0", "id": rid, "error": error})).await?;
                }
                (None, Some("session/update")) => {
                    let update = msg.pointer("/params/update");
                    let kind = update.and_then(|u| u.get("sessionUpdate")).and_then(Value::as_str);
                    if kind == Some("agent_message_chunk")
                        && let Some(text) =
                            update.and_then(|u| u.pointer("/content/text")).and_then(Value::as_str)
                    {
                        self.reply.push_str(text);
                    }
                }
                (Some(rid), None) if rid == json!(id) => {
                    if let Some(e) = msg.get("error") {
                        let code = e.get("code").and_then(Value::as_i64).unwrap_or(0);
                        let message = e.get("message").and_then(Value::as_str).unwrap_or("error");
                        return Err(format!("{method} failed ({code}): {message}"));
                    }
                    return Ok(msg.get("result").cloned().unwrap_or(Value::Null));
                }
                _ => {}
            }
        }
    }
}

/// A private temp folder, removed on drop.
pub(crate) struct TempFolder {
    pub(crate) path: PathBuf,
}

impl TempFolder {
    #[cfg(unix)]
    pub(crate) fn new(id: &str) -> std::io::Result<Self> {
        use std::os::unix::fs::DirBuilderExt;
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.subsec_nanos())
            .unwrap_or(0);
        let path = std::env::temp_dir()
            .join(format!("cmux-harness-doctor-{id}-{}-{nanos}", std::process::id()));
        std::fs::DirBuilder::new().mode(0o700).create(&path)?;
        // One folder key for the trust record and the agent: /tmp vs /private/tmp.
        let path = std::fs::canonicalize(&path).unwrap_or(path);
        Ok(Self { path })
    }
    /// Windows: the new folder is made owner-only (`owner_only.rs`).
    #[cfg(not(unix))]
    pub(crate) fn new(id: &str) -> std::io::Result<Self> {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.subsec_nanos())
            .unwrap_or(0);
        let path = std::env::temp_dir()
            .join(format!("cmux-harness-doctor-{id}-{}-{nanos}", std::process::id()));
        // A new folder only (mode 0700 on Unix): never an existing one.
        std::fs::DirBuilder::new().create(&path)?;
        crate::owner_only::restrict(&path)?;
        let path = std::fs::canonicalize(&path).unwrap_or(path);
        Ok(Self { path })
    }
}

impl Drop for TempFolder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}
