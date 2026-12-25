use super::*;

#[tokio::test]
async fn a_scope_names_its_own_values_and_leaves_the_rest_to_the_process() {
    let env = HashMap::from([("ACPMUX_TOOL_ENV_TEST".to_owned(), "chat".to_owned())]);
    let inside = scope(env, async { (var("ACPMUX_TOOL_ENV_TEST"), var("PATH")) }).await;
    assert_eq!(inside.0.as_deref(), Some("chat"));
    assert_eq!(inside.1, std::env::var("PATH").ok());
    assert_eq!(var("ACPMUX_TOOL_ENV_TEST"), None, "outside the scope: the process env");
}

/// A gateway request's children run in its chat's folder, never the daemon's state folder.
#[tokio::test]
async fn caller_cwd_is_the_scope_chat_folder_while_it_is_a_folder() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().to_string_lossy().into_owned();
    let env = HashMap::from([(CALLER_CWD_ENV.to_owned(), path.clone())]);
    assert_eq!(scope(env, async { caller_cwd() }).await, Some(dir.path().to_path_buf()));
    let gone = HashMap::from([(CALLER_CWD_ENV.to_owned(), format!("{path}/gone"))]);
    assert_eq!(scope(gone, async { caller_cwd() }).await, None);
    assert_eq!(caller_cwd(), None);
}

/// A chat's tool scope comes from its own launch, never the daemon's env: the gateway serves
/// acpmux's tools in the daemon, and a daemon holding a Chief turn's `CMUX_MCP_TOOLS` listed only
/// the Chief's tools, no `bg_stop`, to every chat with no list of its own (2026-12-03). Outside a
/// scope (`acpmux tools-mcp` run by a harness) the process env is the chat's own, read as before.
#[tokio::test]
async fn a_chats_tool_list_never_falls_back_to_the_daemons() {
    let daemon = |key: &str| Some(format!("daemon {key}"));
    for key in crate::config::CHIEF_TOOL_SCOPE_ENV {
        let none = scope(HashMap::new(), async { var_in(key, daemon) }).await;
        assert_eq!(none, None, "{key}: the daemon's value reached a chat with none");
        let own = HashMap::from([(key.to_owned(), "chat".to_owned())]);
        assert_eq!(scope(own, async { var_in(key, daemon) }).await.as_deref(), Some("chat"));
        assert_eq!(var_in(key, daemon), daemon(key), "{key}: a harness's own server");
    }
    // Any other key still falls back to the process env, as a child of the daemon would.
    let path = scope(HashMap::new(), async { var_in("PATH", daemon) }).await;
    assert_eq!(path, daemon("PATH"));
}

#[test]
fn a_scoped_chat_never_adopts_the_launchers_chief_marker() {
    for key in ["CMUX_CHIEF_OWNER_SOCKET", "CMUX_CHIEF_HOME"] {
        let inherited = |_: &str| Some("/launcher".into());
        assert_eq!(sync_scope(HashMap::new(), || var_in(key, inherited)), None);
        assert_eq!(var_in(key, inherited).as_deref(), Some("/launcher"));
    }
}
