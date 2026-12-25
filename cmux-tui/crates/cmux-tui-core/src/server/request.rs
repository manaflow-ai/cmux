use serde::Deserialize;
use serde_json::Value;

use super::Command;

#[derive(Deserialize)]
pub(super) struct Request {
    pub(super) id: Option<Value>,
    #[serde(flatten)]
    pub(super) cmd: Command,
    /// A remote device's line, judged again at dispatch
    /// (`incognito_remote::recheck`, #31210).
    #[serde(skip)]
    pub(super) remote_line: Option<String>,
}
