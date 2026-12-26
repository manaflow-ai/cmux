/// The environment variable that names the chat to what its agent starts, set beside the chat's id
/// (`agent/command.rs`). Every program the agent starts inherits it, so one it put in the background
/// is found when the chat ends (`hub/turns/chat_end.rs`). The chat's id alone says less: what the
/// daemon itself runs for a chat carries that too. Named `ACPMUX_SESSION_*` since a cmux started
/// from inside a chat drops those, one of any version: it is not its agent's.
pub(crate) const AGENT_MARK: &str = "ACPMUX_SESSION_AGENT";

pub(crate) const STARTER_SESSION_MARKS: [&str; 5] =
    ["ACPMUX_SESSION_ID", "ACPMUX_SESSION_NAME", "ACPMUX_HOST_NONCE", AGENT_MARK, "ACPMUX_BG_TASK"];
