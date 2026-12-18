//! Tests that `agy acp --login` never opens a duplicate browser tab beside cmux's own open.

use super::super::*;

fn tmp_dir(name: &str) -> PathBuf {
    let p = std::env::temp_dir().join(format!(
        "cmux-agy-login-test-{name}-{}-{}",
        std::process::id(),
        now_nanos()
    ));
    std::fs::create_dir_all(&p).unwrap();
    p
}

fn stub(dir: &Path, name: &str, body: &str) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let path = dir.join(name);
    std::fs::write(&path, format!("#!/bin/sh\n{body}")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

/// `agy acp --login` ignores `BROWSER=true` and `NO_OPEN_BROWSER=1` on macOS and invokes `open`
/// directly via `PATH`, which caused a duplicate Google sign-in tab beside cmux's own open.
/// Verify acpmux intercepts `open` and `xdg-open` ahead of `PATH` and sets `NO_BROWSER=true` so
/// the CLI never launches a browser tab of its own and only the single cmux caller opens it.
#[tokio::test]
async fn antigravity_sign_in_suppresses_cli_browser_launch() {
    let root = tmp_dir("no-duplicate-open");
    let home = root.join("home");
    let store = home.join(".gemini");
    let canary_bin = root.join("canary-bin");
    let canary_log = root.join("canary-open.log");
    let env_log = root.join("env.log");
    std::fs::create_dir_all(&store).unwrap();
    std::fs::create_dir_all(&canary_bin).unwrap();

    for tool in ["open", "xdg-open"] {
        let _ = stub(
            &canary_bin,
            tool,
            &format!("printf '%s %s\\n' {tool} \"$*\" >> {}\nexit 0\n", canary_log.display()),
        );
    }
    let google_url = "https://accounts.google.com/o/oauth2/auth?client_id=test&state=abc123";
    let program = stub(
        &root,
        "agy",
        &format!(
            "printf 'NO_BROWSER=%s\\n' \"$NO_BROWSER\" > {}\n\
             open '{google_url}'\n\
             xdg-open '{google_url}'\n\
             printf 'Open this link in a browser to log in with Google:\\n\\n  {google_url}\\n'\n\
             read code\n",
            env_log.display(),
        ),
    );
    let m = Machine { root: root.clone(), home: home.clone() };
    let mut cli = Cli { program: program.display().to_string(), ..Cli::default() };
    cli.env.insert("HOME".into(), home.display().to_string());
    cli.env.insert("GEMINI_HOME".into(), store.display().to_string());
    cli.env.insert("PATH".into(), format!("{}:/usr/bin:/bin", canary_bin.display()));

    let started = start_in(&m, &cli, Agent::Antigravity, None, None).await.expect("started");
    assert_eq!(started.url, google_url);
    assert!(!started.opens_itself);
    assert!(started.needs_code);
    assert!(
        !canary_log.exists(),
        "CLI must not reach system open/xdg-open (would open a duplicate tab): {:?}",
        std::fs::read_to_string(&canary_log)
    );
    assert_eq!(std::fs::read_to_string(&env_log).unwrap().trim(), "NO_BROWSER=true");
    assert!(cancel(&started.login_id));
    let _ = std::fs::remove_dir_all(&root);
}
