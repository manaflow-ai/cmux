use super::*;
use crate::config::{Config, StoreMode};
use serde_json::json;

#[test]
fn every_refusal_has_its_own_code_and_fixed_text() {
    let sign_in = MoveRefusal::SignInFirst { harness: "claude".into(), host: "mac-b".into() };
    assert_eq!(sign_in.message(), "Sign in to Claude on mac-b first");
    assert_eq!(sign_in.code(), "transfer.sign_in_first");
    let codex = MoveRefusal::SignInFirst { harness: "codex".into(), host: "mac-b".into() };
    assert_eq!(codex.message(), "Sign in to Codex on mac-b first");
    let server = MoveRefusal::NoAgentSessions { host: "ci-1".into() };
    assert_eq!(server.message(), "ci-1 takes no agent sessions");
    let codes = [sign_in.code(), MoveRefusal::LoginNotCarried.code(), server.code()];
    assert_eq!(codes.iter().collect::<std::collections::BTreeSet<_>>().len(), 3);
    let rpc = sign_in.rpc();
    assert_eq!(rpc.data.as_ref().unwrap()["reason"], "transfer.sign_in_first");
    assert!(
        rpc.message.starts_with("transfer.sign_in_first: Sign in to Claude"),
        "{}",
        rpc.message
    );
}

/// Only a definite signed-out or expired answer refuses: a check that cannot tell (a keychain
/// login, a custom provider) lets the move go, as a start here would.
#[test]
fn only_a_definite_sign_out_refuses() {
    for auth in [Auth::SignedOut, Auth::Expired] {
        let refused = sign_in_verdict(Some(auth), "codex", "mac-b").unwrap_err();
        assert_eq!(refused.code(), "transfer.sign_in_first");
    }
    for auth in [Some(Auth::SignedIn), Some(Auth::Unknown), None] {
        assert!(sign_in_verdict(auth, "codex", "mac-b").is_ok());
    }
}

fn hub_with(dir: &std::path::Path, extra: serde_json::Value) -> std::sync::Arc<Hub> {
    let mut cfg = json!({
        "harnesses": {"claude": {"argv": ["python3", "fake.py"], "family": "claude"}},
        "defaultHarness": "claude"
    });
    for (k, v) in extra.as_object().unwrap() {
        cfg[k] = v.clone();
    }
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Local;
    cfg.profile_sources = crate::config::ProfileSources::none();
    Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir).unwrap())
}

/// A server marked `agentSessions: false` refuses a chat moved in, before reading its manifest.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_machine_that_takes_no_agent_sessions_refuses_a_move_in() {
    let dir = tempfile::tempdir().unwrap();
    let hub = hub_with(dir.path(), json!({"agentSessions": false}));
    let refused = hub
        .transfer_request("_acpmux/transfer_receive", &json!({"manifest": {}}))
        .await
        .unwrap_err();
    assert_eq!(refused.data.as_ref().unwrap()["reason"], "transfer.no_agent_sessions");
    let open = hub_with(tempfile::tempdir().unwrap().path(), json!({}));
    assert!(open.takes_moved_chats().await.is_ok());
}

/// A finish's login lands only on the owner's own Cloud VM; a Mac or a peer uses its own.
#[test]
fn a_login_lands_only_on_the_owners_cloud_vm() {
    let dir = tempfile::tempdir().unwrap();
    let hub = hub_with(dir.path(), json!({}));
    let mac = tempfile::tempdir().unwrap();
    hub.set_vm_marker_root(mac.path().to_path_buf());
    let refused = hub.login_may_land(true).unwrap_err();
    assert_eq!(refused.data.as_ref().unwrap()["reason"], "transfer.login_not_carried");
    assert!(hub.login_may_land(false).is_ok(), "a move with no login is untouched");
    let vm = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(vm.path().join("etc/cmux")).unwrap();
    std::fs::write(vm.path().join("etc/cmux/vm-kind"), "owner").unwrap();
    hub.set_vm_marker_root(vm.path().to_path_buf());
    assert!(hub.login_may_land(true).is_ok());
}

/// A Codex chat whose project config picks its own provider is not refused
/// as signed out though this machine has no ChatGPT login: its folder is read. A folder that is
/// not here answers nothing, and the move goes on.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_project_provider_or_an_absent_folder_never_refuses_a_move() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("codex-home");
    std::fs::create_dir_all(&home).unwrap();
    let project = dir.path().join("app");
    std::fs::create_dir_all(project.join(".codex")).unwrap();
    std::fs::write(
        project.join(".codex/config.toml"),
        "model_provider = \"routed\"\n[model_providers.routed]\nname = \"routed\"\nbase_url = \"http://127.0.0.1:9\"\n",
    )
    .unwrap();
    let hub = hub_with(
        dir.path(),
        json!({"harnesses": {"codex": {"argv": ["codex", "app-server"], "family": "codex",
                                      "env": {"CODEX_HOME": home.display().to_string()}}},
               "defaultHarness": "codex"}),
    );
    let none = tempfile::tempdir().unwrap();
    hub.set_vm_marker_root(none.path().to_path_buf());
    assert!(hub.signed_in_for_move("codex", Some(&project)).await.is_ok(), "project provider");
    let gone = dir.path().join("not-here");
    assert!(hub.signed_in_for_move("codex", Some(&gone)).await.is_ok(), "folder not here");
    assert!(hub.signed_in_for_move("codex", None).await.is_ok(), "no folder named");
}
