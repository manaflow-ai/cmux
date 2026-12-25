/// The environment variable an agent that runs directly under the daemon starts with, random per
/// start. Every program it starts inherits it, so one it put in the background is found when the
/// agent ends, as a host finds its own by `ACPMUX_HOST_NONCE`. Named `ACPMUX_SESSION_*` since a
/// cmux started from inside a chat drops those, one of any version: it is not its agent's.
pub(crate) const AGENT_MARK: &str = "ACPMUX_SESSION_AGENT_NONCE";

pub(crate) const STARTER_SESSION_MARKS: [&str; 5] =
    ["ACPMUX_SESSION_ID", "ACPMUX_SESSION_NAME", "ACPMUX_HOST_NONCE", AGENT_MARK, "ACPMUX_BG_TASK"];
