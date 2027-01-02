//! `DisableFileTransfer`, forced by an administrator, for the `cmux link` commands that copy files or
//! folders between this machine and another. The app, the Cloud starts and the chat moves all run
//! these commands, so this is the one place the lock holds for them.

use std::time::Duration;

use serde_json::{Value, json};

const POLICY: &str = "DisableFileTransfer";
/// How often a server that keeps copying looks at the policy again.
const RECHECK: Duration = Duration::from_secs(5);

/// The exit code of `cmux link ARGS` when it would copy files and an administrator forbids that.
/// Says so as these commands say every refusal: one JSON line on stdout, exit 1.
pub(super) fn refused(args: &[String]) -> Option<i32> {
    let line = copies_files(args).then(refusal).flatten()?;
    // `offload`'s stdout is the command's own: its line goes to stderr.
    if args.first().is_some_and(|action| action == "offload") {
        eprintln!("{line}");
    } else {
        println!("{line}");
    }
    Some(1)
}

/// The JSON line of a copy that an administrator forbids; None when nobody does.
pub(super) fn refusal() -> Option<Value> {
    let error = crate::localization::catalog().remote_client.cp_managed_off;
    cmux_config::managed::locked(POLICY).then(
        || json!({"ok": false, "error": error, "error_code": "policy.file_transfer_disabled"}),
    )
}

/// Whether `cmux link ARGS` copies files between this machine and another. Help, status, stopping,
/// letting go, and undoing an earlier sync from this machine's own copies do not. Neither does
/// `memory`, the person's own account data, whose pull also clears what they revoked.
fn copies_files(args: &[String]) -> bool {
    let word = |at: usize| args.get(at).map(String::as_str);
    let Some(verb) = word(1).filter(|verb| !is_help(verb)) else { return false };
    let help = word(2).is_some_and(is_help);
    match word(0) {
        Some("sync") => !matches!(verb, "history" | "undo" | "restore"),
        Some("project") => matches!(verb, "serve" | "back"),
        Some("live") => matches!(verb, "start" | "serve"),
        Some("offload") => true,
        Some("seed") => {
            !help
                && !args.iter().any(|arg| matches!(arg.as_str(), "--status" | "--undo"))
                && matches!(
                    verb,
                    "push" | "clone" | "pull" | "fetch" | "move" | "promote" | "copy-rest"
                )
        }
        Some("access") => match verb {
            "grant" | "sync" | "upload" => true,
            "answer" => args.iter().any(|arg| matches!(arg.as_str(), "--allow" | "--always")),
            _ => false,
        },
        // A chat may still move; its folder may not go with it.
        Some("agent") => verb == "move" && args.iter().any(|arg| arg == "--sync"),
        _ => false,
    }
}

fn is_help(word: &str) -> bool {
    matches!(word, "-h" | "--help" | "help")
}

/// Runs `stop` once an administrator forbids file transfer, for a server that goes on copying after
/// its command was let through (`live serve`, `project serve`).
pub(super) fn when_forbidden(stop: Box<dyn FnOnce(&'static str) + Send>) {
    let watch = move || {
        while !cmux_config::managed::locked(POLICY) {
            std::thread::sleep(RECHECK);
        }
        stop(crate::localization::catalog().remote_client.cp_managed_off);
    };
    if let Err(error) = std::thread::Builder::new().name("managed-transfer".into()).spawn(watch) {
        eprintln!("cmux link: the file transfer policy is not watched: {error}");
    }
}

#[cfg(test)]
mod tests {
    use super::copies_files;

    fn asks(line: &str) -> bool {
        copies_files(&line.split(' ').map(str::to_owned).collect::<Vec<_>>())
    }

    #[test]
    fn every_command_that_copies_files_is_named() {
        for line in [
            "sync push --socket S /a /b",
            "sync pull --socket S /a /b",
            "project serve --socket S --at /w /a",
            "project back --socket S --at /w /a",
            "live start --socket S --at /w /a",
            "live serve --socket S --at /w /a",
            "offload --socket S -- make --help",
            "seed push --socket S /a /b",
            "seed clone --socket S --repo a/b /b",
            "seed pull --socket S /a /b",
            "seed fetch --socket S /a /b",
            "seed move --from-socket S --socket T /a /b",
            "seed promote --socket S /a /b",
            "seed copy-rest --socket S --job j /a /b",
            "access grant --socket S --machine m --session s --remote-root /r /a",
            "access sync --socket S --machine m",
            "access upload --socket S --remote-root /r /a",
            "access answer --socket S --machine m --session s --request r --allow /a --target /b",
            "agent move --from-socket S --sync push --sync-socket T",
        ] {
            assert!(asks(line), "{line}");
        }
    }

    #[test]
    fn looking_stopping_and_letting_go_stay_possible() {
        for line in [
            "sync",
            "sync --help",
            "sync undo /a /b",
            "project status",
            "project stop --at /w",
            "project release --socket S --at /w /a",
            "live stop --at /w",
            "live status",
            "offload --help",
            "seed push --help",
            "seed promote --undo /a /b",
            "access revoke --machine m --session s --all",
            "access answer --socket S --machine m --session s --request r --deny",
            "agent move --from-socket S",
            "agent preflight --from-socket S",
            "memory pull --head H",
            "status",
        ] {
            assert!(!asks(line), "{line}");
        }
    }

    /// `cmux ssh --repo` seeds its folder without a `cmux link` command. The policy is the
    /// process's, so the test runs itself again with it.
    #[test]
    fn a_folder_seeded_by_ssh_is_refused_too() {
        const CHILD: &str = "CMUX_TEST_POLICY_CHILD";
        let policy = std::env::temp_dir().join(format!("seeded-by-ssh-{}", std::process::id()));
        if std::env::var_os(CHILD).is_none() {
            let text = if cfg!(target_os = "macos") {
                "<plist version=\"1.0\"><dict><key>DisableFileTransfer</key><true/></dict></plist>"
            } else {
                r#"{"DisableFileTransfer": true}"#
            };
            std::fs::write(&policy, text).unwrap();
            let ran = cmux_process::Command::new(std::env::current_exe().unwrap())
                .args(["a_folder_seeded_by_ssh_is_refused_too", "--nocapture"])
                .env(CHILD, "1")
                .env("CMUX_NEXT_MANAGED_PREFS_FILE", &policy)
                .output()
                .unwrap();
            let _ = std::fs::remove_file(&policy);
            let said = String::from_utf8_lossy(&ran.stdout).into_owned();
            assert!(ran.status.success() && said.contains("1 passed"), "{said}");
            return;
        }
        let nowhere = std::path::Path::new("/nonexistent");
        let answer = crate::link::seed_repo(nowhere, nowhere, "/work");
        assert_eq!(answer["error_code"], "policy.file_transfer_disabled", "{answer}");
    }
}
