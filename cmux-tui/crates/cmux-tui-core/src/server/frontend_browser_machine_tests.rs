//! `frontend-browser-machine-v1` (RFD 0089): a frontend browser tab records
//! the Cloud machine it shows, so a phone forwards its `localhost` pages
//! through `cloud.port.forward {machine}` instead of the Mac's own ports.

use anyhow::Context;
use super::super::*;

fn run(mux: &Arc<Mux>, request: Value) -> anyhow::Result<Value> {
    let command: Command = serde_json::from_value(request)?;
    let writer = MessageWriter::new(QueuedSink {
        outbound: Arc::new(BoundedOutbound::default()),
        control: None,
    });
    handle_command(mux, mux.local_test_client(0), command, &writer)
}

fn frontend_tabs(mux: &Arc<Mux>) -> anyhow::Result<Vec<Value>> {
    let tree = run(mux, json!({"cmd":"list-workspaces"}))?;
    let workspaces = tree["workspaces"]
        .as_array()
        .context("workspace list missing from tree")?;
    let mut tabs = Vec::new();
    for workspace in workspaces {
        let screens = workspace["screens"]
            .as_array()
            .context("screens missing from workspace")?;
        for screen in screens {
            let panes = screen["panes"]
                .as_array()
                .context("panes missing from screen")?;
            for pane in panes {
                for tab in pane["tabs"].as_array().into_iter().flatten() {
                    if tab["browser_renderer"] == "frontend" {
                        tabs.push(tab.clone());
                    }
                }
            }
        }
    }
    Ok(tabs)
}

fn machine_of(tab: &Value) -> Value {
    tab["browser_machine"].clone()
}

#[test]
fn frontend_browser_tab_records_and_lists_its_cloud_machine() -> anyhow::Result<()> {
    let mux = Mux::new_for_test("frontend-browser-machine", crate::SurfaceOptions::default());
    let terminal = mux.new_workspace(None, None)?.id;
    let pane = mux
        .with_state(|state| state.pane_of(terminal))
        .context("workspace pane missing")?;
    run(
        &mux,
        json!({"cmd":"new-frontend-browser-tab","pane":pane,"engine":"cef",
                     "url":"http://localhost:3000/","machine":"vm_abc-123"}),
    )?;
    run(
        &mux,
        json!({"cmd":"new-frontend-browser-tab","pane":pane,"engine":"cef",
                     "url":"http://localhost:3000/"}),
    )?;
    let tabs = frontend_tabs(&mux)?;
    assert_eq!(tabs.len(), 2, "{tabs:?}");
    assert_eq!(machine_of(&tabs[0]), json!("vm_abc-123"), "{}", tabs[0]);
    assert_eq!(
        machine_of(&tabs[1]),
        Value::Null,
        "a tab of this computer has no machine: {}",
        tabs[1]
    );
    mux.shutdown();
    Ok(())
}

#[test]
fn frontend_browser_tab_refuses_a_malformed_machine() -> anyhow::Result<()> {
    let mux = Mux::new_for_test("frontend-browser-machine-bad", crate::SurfaceOptions::default());
    let terminal = mux.new_workspace(None, None)?.id;
    let pane = mux
        .with_state(|state| state.pane_of(terminal))
        .context("workspace pane missing")?;
    for machine in ["", "a b", "../x", &"m".repeat(129)] {
        let error = run(
            &mux,
            json!({"cmd":"new-frontend-browser-tab","pane":pane,"engine":"cef",
                                     "url":"http://localhost:3000/","machine":machine}),
        )
        .err()
        .with_context(|| format!("machine should be rejected: {machine:?}"))?;
        assert!(error.to_string().contains("machine"), "{machine:?}: {error}");
    }
    assert!(frontend_tabs(&mux)?.is_empty());
    mux.shutdown();
    Ok(())
}

#[test]
fn identify_advertises_frontend_browser_machine() -> anyhow::Result<()> {
    assert!(advertised_capabilities(false).contains(&"frontend-browser-machine-v1"));
    Ok(())
}
