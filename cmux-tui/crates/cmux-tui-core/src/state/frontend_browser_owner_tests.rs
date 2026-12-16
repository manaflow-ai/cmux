use anyhow::Context;
use serde_json::json;

use crate::mux::*;
use crate::state::tests::{changes_after, error_code, mutate, revision, send, snapshot, tab_id};
use crate::surface::SurfaceOptions;

/// A frontend browser record carries the install id of the app that hosts
/// it: set at creation or by `tab.update {owner}`, shown as `extra.owner`
/// on the tab snapshot and its `session.events` restatement, and refused on
/// a tab that is not frontend-rendered.
#[test]
fn frontend_browser_owner_is_set_by_the_app_and_shown_on_the_tab() -> anyhow::Result<()> {
    let mux = Mux::new_for_test("state-browser-owner", SurfaceOptions::default());
    let terminal = mux.new_workspace(None, None)?.id;
    let pane = mux
        .with_state(|state| state.pane_of(terminal))
        .context("workspace pane missing")?;
    let browser = mux
        .new_frontend_browser_tab(
            Some(pane),
            crate::workspace_registry::FrontendBrowserRecord {
                engine: "cef".into(),
                url: "https://example.com/".into(),
                title: None,
                favicon_url: None,
                profile_id: None,
                owner: Some("install_mac_a".into()),
                machine: None,
            },
            None,
        )
        ?;
    let browser_tab = tab_id(&mux, browser.id);
    let terminal_tab = tab_id(&mux, terminal);
    let tab_extra = |tab: &str| -> anyhow::Result<Value> {
        snapshot(&mux)["tabs"]
            .as_array()
            .context("tabs missing from snapshot")?
            .iter()
            .find(|value| value["id"] == tab)
            .with_context(|| format!("tab missing from snapshot: {tab}"))
            .map(|value| value["extra"].clone())
    };
    assert_eq!(tab_extra(&browser_tab)?["owner"], "install_mac_a");
    assert!(tab_extra(&terminal_tab)?.get("owner").is_none());

    let before = revision(&mux);
    let updated = mutate(
        &mux,
        "tab.update",
        json!({"tab": browser_tab, "owner": "install_mac_b"}),
        "owner-b",
    );
    assert_eq!(updated["id"], browser_tab);
    assert_eq!(tab_extra(&browser_tab)?["owner"], "install_mac_b");
    assert!(changes_after(&mux, before).iter().any(|change| {
        change["kind"] == "upsert"
            && change["resource"] == "tab"
            && change["id"] == browser_tab.as_str()
            && change["value"]["extra"]["owner"] == "install_mac_b"
    }));
    assert_eq!(
        mux.frontend_browser(&browser)
            .context("frontend browser record missing")?
            .owner
            .as_deref(),
        Some("install_mac_b")
    );
    // The app's raw record write restates the tab too (invariant 4).
    let before = revision(&mux);
    let (record, changed) = mux
        .update_frontend_browser_tab_with_owner(
            browser.id,
            None,
            None,
            None,
            Some("install_mac_c".into()),
        )
        ?;
    assert!(changed);
    assert_eq!(record.owner.as_deref(), Some("install_mac_c"));
    assert_eq!(tab_extra(&browser_tab)?["owner"], "install_mac_c");
    assert!(changes_after(&mux, before).iter().any(|change| {
        change["resource"] == "tab"
            && change["id"] == browser_tab.as_str()
            && change["value"]["extra"]["owner"] == "install_mac_c"
    }));
    assert_eq!(
        error_code(send(
            &mux,
            "tab.update",
            json!({"tab": terminal_tab, "owner": "install_mac_b"}),
            Some("owner-terminal")
        )),
        "validation.invalid"
    );
    assert_eq!(
        error_code(send(
            &mux,
            "tab.update",
            json!({"tab": browser_tab, "owner": "bad/owner"}),
            Some("owner-invalid")
        )),
        "validation.invalid"
    );
    Ok(())
}
