//! A browser tab the daemon makes while the cmux app is connected and no cmux-browser provider
//! ever attached is the app's to draw (`mux/unhosted_browsers.rs`). Before, the private
//! `new-browser-tab` (and a creation made while the app was away) left a daemon-rendered tab that
//! stayed `starting` for good, and the app showed its pane empty: the tab strip, then no toolbar
//! and no page (Aziz's blank pane on a `file://` report tab). Driven through the daemon's own
//! commands, as the app and an agent's client send them.

use super::super::*;
use crate::browser::BrowserStatus;
use crate::request_origin::HelloRole;
use crate::server::remote_relay::MuxRemoteRelayTestExt;

/// The app's connection (role `main`, `frontend-browser-tabs-v1`) and an agent's.
const APP: u64 = 1;
const AGENT: u64 = 2;
const PROVIDER: u64 = 3;
/// A client that reads tabs with the capability but draws nothing (Chief's short reads).
const READER: u64 = 4;
const REPORT: &str = "file:///tmp/cmux-blank-pane/report.html";

fn run(mux: &Arc<Mux>, client: u64, request: Value) -> anyhow::Result<Value> {
    let command: Command = serde_json::from_value(request)?;
    let writer = MessageWriter::new(QueuedSink {
        outbound: Arc::new(BoundedOutbound::default()),
        control: None,
    });
    handle_command(mux, mux.local_test_client(client), command, &writer)
}

fn declare_browser_tabs(mux: &Arc<Mux>, client: u64) {
    run(
        mux,
        client,
        json!({"cmd":"set-client-info","name":"cmux","kind":"app",
               "capabilities":[FRONTEND_BROWSER_TABS_CAPABILITY]}),
    )
    .unwrap();
}

/// The app's handshake: `client-hello` role main, then `set-client-info`.
fn app_connects(mux: &Arc<Mux>) {
    let app = mux.local_test_client(APP);
    assert!(origin_gate::set_hello(mux, app, HelloRole::Main, None, false, None));
    declare_browser_tabs(mux, APP);
}

fn pane_of_new_workspace(mux: &Arc<Mux>) -> PaneId {
    let terminal = mux.new_workspace(None, None).unwrap().id;
    mux.with_state(|state| state.pane_of(terminal)).unwrap()
}

/// The agent's `new-browser-tab` (the private command: no route to the frontend, no key).
fn agent_opens_report(mux: &Arc<Mux>, pane: PaneId) -> u64 {
    let created =
        run(mux, AGENT, json!({"cmd":"new-browser-tab","url":REPORT,"pane":pane})).unwrap();
    created["surface"].as_u64().unwrap()
}

/// The tab of `surface` in the raw tree, as the app reads it.
fn tab(mux: &Arc<Mux>, surface: u64) -> Value {
    let tree = run(mux, AGENT, json!({"cmd":"list-workspaces"})).unwrap();
    tree["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .flat_map(|workspace| workspace["screens"].as_array().unwrap().iter())
        .flat_map(|screen| screen["panes"].as_array().unwrap().iter())
        .flat_map(|pane| pane["tabs"].as_array().into_iter().flatten())
        .find(|tab| tab["surface"] == surface || tab["id"] == surface)
        .cloned()
        .unwrap_or_else(|| panic!("no tab for surface {surface} in {tree}"))
}

/// The app draws it: a frontend tab at the agent's URL, live like any frontend tab.
fn assert_the_apps(mux: &Arc<Mux>, surface: u64) {
    let tab = tab(mux, surface);
    assert_eq!(tab["browser_renderer"], "frontend", "the app must be able to draw it: {tab}");
    assert!(tab["browser_engine"].is_string(), "{tab}");
    assert_eq!(tab["url"], REPORT, "{tab}");
    let status = mux.surface(surface).and_then(|surface| surface.browser_status());
    assert_eq!(status, Some(BrowserStatus::Live), "{tab}");
}

fn assert_the_daemons(mux: &Arc<Mux>, surface: u64) {
    let tab = tab(mux, surface);
    assert_eq!(tab["browser_renderer"], "daemon", "{tab}");
}

#[test]
fn a_browser_tab_an_agent_opens_while_the_app_is_connected_is_the_apps() {
    let mux = Mux::new_for_test("unhosted-browser-live", crate::SurfaceOptions::default());
    let pane = pane_of_new_workspace(&mux);
    app_connects(&mux);

    let surface = agent_opens_report(&mux, pane);
    assert_the_apps(&mux, surface);
    mux.shutdown();
}

#[test]
fn browser_tabs_opened_while_the_app_was_away_are_its_when_it_connects() {
    let mux = Mux::new_for_test("unhosted-browser-away", crate::SurfaceOptions::default());
    let pane = pane_of_new_workspace(&mux);

    // The app is quitting or updating; the agent keeps working.
    let surface = agent_opens_report(&mux, pane);
    assert_the_daemons(&mux, surface);

    app_connects(&mux);
    assert_the_apps(&mux, surface);
    // A second declaration finds nothing left to hand over.
    assert_eq!(mux.host_unhosted_browsers_in_frontend(), 0);
    mux.shutdown();
}

#[test]
fn a_provider_keeps_the_browser_tabs_it_will_start() {
    let mux = Mux::new_for_test("unhosted-browser-provider", crate::SurfaceOptions::default());
    let pane = pane_of_new_workspace(&mux);
    mux.attach_test_browser_provider(PROVIDER);
    app_connects(&mux);

    let surface = agent_opens_report(&mux, pane);
    assert_the_daemons(&mux, surface);
    mux.shutdown();
}

#[test]
fn a_provider_that_went_away_keeps_its_tabs_while_it_restarts() {
    let mux = Mux::new_for_test("unhosted-browser-restart", crate::SurfaceOptions::default());
    let pane = pane_of_new_workspace(&mux);
    mux.attach_test_browser_provider(PROVIDER);
    let surface = agent_opens_report(&mux, pane);
    assert!(mux.unregister_browser_provider(PROVIDER));

    // The app connects before the provider comes back: the tab waits for it, as do new ones.
    app_connects(&mux);
    assert_the_daemons(&mux, surface);
    assert_the_daemons(&mux, agent_opens_report(&mux, pane));
    mux.shutdown();
}

#[test]
fn a_client_that_reads_browser_tabs_without_drawing_them_takes_none() {
    let mux = Mux::new_for_test("unhosted-browser-reader", crate::SurfaceOptions::default());
    let pane = pane_of_new_workspace(&mux);
    let surface = agent_opens_report(&mux, pane);

    declare_browser_tabs(&mux, READER);
    assert_the_daemons(&mux, surface);
    assert_the_daemons(&mux, agent_opens_report(&mux, pane));
    mux.shutdown();
}
