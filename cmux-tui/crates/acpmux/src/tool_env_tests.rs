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
