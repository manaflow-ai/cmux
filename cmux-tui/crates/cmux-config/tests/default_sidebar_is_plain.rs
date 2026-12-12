//! A default install's sidebar is plain cmux: no Hosts section and no machine rows. The session
//! daemon answers `labs.hostsSidebar` from the schema it embeds, not from the settings source, so
//! when #80665 turned the source back off but left this export on, every nightly still listed fleet
//! leases, CI VMs and offline machines under Chief (Lawrence, 2026-12-11).

use cmux_config::{Domains, FileRead, ManagedPreferences, Schema, State, Target, TeamPolicyLayer};
use serde_json::json;

#[test]
fn the_daemons_embedded_schema_keeps_hosts_out_of_a_default_sidebar() {
    let schema = Schema::embedded();
    let row = schema.row("labs.hostsSidebar").expect("labs.hostsSidebar is a row");
    assert_eq!(row.default, Some(json!(false)), "Hosts in the sidebar is opt-in");
    let state = State::new(
        schema,
        FileRead::Text("{}".into()),
        ManagedPreferences::default(),
        TeamPolicyLayer::default(),
        Domains::default(),
        0,
    );
    let read = state.get(&Target::Key("labs.hostsSidebar".into()));
    assert_eq!(read.value, Some(json!(false)), "an empty config reads Hosts off");
}
