//! Stubbed `agent hook link-*` rows (acpmux desktop_link removed).

#![allow(dead_code)]

use serde_json::{Value, json};

pub(super) const PREFIX: &str = "link-";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct App;

pub(super) fn split(ids: &[String]) -> (Vec<App>, Vec<String>, Vec<String>) {
    let mut hooks = Vec::new();
    let mut errors = Vec::new();
    for id in ids {
        if id.starts_with(PREFIX) {
            errors.push(format!("{id}: desktop link is not available in this build"));
        } else {
            hooks.push(id.clone());
        }
    }
    (Vec::new(), hooks, errors)
}

pub(super) fn run(
    _action: crate::agent_hook_install::Action,
    _apps: &[App],
    _all: bool,
) -> (Vec<Value>, Vec<String>) {
    (Vec::new(), Vec::new())
}

pub(super) fn merge(value: Value, rows: Vec<Value>, errors: Vec<String>) -> Value {
    let mut object = match value {
        Value::Object(object) => object,
        _ => serde_json::Map::new(),
    };
    for (key, items) in
        [("providers", rows), ("errors", errors.into_iter().map(Value::from).collect())]
    {
        let slot = object.entry(key).or_insert_with(|| json!([]));
        if let Some(list) = slot.as_array_mut() {
            list.extend(items);
        }
    }
    Value::Object(object)
}
