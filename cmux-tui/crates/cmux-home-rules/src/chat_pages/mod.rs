//! The `chat_pages` area: the pure chat rules of CmuxNextAgentLanes' `AgentPriorityChats` (which chats
//! the Priority view merges, the order a row moves to, a folder's name) and CmuxNextHibernation's
//! `HiddenChatPages` (which hidden pages stay awake or stay loaded, when each freezes or goes, why).
//! The app keeps the I/O, the clocks and the page objects; each op reads the facts it sends, with times
//! as seconds.

pub mod hidden;
pub mod priority;

use crate::ops::{self, OpError};
use serde_json::Value;

pub const OPS: &[&str] = &[
    "priority_merge",
    "priority_move",
    "priority_project",
    "hidden_keeps_page",
    "hidden_keeps_awake",
    "hidden_chat_threshold",
    "hidden_plan_release",
    "hidden_begin_release",
    "hidden_plan_freeze",
];

pub fn call(name: &str, request: &Value) -> Result<Value, OpError> {
    match name {
        "priority_merge" => ops::reply(&priority::merge(&ops::parse(request)?)),
        "priority_move" => ops::reply(&priority::move_by(&ops::parse(request)?)),
        "priority_project" => ops::reply(&priority::project(&ops::parse(request)?)),
        "hidden_keeps_page" => ops::reply(&hidden::keeps_page(&ops::parse(request)?)),
        "hidden_keeps_awake" => ops::reply(&hidden::keeps_awake(&ops::parse(request)?)),
        "hidden_chat_threshold" => ops::reply(&hidden::chat_threshold(&ops::parse(request)?)),
        "hidden_plan_release" => ops::reply(&hidden::plan_release(&ops::parse(request)?)),
        "hidden_begin_release" => ops::reply(&hidden::begin_release(&ops::parse(request)?)),
        "hidden_plan_freeze" => ops::reply(&hidden::plan_freeze(&ops::parse(request)?)),
        _ => Err(OpError::Unknown),
    }
}
