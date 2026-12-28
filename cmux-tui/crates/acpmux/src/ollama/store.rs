//! The conversations of the Ollama agent (`agent.rs`), one private file each under
//! `<acpmux home>/ollama-chats`. Ollama keeps none itself (its own CLI has no session id and no
//! resume), so this file is what brings a chat back after its agent, the app or the Mac restarted.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::path::PathBuf;
use std::time::Duration;

/// A chat unused this long loses its file; opened again, its agent starts from cmux's transcript.
const KEPT: Duration = Duration::from_secs(180 * 24 * 60 * 60);

/// One message as Ollama's `/api/chat` takes it.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub(super) struct Message {
    pub role: String,
    #[serde(default)]
    pub content: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub thinking: String,
    /// Base64, as Ollama takes them.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub images: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tool_calls: Vec<ToolCall>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub tool_name: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub tool_call_id: String,
}

impl Message {
    pub fn new(role: &str, content: impl Into<String>) -> Message {
        Message { role: role.to_owned(), content: content.into(), ..Message::default() }
    }

    pub fn result(call: &ToolCall, content: impl Into<String>) -> Message {
        Message {
            tool_name: call.function.name.clone(),
            tool_call_id: call.id.clone(),
            ..Message::new("tool", content)
        }
    }

    fn is_empty(&self) -> bool {
        self.content.is_empty() && self.thinking.is_empty() && self.tool_calls.is_empty()
    }
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub(super) struct ToolCall {
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub id: String,
    pub function: Function,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub(super) struct Function {
    pub name: String,
    #[serde(default)]
    pub arguments: Value,
}

/// What a chat's agent needs to go on with it.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub(super) struct Conversation {
    pub model: String,
    /// The picked thinking level; `None` leaves the model its own default.
    #[serde(default)]
    pub effort: Option<String>,
    pub messages: Vec<Message>,
}

impl Conversation {
    /// Makes the messages a conversation a model can go on with after a turn that stopped part
    /// way (a cancel, a crash): no empty answer, and a result for every tool call.
    pub fn settle(&mut self) {
        let mut settled: Vec<Message> = Vec::with_capacity(self.messages.len());
        let mut owed: Vec<ToolCall> = Vec::new();
        let interrupted =
            |call: ToolCall| Message::result(&call, "Interrupted before it finished.");
        for message in std::mem::take(&mut self.messages) {
            if message.role == "tool" {
                if !owed.is_empty() {
                    owed.remove(0);
                    settled.push(message);
                }
                continue;
            }
            settled.extend(owed.drain(..).map(interrupted));
            if message.role == "assistant" && message.is_empty() {
                continue;
            }
            owed.clone_from(&message.tool_calls);
            settled.push(message);
        }
        settled.extend(owed.drain(..).map(interrupted));
        self.messages = settled;
    }
}

#[derive(Clone, Debug)]
pub(super) struct Store {
    root: PathBuf,
}

impl Store {
    pub fn new(root: PathBuf) -> Store {
        Store { root }
    }

    /// The daemon's own, which it names to every agent it starts (`ACPMUX_HOME`).
    pub fn of_home() -> Store {
        Store::new(crate::config::home().join("ollama-chats"))
    }

    fn file(&self, id: &str) -> Option<PathBuf> {
        // The id comes from the client: it names one file here and nothing else.
        crate::adopt::is_bare_id(id).then(|| self.root.join(format!("{id}.json")))
    }

    /// `None` when no such chat is kept, or its file does not read.
    pub fn load(&self, id: &str) -> Option<Conversation> {
        let text = std::fs::read(self.file(id)?).ok()?;
        let mut conversation: Conversation = serde_json::from_slice(&text).ok()?;
        conversation.settle();
        Some(conversation)
    }

    pub fn save(&self, id: &str, conversation: &Conversation) -> anyhow::Result<()> {
        let file = self.file(id).ok_or_else(|| anyhow::anyhow!("{id:?} is no chat id"))?;
        crate::agent_host::ensure_private_dir(&self.root)?;
        crate::config::write_atomic(&file, &serde_json::to_vec(conversation)?)?;
        Ok(())
    }

    /// Removes the files of chats unused for [`KEPT`].
    pub fn prune(&self) {
        let Ok(entries) = std::fs::read_dir(&self.root) else { return };
        for entry in entries.flatten() {
            let old = entry
                .metadata()
                .and_then(|m| m.modified())
                .ok()
                .and_then(|at| at.elapsed().ok())
                .is_some_and(|age| age > KEPT);
            if old {
                let _ = crate::home_fs::remove_file(entry.path());
            }
        }
    }
}
