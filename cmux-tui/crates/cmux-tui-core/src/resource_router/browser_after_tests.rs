//! `tab.create_browser` `after` (`tab-create-browser-after-v1`): the new tab
//! goes right after the named tab of the target pane, not at the strip's end,
//! so an agent's `cmux browser open` lands next to its own tab (Leo,
//! ask-9a479b69cf: "it'd be nice if you could literally open the tab right
//! after your existing tab"). A tab of another pane, or `after` with no pane,
//! is refused; with no pane, after names a tab of the pane the tab lands in.

use serde_json::{Value, json};

use super::*;
use crate::SurfaceOptions;

fn request(operation: &str, fields: Value, idempotency_key: Option<&str>) -> ParsedResourceRequest {
    let mut params = json!({"machine":"current","session":"current"});
    params.as_object_mut().unwrap().extend(fields.as_object().unwrap().clone());
    let mut envelope = json!({
        "protocol":"cmux.protocol/2",
        "type":"request",
        "id":format!("test-{operation}"),
        "operation":operation,
        "params":params,
    });
    if let Some(key) = idempotency_key {
        envelope["idempotency_key"] = json!(key);
    }
    parse_resource_request(&serde_json::to_string(&envelope).unwrap()).unwrap()
}

/// An answer's rows, bare or under `value`.
fn rows(answer: &Value) -> Vec<Value> {
    answer
        .get("value")
        .unwrap_or(answer)
        .as_array()
        .unwrap_or_else(|| panic!("a list: {answer}"))
        .clone()
}

/// The public id of the tab a create made, bare or under `value`.
fn created_tab(answer: &Value) -> String {
    let value = answer.get("value").unwrap_or(answer);
    ["tab_id", "id"]
        .iter()
        .find_map(|key| value.get(*key).and_then(Value::as_str))
        .or_else(|| value.pointer("/tab/id").and_then(Value::as_str))
        .unwrap_or_else(|| panic!("a created tab id: {answer}"))
        .to_owned()
}

/// The public ids of `pane`'s tabs, in strip order.
fn strip(mux: &Arc<Mux>, pane: &str) -> Vec<String> {
    let listed =
        dispatch_resource_request(mux, request("tab.list", json!({"pane":pane}), None)).unwrap();
    let mut tabs: Vec<(u64, String)> = rows(&listed)
        .iter()
        .map(|tab| (tab["index"].as_u64().unwrap(), tab["id"].as_str().unwrap().to_owned()))
        .collect();
    tabs.sort();
    tabs.into_iter().map(|(_, id)| id).collect()
}

/// A pane with three terminal tabs and its public id.
fn pane_of_three(label: &str) -> (Arc<Mux>, String) {
    let mux = Mux::new_for_test(format!("browser-after-{label}"), SurfaceOptions::default());
    mux.attach_test_browser_provider(1);
    let first = mux.new_workspace(None, None).unwrap().id;
    let pane = mux.with_state(|state| state.pane_of(first)).unwrap();
    mux.new_tab(Some(pane), None, None).unwrap();
    mux.new_tab(Some(pane), None, None).unwrap();
    let panes = dispatch_resource_request(&mux, request("pane.list", json!({}), None)).unwrap();
    let public = rows(&panes)[0]["id"].as_str().unwrap().to_owned();
    (mux, public)
}

fn kill_surfaces(mux: &Mux) {
    for surface in mux.with_state(|state| state.surfaces.values().cloned().collect::<Vec<_>>()) {
        surface.kill();
    }
}

fn create_after(mux: &Arc<Mux>, fields: Value, key: &str) -> Result<Value, ResourceError> {
    let mut fields = fields;
    fields["url"] = json!("about:blank");
    dispatch_resource_request(mux, request("tab.create_browser", fields, Some(key)))
}

#[test]
fn a_browser_with_after_lands_right_after_that_tab() {
    let (mux, pane) = pane_of_three("lands");
    let before = strip(&mux, &pane);
    let created = create_after(&mux, json!({"pane":pane,"after":before[0]}), "after-1").unwrap();
    let tab = created_tab(&created);
    let after = strip(&mux, &pane);
    assert_eq!(after, vec![before[0].clone(), tab, before[1].clone(), before[2].clone()]);
    kill_surfaces(&mux);
}

#[test]
fn a_browser_without_after_still_lands_at_the_strip_end() {
    let (mux, pane) = pane_of_three("end");
    let before = strip(&mux, &pane);
    let created = create_after(&mux, json!({"pane":pane}), "end-1").unwrap();
    let tab = created_tab(&created);
    assert_eq!(strip(&mux, &pane).last(), Some(&tab), "no after keeps the strip's end");
    assert_eq!(strip(&mux, &pane).len(), before.len() + 1);
    kill_surfaces(&mux);
}

#[test]
fn after_naming_a_tab_of_another_pane_is_refused() {
    let (mux, pane) = pane_of_three("other");
    mux.new_workspace(None, None).unwrap();
    let before = mux.surface_count();
    let panes = dispatch_resource_request(&mux, request("pane.list", json!({}), None)).unwrap();
    let foreign_pane = rows(&panes)
        .iter()
        .map(|pane| pane["id"].as_str().unwrap().to_owned())
        .find(|id| *id != pane)
        .unwrap();
    let foreign = strip(&mux, &foreign_pane)[0].clone();
    let error = create_after(&mux, json!({"pane":pane,"after":foreign}), "other-1")
        .expect_err("a tab of another pane names no slot in this one");
    assert!(format!("{error:?}").contains("not a tab of the target pane"), "{error:?}");
    assert_eq!(mux.surface_count(), before, "the refused create left no tab");
    kill_surfaces(&mux);
}

#[test]
fn after_without_a_pane_names_a_tab_of_the_pane_the_tab_lands_in() {
    let (mux, pane) = pane_of_three("nopane");
    let before = strip(&mux, &pane);
    let created = create_after(&mux, json!({"after": before[1]}), "nopane-1").unwrap();
    let tab = created_tab(&created);
    assert_eq!(
        strip(&mux, &pane),
        vec![before[0].clone(), before[1].clone(), tab, before[2].clone()],
        "the default pane is the one after names a tab of"
    );
    kill_surfaces(&mux);
}
