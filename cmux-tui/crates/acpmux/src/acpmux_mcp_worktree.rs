//! The `acpmux` MCP server's `worktree_add` tool: `acpmux worktree add` (`cli/worktree_add.rs`)
//! for the chat's folder, so an agent gets a second checkout on its own branch in one call.

use super::{arg, error_result, ok};
use crate::cli::worktree_add::{AddArgs, make};
use crate::client::Client;
use crate::rpc::method;
use serde_json::{Value, json};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

pub(super) const NAME: &str = "worktree_add";
/// How long asking the daemon for the chat's folder may take.
const INFO_BOUND: Duration = Duration::from_secs(5);

pub(super) fn tool() -> Value {
    json!({
        "name": NAME,
        "description": "A second checkout of this chat's repository on its own branch, in seconds (a git worktree; node_modules, .venv and target shared copy-on-write where the disk can). Returns its path.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "name": {"type": "string", "description": "Folder name; the branch is cmux/<name>."},
                "base": {"type": "string", "description": "Ref a new branch starts at (default: the current branch)."}
            },
            "required": ["name"]
        }
    })
}

async fn chat_cwd(daemon: &Arc<Client>, session: &str) -> Option<PathBuf> {
    let ask = daemon.request(method::MUX_INFO, json!({"sessionId": session, "waitLogs": false}));
    let info = tokio::time::timeout(INFO_BOUND, ask).await.ok()?.ok()?;
    info.get("cwd").and_then(Value::as_str).map(PathBuf::from).filter(|p| p.is_dir())
}

pub(super) async fn call(daemon: &Arc<Client>, session: &str, args: &Value) -> Value {
    let Some(name) = arg(args, "name") else {
        return error_result("worktree_add needs `name`".to_owned());
    };
    let Some(folder) = chat_cwd(daemon, session).await else {
        return error_result("this chat has no folder to make a worktree of".to_owned());
    };
    let add = AddArgs {
        name: name.to_owned(),
        base: arg(args, "base").map(str::to_owned),
        branch: None,
        repo: None,
        share: Vec::new(),
        no_share: false,
    };
    match tokio::task::spawn_blocking(move || make(add, folder)).await {
        Ok(Ok(made)) => ok(made.text(), made.json()),
        Ok(Err(e)) => error_result(format!("{e:#}")),
        Err(e) => error_result(format!("worktree_add did not finish: {e}")),
    }
}
