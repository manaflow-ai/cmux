//! Consolidated integration test harness for `cmux-remote`.

#[path = "../carrier_grant_e2e.rs"]
mod carrier_grant_e2e;
#[cfg(unix)]
#[path = "../carrier_local_socket_e2e.rs"]
mod carrier_local_socket_e2e;
#[path = "../client_capacity_e2e.rs"]
mod client_capacity_e2e;
#[path = "../direct_dial_deadline_e2e.rs"]
mod direct_dial_deadline_e2e;
#[path = "../direct_ws_e2e.rs"]
mod direct_ws_e2e;
#[path = "../direct_ws_keepalive_e2e.rs"]
mod direct_ws_keepalive_e2e;
#[path = "../forward_e2e.rs"]
mod forward_e2e;
#[path = "../ik_resume_e2e.rs"]
mod ik_resume_e2e;
#[path = "../interactive_latency_e2e.rs"]
mod interactive_latency_e2e;
#[path = "../invitation_approval_e2e.rs"]
mod invitation_approval_e2e;
#[path = "../link_ports_e2e.rs"]
mod link_ports_e2e;
#[path = "../multi_client_e2e.rs"]
mod multi_client_e2e;
#[cfg(unix)]
#[path = "../netdrop_fuzz_e2e.rs"]
mod netdrop_fuzz_e2e;
#[cfg(unix)]
#[path = "../no_dead_view_e2e.rs"]
mod no_dead_view_e2e;
#[path = "../pipelined_handshake.rs"]
mod pipelined_handshake;
#[cfg(unix)]
#[path = "../pty_reconnect_e2e.rs"]
mod pty_reconnect_e2e;
#[path = "../quic_loss_burst_recovery.rs"]
mod quic_loss_burst_recovery;
#[path = "../relay_e2e.rs"]
mod relay_e2e;
#[path = "../relay_proxy_e2e.rs"]
mod relay_proxy_e2e;
#[path = "../relay_standby_cost.rs"]
mod relay_standby_cost;
#[cfg(unix)]
#[path = "../session_expiry_e2e.rs"]
mod session_expiry_e2e;
#[cfg(unix)]
#[path = "../ssh_cross_platform_bootstrap.rs"]
mod ssh_cross_platform_bootstrap;
#[path = "../wireguard_dial_e2e.rs"]
mod wireguard_dial_e2e;
#[cfg(unix)]
#[path = "../wireguard_hub_control_e2e.rs"]
mod wireguard_hub_control_e2e;
#[cfg(unix)]
#[path = "../wireguard_hub_e2e.rs"]
mod wireguard_hub_e2e;

#[test]
fn every_test_file_in_tests_is_registered() {
    let manifest_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let cargo_toml = std::fs::read_to_string(manifest_dir.join("Cargo.toml")).unwrap();
    let main_rs = format!(
        "{}\n{}\n{}",
        std::fs::read_to_string(manifest_dir.join("tests/it/main.rs")).unwrap(),
        std::fs::read_to_string(manifest_dir.join("tests/it_e2e/main.rs")).unwrap(),
        std::fs::read_to_string(manifest_dir.join("tests/it_e2e_env/main.rs")).unwrap()
    );
    let mut missing = Vec::new();
    for entry in std::fs::read_dir(manifest_dir.join("tests")).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().and_then(|e| e.to_str()) != Some("rs") {
            continue;
        }
        let file = path.file_name().unwrap().to_str().unwrap();
        let stem = file.strip_suffix(".rs").unwrap();
        let in_it = main_rs.contains(&format!("../{file}"));
        let in_toml = cargo_toml.contains(&format!("tests/{file}"))
            || cargo_toml.contains(&format!("name = \"{stem}\""));
        if !in_it && !in_toml {
            missing.push(file.to_string());
        }
    }
    assert!(
        missing.is_empty(),
        "unregistered test file(s) in tests/ (autotests = false): {missing:?}"
    );
}
