use super::*;

// The environment and the override belong to the whole process.
/// Where the child's `ACPMUX_HOME` points: unset, inside its temp folder, or at a live home.
#[derive(Clone, Copy)]
enum Env {
    Unset,
    Inside,
    Outside,
}

fn in_home_process(name: &str, explicit: Env, check: impl FnOnce(&Path)) {
    const CHILD: &str = "ACPMUX_TEST_HOME_FIXTURE";
    if let Some(fixture) = std::env::var_os(CHILD) {
        check(Path::new(&fixture));
        return;
    }

    let fixture = tempfile::tempdir().unwrap();
    let name = format!("config::home_tests::{name}");
    let mut command = std::process::Command::new(std::env::current_exe().unwrap());
    command
        .args([&name, "--exact", "--nocapture"])
        .env(CHILD, fixture.path())
        .env("TMPDIR", fixture.path())
        .env("TEMP", fixture.path())
        .env("TMP", fixture.path())
        .env_remove("ACPMUX_HOME");
    match explicit {
        Env::Unset => {}
        Env::Inside => {
            command.env("ACPMUX_HOME", fixture.path().join("explicit"));
        }
        Env::Outside => {
            command
                .env("ACPMUX_HOME", "/acpmux-live-home-of-an-agent-shell")
                .env("ACPMUX_SOCKET", "/acpmux-live-home-of-an-agent-shell/acpmux.sock");
        }
    }
    let output = command.output().unwrap();
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(
        output.status.success() && stdout.contains("1 passed"),
        "{name}: {stdout}\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
fn unset_home_uses_a_private_process_directory() {
    in_home_process("unset_home_uses_a_private_process_directory", Env::Unset, |_| {
        assert!(std::env::var_os("ACPMUX_HOME").is_none());
        let path = home();
        assert_ne!(path, default_home());
        assert!(default_home().starts_with(&path), "{}", default_home().display());
        if let Some(account) = dirs::home_dir() {
            assert!(!path.starts_with(default_home_in(&account)));
        }
        assert!(path.starts_with(std::env::temp_dir()));
        assert!(path.is_dir());
        assert_eq!(path, std::thread::spawn(home).join().unwrap());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(path.metadata().unwrap().permissions().mode() & 0o777, 0o700);
        }
    });
}

#[test]
fn process_override_wins_over_the_fallback() {
    in_home_process("process_override_wins_over_the_fallback", Env::Unset, |fixture| {
        let path = fixture.join("override");
        set_home_override(path.clone());
        assert_eq!(home(), path);
    });
}

#[test]
fn explicit_home_wins_over_the_process_override() {
    in_home_process("explicit_home_wins_over_the_process_override", Env::Inside, |fixture| {
        set_home_override(fixture.join("override"));
        assert_eq!(home(), fixture.join("explicit"));
    });
}

/// Every agent shell exports its live daemon's home and socket: a `cargo test` run from a chat
/// ignores both, so no unit test writes that home or dials that socket.
#[test]
fn a_live_home_from_the_environment_is_ignored() {
    in_home_process("a_live_home_from_the_environment_is_ignored", Env::Outside, |_| {
        assert!(std::env::var_os("ACPMUX_HOME").is_some(), "the child has the live home set");
        assert_eq!(home(), test_home());
        assert!(env_path("ACPMUX_HOME").is_none());
        assert!(env_path("ACPMUX_SOCKET").is_none());
        #[cfg(unix)]
        assert!(!socket_path().starts_with("/acpmux-live-home-of-an-agent-shell"));
    });
}
