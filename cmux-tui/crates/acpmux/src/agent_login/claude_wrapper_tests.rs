//! Regression test: Claude auth commands (`auth login`, `auth status`, `auth logout`) set
//! `SR2_CLAUDE_WRAPPED=1` so an `sr2` wrapper on PATH execs the real `claude` CLI directly.

#![cfg(unix)]

use super::super::{Agent, Cli, Machine, cancel, claude_status, sign_out_in, start_in};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

fn temp_dir(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "acpmux-agent-login-{tag}-{}-{}",
        std::process::id(),
        uuid::Uuid::now_v7()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn stub_script(dir: &Path, name: &str, body: &str) -> PathBuf {
    let path = dir.join(name);
    std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

#[tokio::test]
async fn claude_auth_commands_bypass_sr2_wrapper() {
    let root = temp_dir("claude-sr2-bypass");
    let home = root.join("home");
    let store = home.join(".claude");
    std::fs::create_dir_all(&store).unwrap();
    let program = stub_script(
        &root,
        "claude",
        r#"if [ "${SR2_CLAUDE_WRAPPED:-}" != "1" ]; then
  echo "subrouter: sr2 claude2 runs the Claude TUI only in a cmux terminal" >&2
  exit 1
fi
case "$1 $2" in
  "auth login")
    echo 'visit: https://claude.com/cai/oauth/authorize?code=true&state=s2 '
    read code
    exit 0
    ;;
  "auth status")
    echo '{"loggedIn":true,"authMethod":"claude.ai"}'
    exit 0
    ;;
  "auth logout")
    exit 0
    ;;
  *)
    exit 1
    ;;
esac"#,
    );
    let m = Machine { root: root.clone(), home: home.clone() };
    let mut cli = Cli { program: program.display().to_string(), ..Cli::default() };
    cli.env.insert("HOME".into(), home.display().to_string());
    cli.env.insert("CLAUDE_CONFIG_DIR".into(), store.display().to_string());

    let started = start_in(&m, &cli, Agent::Claude, Some(&store), None).await.expect("started");
    assert!(cancel(&started.login_id));

    let status = claude_status(&m, &cli).await.expect("status");
    assert_eq!(status["signedIn"], true);

    sign_out_in(&cli, Agent::Claude, Some(&store)).await.expect("signed out");
    let _ = std::fs::remove_dir_all(&root);
}
