//! cmux iPhone Use in code mode: the `ip_*` tools (`iphone_tools.rs`) as one scripted family,
//! like Computer Use's `cu` (`computer_use.rs`). A `cmux_exec` script chains them
//! (`await ip.tap({element})`, the prelude's `ip` namespace over `cmux.ip_*`), each call through
//! `Server::call`. Here: what `cmux_exec` says about them, the script defaults (no settle
//! screenshot unless asked, trees as JSON) and `cmux.docs("ip")`.

use cmux_json::JsonSet as _;
use serde_json::{Map, Value, json};

use super::super::iphone_tools::{self, FAMILY, GET_UI_TREE, OBSERVES, RULES};
use super::{DOCS_MAX_LIMIT, compact};

/// What `cmux_exec` says about iPhone Use, with how to script it.
pub(in crate::cli::mcp) const NOTE: &str = " It includes cmux iPhone Use: the ip_* tools see \
    and drive a real iPhone connected to this Mac, not a simulator (Computer Use drives \
    simulators) (ip.list_phones, ip.screenshot, ip.get_ui_tree, ip.tap({element}), \
    ip.type_text, ip.swipe, ip.press_key, ...; ip.<tool> is cmux.ip_<tool>), without taking the \
    person's focus; `cmux.docs(\"ip\")` lists them with their rules and example scripts. In a \
    script an acting ip call skips its screenshot unless you pass observe: true; return an \
    ip.screenshot result to see it.";

/// The words `cmux.docs` answers with the whole family.
const QUERIES: &[&str] = &[FAMILY, "iphone", "iphone use", "iphones", "phone", "phones"];

/// A script's call with the script defaults: an acting ip_* call without `observe` gets
/// `observe: false`, and a tree comes as JSON (a script walks it with `ip.find`).
pub(in crate::cli::mcp) fn script_arguments(name: &str, arguments: &mut Map<String, Value>) {
    if OBSERVES.contains(&name) && !arguments.contains_key("observe") {
        arguments.insert("observe".into(), Value::Bool(false));
    }
    if name == GET_UI_TREE && !arguments.contains_key("format") {
        arguments.insert("format".into(), Value::String("json".into()));
    }
}

/// `cmux.docs("ip")` (or "iphone", "phone"): the `ip_*` tools in order, their rules
/// once, and the guide's example scripts; `None` for another query or without the tools.
pub(in crate::cli::mcp) fn family_docs(
    tools: &[Value],
    query: &str,
    limit: usize,
    arguments: &Map<String, Value>,
) -> Option<Value> {
    if !QUERIES.contains(&query) {
        return None;
    }
    let family: Vec<&Value> = tools
        .iter()
        .filter(|tool| tool["name"].as_str().is_some_and(iphone_tools::is_tool))
        .collect();
    if family.is_empty() {
        return None;
    }
    let limit = if arguments.contains_key("limit") { limit } else { DOCS_MAX_LIMIT };
    let more: Vec<Value> = family.iter().skip(limit).map(|tool| tool["name"].clone()).collect();
    let shown: Vec<Value> = family
        .into_iter()
        .take(limit)
        .map(|tool| {
            let mut tool = compact(tool);
            let own = tool
                .get("description")
                .and_then(Value::as_str)
                .map(|text| text.trim_end_matches(RULES).trim_end().to_owned());
            if let Some(own) = own {
                tool.set("description", json!(own));
            }
            tool
        })
        .collect();
    let mut answer = json!({"query": query, "rules": RULES, "tools": shown, "more": more});
    let guides = crate::cli::docs::guides(FAMILY);
    if !guides.is_empty() {
        answer.set("guides", json!(guides));
    }
    Some(answer)
}

#[cfg(test)]
#[path = "iphone_use_tests.rs"]
mod tests;
