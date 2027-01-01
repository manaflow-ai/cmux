//! `cmux accounts shared` as a person runs it: off by default, and on, one program with the
//! terminal, the exact words and the exit code.
#![cfg(unix)]

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

struct Home(PathBuf);

impl Home {
    fn new(name: &str) -> Self {
        let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = Path::new("/tmp").join(format!("cxs-{name}-{}-{stamp}", std::process::id()));
        fs::create_dir_all(dir.join("bin")).unwrap();
        Self(dir)
    }

    /// A stand-in helper in `dir` that prints its arguments and exits with 7.
    fn helper(&self, dir: &str) {
        let file = self.0.join(dir).join("cmux-cloud-accounts");
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(&file, "#!/bin/sh\nprintf '<%s>' \"$@\"\nexit 7\n").unwrap();
        fs::set_permissions(&file, fs::Permissions::from_mode(0o755)).unwrap();
    }

    fn settings(&self, text: &str) {
        fs::write(self.0.join("settings.json"), text).unwrap();
    }

    fn run(&self, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
            .args(["accounts", "shared"])
            .args(args)
            .current_dir(&self.0)
            .env_clear()
            .env("PATH", format!("{}:/usr/bin:/bin", self.0.join("bin").display()))
            .env("HOME", &self.0)
            .env("TMPDIR", &self.0)
            .env("XDG_RUNTIME_DIR", &self.0)
            .env("LC_ALL", "C")
            .env("CMUX_NEXT_CONFIG_FILE", self.0.join("settings.json"))
            .env("CMUX_TUI_CONFIG", self.0.join("config.json"))
            .stdin(Stdio::null())
            .output()
            .unwrap()
    }
}

impl Drop for Home {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

#[test]
fn off_by_default_never_starts_the_helper() {
    let home = Home::new("off");
    home.helper("bin");
    for args in [&[][..], &["add", "claude"], &["remove", "a1"], &["--json"]] {
        let output = home.run(args);
        assert_eq!(output.status.code(), Some(1), "{args:?}");
        assert!(output.stdout.is_empty(), "{args:?}: {}", text(&output.stdout));
        assert!(text(&output.stderr).contains("sharedAccounts"), "{}", text(&output.stderr));
    }
    let help = home.run(&["--help"]);
    assert!(help.status.success());
    assert!(text(&help.stdout).contains("off by default"));
}

#[test]
fn on_hands_the_words_to_the_helper_and_returns_its_exit_code() {
    let home = Home::new("on");
    home.settings(r#"{"cloud": {"sharedAccounts": true}}"#);
    home.helper("bin");
    let output = home.run(&["add", "codex", "--for", "api,web"]);
    assert_eq!(text(&output.stdout), "<add><codex><--for><api,web>", "{}", text(&output.stderr));
    assert_eq!(output.status.code(), Some(7));
    assert_eq!(text(&home.run(&["--json"]).stdout), "<list><--json>");

    let refused = home.run(&["add", "claude", "--api-key", "SECRET"]);
    assert_eq!(refused.status.code(), Some(2));
    assert!(refused.stdout.is_empty());
    assert!(!text(&refused.stderr).contains("SECRET"), "{}", text(&refused.stderr));
}

#[test]
fn on_finds_the_helper_in_local_bin_or_says_what_is_missing() {
    let home = Home::new("find");
    home.settings(r#"{"cloud": {"sharedAccounts": true}}"#);
    let missing = home.run(&[]);
    assert_eq!(missing.status.code(), Some(3));
    assert!(text(&missing.stderr).contains("not installed"), "{}", text(&missing.stderr));
    home.helper(".local/bin");
    assert_eq!(text(&home.run(&[]).stdout), "<list>");
}
