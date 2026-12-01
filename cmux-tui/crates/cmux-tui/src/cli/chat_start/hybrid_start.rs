//! Stubbed hybrid chat start module (Cloud VM crates removed).

#![allow(dead_code)]

use serde_json::{Value, json};

use super::super::GlobalArgs;
use super::super::cloud_start_chat::Machine;
use super::Start;

pub(super) fn takes(_start: &Start, _machine: &Machine, _attach: bool) -> Option<String> {
    None
}

pub(in crate::cli) fn plan_of(answer: &Value) -> Option<String> {
    let answer = answer.get("value").filter(|value| value.is_object()).unwrap_or(answer);
    let inner = answer.get("plan");
    [answer, inner.unwrap_or(&Value::Null)]
        .iter()
        .flat_map(|value| [value.get("plan_id"), value.get("planId"), value.get("id")])
        .flatten()
        .find_map(Value::as_str)
        .filter(|value| !value.is_empty())
        .map(str::to_owned)
}

pub(super) fn attach_on() -> bool {
    false
}

pub(super) fn flag() -> Option<bool> {
    Some(false)
}

pub(in crate::cli) fn read_plan_answer() -> Option<Value> {
    let token = super::super::auth_token::app_token_in(None).ok()?;
    let platform = super::super::Platform::new(
        token.api_origin,
        token.token.to_string(),
        std::time::Duration::from_secs(5),
    )
    .ok()?
    .with_team(Some(token.team));
    platform.post("/v1/read", json!({"op": "cloud.plan.get", "params": {}})).ok()
}

pub(super) fn start(_global: &GlobalArgs, _start: &Start, _machine: &Machine) -> Option<i32> {
    None
}

pub(in crate::cli) fn run_if_requested(_args: &[String]) -> Option<i32> {
    None
}
