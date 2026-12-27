//! The MCP servers a client gives the Ollama agent in `session/new` (cmux's own tools among them),
//! over stdio: started with the chat, listed once, called by name.

use anyhow::{Result, anyhow, bail};
use cmux_json::{JsonGet as _, JsonSet as _};
use cmux_process::{Command, OwnedChild, Stdio};
use cmux_scope::Scope;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt as _, AsyncWriteExt as _, BufReader};
use tokio::process::{ChildStdin, ChildStdout};
use tokio::sync::{mpsc, oneshot};

// timeout: a server that does not start in this long is left out of the chat.
const START_TIMEOUT: Duration = Duration::from_secs(30);

type Waiting = Arc<Mutex<Option<HashMap<u64, oneshot::Sender<Value>>>>>;

/// A running server. Dropped, its process ends.
struct Server {
    /// To the task that writes: a cancelled call never leaves half a line in the pipe.
    out: mpsc::UnboundedSender<Value>,
    /// `None` once the server's input or output ended: nothing answers any more.
    waiting: Waiting,
    next: AtomicU64,
    _child: OwnedChild,
}

/// One tool of a server, under the name the model calls it by.
pub(super) struct Tool {
    pub name: String,
    pub definition: Value,
    its_name: String,
    server: Arc<Server>,
}

/// A tool's result: its text, and its images in base64.
pub(super) struct Said {
    pub text: String,
    pub images: Vec<String>,
}

impl Tool {
    pub async fn call(&self, arguments: &Value) -> Result<Said> {
        let params = json!({"name": self.its_name, "arguments": arguments});
        let result = self.server.request("tools/call", params).await?;
        let mut said = Said { text: String::new(), images: Vec::new() };
        for part in result.get_array("content") {
            let inner = || part.get("resource")?.get_str("text");
            if let Some(text) = part.get_str("text").or_else(inner) {
                if !said.text.is_empty() {
                    said.text.push('\n');
                }
                said.text.push_str(text);
            } else if part["type"] == "image"
                && let Some(data) = part["data"].as_str()
            {
                said.images.push(data.to_owned());
            }
        }
        if said.text.is_empty() && said.images.is_empty() {
            said.text = match result.get("structuredContent") {
                Some(content) => content.to_string(),
                None => "Done.".into(),
            };
        }
        if result.get_bool("isError") == Some(true) {
            bail!(said.text);
        }
        Ok(said)
    }
}

/// Starts every stdio server of `servers` (ACP's `mcpServers`) and lists its tools. One that does
/// not start is left out, said on stderr.
pub(super) async fn start(servers: &Value, cwd: &Path, tasks: &Scope) -> Vec<Tool> {
    let starts = servers.as_array().into_iter().flatten().map(|entry| async move {
        let name = entry["name"].as_str().unwrap_or("mcp");
        match tokio::time::timeout(START_TIMEOUT, open(name, entry, cwd, tasks)).await {
            Ok(Ok(tools)) => tools,
            Ok(Err(error)) => {
                eprintln!("MCP server {name} did not start: {error}");
                Vec::new()
            }
            Err(_) => {
                eprintln!("MCP server {name} did not start in {} s", START_TIMEOUT.as_secs());
                Vec::new()
            }
        }
    });
    futures_util::future::join_all(starts).await.into_iter().flatten().collect()
}

async fn open(name: &str, entry: &Value, cwd: &Path, tasks: &Scope) -> Result<Vec<Tool>> {
    let program = entry["command"].as_str().ok_or_else(|| anyhow!("it is no stdio server"))?;
    let mut command = Command::new(program);
    command
        .args(entry["args"].as_array().into_iter().flatten().filter_map(Value::as_str))
        .current_dir(cwd)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    for pair in entry["env"].as_array().into_iter().flatten() {
        if let (Some(key), Some(value)) = (pair["name"].as_str(), pair["value"].as_str()) {
            command.env(key, value);
        }
    }
    let mut child = command.spawn_owned()?;
    let (Some(stdin), Some(stdout)) = (child.stdin.take(), child.stdout.take()) else {
        bail!("it has no pipes");
    };
    let (stdin, stdout) = (ChildStdin::from_std(stdin)?, ChildStdout::from_std(stdout)?);
    let (out, writes) = mpsc::unbounded_channel();
    let waiting: Waiting = Arc::new(Mutex::new(Some(HashMap::new())));
    tasks.spawn_named("mcp server requests", send_all(stdin, writes, waiting.clone()));
    tasks.spawn_named("mcp server answers", {
        let (out, waiting) = (out.downgrade(), waiting.clone());
        async move {
            let mut lines = BufReader::new(stdout).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                let Ok(message) = serde_json::from_str::<Value>(&line) else { continue };
                if let Some(method) = message.get_str("method") {
                    // It asks something of its client, which offers it nothing but a ping.
                    let Some(id) = message.get("id") else { continue };
                    let mut answer = json!({"jsonrpc": "2.0", "id": id});
                    if method == "ping" {
                        answer.set("result", json!({}));
                    } else {
                        answer.set("error", json!({"code": -32601, "message": "not supported"}));
                    }
                    let Some(out) = out.upgrade() else { break };
                    let _ = out.send(answer);
                } else if let Some(id) = message.get_u64("id") {
                    let mut waiting = waiting.lock().unwrap_or_else(PoisonError::into_inner);
                    if let Some(asker) = waiting.as_mut().and_then(|all| all.remove(&id)) {
                        let _ = asker.send(message);
                    }
                }
            }
            waiting.lock().unwrap_or_else(PoisonError::into_inner).take();
        }
    });
    let server = Arc::new(Server { out, waiting, next: AtomicU64::new(1), _child: child });
    let hello = json!({
        "protocolVersion": "2025-06-18",
        "capabilities": {},
        "clientInfo": {"name": "cmux-ollama-agent", "version": env!("CARGO_PKG_VERSION")},
    });
    server.request("initialize", hello).await?;
    let _ = server.out.send(json!({"jsonrpc": "2.0", "method": "notifications/initialized"}));
    let mut tools = Vec::new();
    let mut cursor = Value::Null;
    loop {
        let params = if cursor.is_null() { json!({}) } else { json!({"cursor": cursor}) };
        let page = server.request("tools/list", params).await?;
        for tool in page.get_array("tools") {
            let Some(its_name) = tool["name"].as_str() else { continue };
            let called = called(name, its_name);
            tools.push(Tool {
                definition: json!({"type": "function", "function": {
                    "name": called,
                    "description": tool["description"],
                    "parameters": tool["inputSchema"],
                }}),
                name: called,
                its_name: its_name.to_owned(),
                server: server.clone(),
            });
        }
        cursor = page.get("nextCursor").cloned().unwrap_or_default();
        if !cursor.is_string() {
            return Ok(tools);
        }
    }
}

/// The name a model calls `tool` of `server` by.
fn called(server: &str, tool: &str) -> String {
    let named = if tool.starts_with(server) { tool.to_owned() } else { format!("{server}_{tool}") };
    named.chars().map(|c| if c.is_ascii_alphanumeric() || c == '_' { c } else { '_' }).collect()
}

/// Writes each message to the server. One that takes no more input answers nothing either, even
/// with its output still open, so every request that waits ends.
async fn send_all(
    mut stdin: ChildStdin,
    mut writes: mpsc::UnboundedReceiver<Value>,
    waiting: Waiting,
) {
    while let Some(message) = writes.recv().await {
        let line = format!("{message}\n");
        if stdin.write_all(line.as_bytes()).await.is_err() || stdin.flush().await.is_err() {
            waiting.lock().unwrap_or_else(PoisonError::into_inner).take();
            break;
        }
    }
}

/// A request that waits for its answer. Dropped before it came (a cancelled turn), it tells the
/// server to stop.
struct Asked<'a> {
    server: &'a Server,
    id: u64,
}

impl Drop for Asked<'_> {
    fn drop(&mut self) {
        let mut waiting = self.server.waiting.lock().unwrap_or_else(PoisonError::into_inner);
        if waiting.as_mut().and_then(|all| all.remove(&self.id)).is_some() {
            let _ = self.server.out.send(json!({
                "jsonrpc": "2.0", "method": "notifications/cancelled",
                "params": {"requestId": self.id, "reason": "The user cancelled"},
            }));
        }
    }
}

impl Server {
    async fn request(&self, method: &str, params: Value) -> Result<Value> {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        let (asker, answer) = oneshot::channel();
        self.waiting
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .as_mut()
            .ok_or_else(|| anyhow!("the server ended"))?
            .insert(id, asker);
        let _asked = Asked { server: self, id };
        self.out
            .send(json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}))
            .map_err(|_| anyhow!("the server ended"))?;
        let mut answer = answer.await.map_err(|_| anyhow!("the server ended"))?;
        if let Some(error) = answer.get("error") {
            bail!("{}", error["message"].as_str().unwrap_or("the server refused the call"));
        }
        Ok(answer.get_mut("result").map(Value::take).unwrap_or_default())
    }
}
