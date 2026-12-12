//! A default install's sidebar is plain cmux: Chief and the person's workspaces, never this team's
//! machines. #78931 turned `labs.hostsSidebar` on by default, and the export the session daemon embeds
//! kept `true` after #80665 reverted the source, so every nightly listed fleet leases (`lease-lease_…`),
//! a pytest VM, offline machines and a 24-row Hosts section under Chief (Lawrence, 2026-12-11).
//! #81078 removed that section. This guards the embedded schema the daemon really reads: no row that
//! would put machines or hosts in the sidebar may default on.

use cmux_config::{Domains, FileRead, ManagedPreferences, Schema, State, Target, TeamPolicyLayer};
use serde_json::json;

/// Rows that put machines, hosts or peers into the sidebar. Each must stay opt-in.
const MACHINE_ROWS: &[&str] =
    &["labs.hostsSidebar", "sidebar.showLocalMachine", "labs.machineJoin"];

fn shows_machines(key: &str) -> bool {
    let key = key.to_ascii_lowercase();
    key.starts_with("sidebar.")
        && ["host", "machine", "peer", "lease", "fleet", "remote"].iter().any(|w| key.contains(w))
}

#[test]
fn an_empty_config_shows_no_machines_in_the_sidebar() {
    let schema = Schema::embedded();
    let state = State::new(
        schema,
        FileRead::Text("{}".into()),
        ManagedPreferences::default(),
        TeamPolicyLayer::default(),
        Domains::default(),
        0,
    );
    for key in MACHINE_ROWS {
        // A removed row reads nothing, which is off too.
        let read = state.get(&Target::Key((*key).into()));
        assert!(
            read.row.is_none() || read.value == Some(json!(false)),
            "{key} must default off so a default sidebar lists no machines, read {:?}",
            read.value
        );
    }
    for row in schema.rows_in(None).filter(|row| shows_machines(&row.key)) {
        assert_ne!(row.default, Some(json!(true)), "{} must default off", row.key);
    }
}
