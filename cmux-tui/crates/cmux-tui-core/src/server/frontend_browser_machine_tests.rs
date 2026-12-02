//! `frontend-browser-machine-v1` (RFD 0089): a frontend browser tab records
//! the Cloud machine it shows, so a phone forwards its `localhost` pages
//! through `cloud.port.forward {machine}` instead of the Mac's own ports.

use super::super::*;

fn run(mux: &Arc<Mux>, request: Value) -> anyhow::Result<Value> {
    let command: Command = serde_json::from_value(request)?;
    let writer = MessageWriter::new(QueuedSink {
        outbound: Arc::new(BoundedOutbound::default()),
        control: None,
    });
    handle_command(mux, mux.local_test_client(0), command, &writer)
}

fn frontend_tabs(mux: &Arc<Mux>) -> Vec<Value> {
    let tree = run(mux, json!({"cmd":"list-workspaces"})).unwrap();
    tree["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .flat_map(|workspace| workspace["screens"].as_array().unwrap().iter())
        .flat_map(|screen| screen["panes"].as_array().unwrap().iter())
        .flat_map(|pane| pane["tabs"].as_array().into_iter().flatten())
        .filter(|tab| tab["browser_renderer"] == "frontend")
        .cloned()
        .collect()
}

/// The raw tree's `browser_machine` (what the phone's tree reads).
fn machine_of(tab: &Value) -> Value {
    tab["browser_machine"].clone()
}

#[test]
fn frontend_browser_tab_records_and_lists_its_cloud_machine() {
    let mux = Mux::new_for_test("frontend-browser-machine", crate::SurfaceOptions::default());
    let terminal = mux.new_workspace(None, None).unwrap().id;
    let pane = mux.with_state(|state| state.pane_of(terminal)).unwrap();
    run(
        &mux,
        json!({"cmd":"new-frontend-browser-tab","pane":pane,"engine":"cef",
                     "url":"http://localhost:3000/","machine":"vm_abc-123"}),
    )
    .unwrap();
    run(
        &mux,
        json!({"cmd":"new-frontend-browser-tab","pane":pane,"engine":"cef",
                     "url":"http://localhost:3000/"}),
    )
    .unwrap();
    let tabs = frontend_tabs(&mux);
    assert_eq!(tabs.len(), 2, "{tabs:?}");
    assert_eq!(machine_of(&tabs[0]), json!("vm_abc-123"), "{}", tabs[0]);
    assert_eq!(
        machine_of(&tabs[1]),
        Value::Null,
        "a tab of this computer has no machine: {}",
        tabs[1]
    );
    mux.shutdown();
}

#[test]
fn frontend_browser_tab_refuses_a_malformed_machine() {
    let mux = Mux::new_for_test("frontend-browser-machine-bad", crate::SurfaceOptions::default());
    let terminal = mux.new_workspace(None, None).unwrap().id;
    let pane = mux.with_state(|state| state.pane_of(terminal)).unwrap();
    for machine in ["", "a b", "../x", &"m".repeat(129)] {
        let error = run(
            &mux,
            json!({"cmd":"new-frontend-browser-tab","pane":pane,"engine":"cef",
                                     "url":"http://localhost:3000/","machine":machine}),
        )
        .unwrap_err();
        assert!(error.to_string().contains("machine"), "{machine:?}: {error}");
    }
    assert!(frontend_tabs(&mux).is_empty());
    mux.shutdown();
}

#[test]
fn identify_advertises_frontend_browser_machine() {
    assert!(advertised_capabilities(false).contains(&"frontend-browser-machine-v1"));
}
