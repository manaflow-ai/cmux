//! RFD 0181 B7 end to end: a chat with its namespace manifest on (`ACPMUX_SESSION_MANIFEST=1`)
//! moved by the real `acpmux session move` between two real daemons, each in its own home with
//! its own socket and state, over the stand-in ssh of `session_move.rs`. Steps 1-10 were each
//! unit-tested; this is the whole path at once:
//!
//! - the chat's plain folder and its files arrive in the same place under the target's home;
//! - its manifest (folder, tools, env names) travels with it and is rebound to that folder there,
//!   not derived again;
//! - the env ask is answered: the target names the env it lacks before anything is frozen;
//! - `--send-env` sets that value for the chat's agent there, and the value is in no file of
//!   either home (logs, `session.json`, the manifest, the move's record) and not in the CLI's
//!   output;
//! - the source keeps a closed row that names where the chat went.
//!
//! Leo, 2026-11-25: "Ok well we can't be letting important rfds like that take breaks unless I
//! put in fleet wide pauses, esp when this is stuff that materially improves the app"
use super::session_move::prompt;
use super::*;

const SWITCH: (&str, &str) = ("ACPMUX_SESSION_MANIFEST", "1");
/// A name the source's harness profile gives the agent and the target's does not.
const NAME: &str = "MOVE_E2E_TOKEN";
/// The value the person offers from their own shell: never written anywhere.
const SECRET: &str = "e2e-offered-value-7f3a91c2";

/// The `session.json` of chat `id` under `home`, wherever the store keeps it.
fn meta_of(home: &Path, id: &str) -> Option<Value> {
    let mut stack = vec![home.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else { continue };
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(kind) = entry.file_type() else { continue };
            if kind.is_dir() {
                stack.push(path);
            } else if path.file_name().is_some_and(|n| n == "session.json")
                && let Ok(text) = std::fs::read_to_string(&path)
                && let Ok(meta) = serde_json::from_str::<Value>(&text)
                && meta["id"] == id
            {
                return Some(meta);
            }
        }
    }
    None
}

/// The chat's manifest under `home` once it records `NAME` (its first start keeps the env names
/// after the launch), waited for up to 20 s.
async fn manifest_with_env(home: &Path, id: &str) -> Value {
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    loop {
        let manifest = meta_of(home, id).map(|m| m["manifest"].clone()).unwrap_or(Value::Null);
        let names = manifest["env"].as_array().cloned().unwrap_or_default();
        if names.iter().any(|n| n == NAME) {
            return manifest;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "the chat's manifest never recorded {NAME}: {manifest}; the chats under {}: {:?}",
            home.display(),
            metas_under(home)
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

/// Each `session.json` under `home`: its path, `id`, `cwd` and `manifest`, for a failure's message.
fn metas_under(home: &Path) -> Vec<String> {
    let mut found = Vec::new();
    let mut stack = vec![home.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else { continue };
        for entry in entries.flatten() {
            let path = entry.path();
            if entry.file_type().is_ok_and(|k| k.is_dir()) {
                stack.push(path);
            } else if path.file_name().is_some_and(|n| n == "session.json") {
                let meta: Value = std::fs::read_to_string(&path)
                    .ok()
                    .and_then(|t| serde_json::from_str(&t).ok())
                    .unwrap_or(Value::Null);
                found.push(format!(
                    "{} id={} cwd={} manifest={}",
                    path.display(),
                    meta["id"],
                    meta["cwd"],
                    meta["manifest"]
                ));
            }
        }
    }
    found
}

/// Every file under `root` (and a live daemon's stderr) holding `needle`.
fn files_holding(root: &Path, needle: &[u8]) -> Vec<PathBuf> {
    let mut found = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else { continue };
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(kind) = entry.file_type() else { continue };
            if kind.is_dir() {
                stack.push(path);
            } else if kind.is_file()
                && std::fs::read(&path).is_ok_and(|b| b.windows(needle.len()).any(|w| w == needle))
            {
                found.push(path);
            }
        }
    }
    found
}

/// What a live daemon wrote to its stderr (its log), when this system shows it: the spawn
/// unlinks the file once the daemon listens, so it is read through the daemon's fd 2.
fn daemon_log(daemon: &Daemon) -> Vec<u8> {
    std::fs::read(format!("/proc/{}/fd/2", daemon.child.id())).unwrap_or_default()
}

#[tokio::test]
async fn a_manifest_chat_moves_with_its_folder_tools_env_ask_and_offered_value() {
    let target = Daemon::with_env("mfe-t", None, json!({}), &[SWITCH], "approve-all").await;
    let own = json!({NAME: "the-sources-own-value"});
    let source = Daemon::with_env("mfe-s", Some(&target), own, &[SWITCH], "approve-all").await;
    let folder = source.home.join("project");
    std::fs::create_dir(&folder).unwrap();
    std::fs::write(folder.join("notes.txt"), "the chat's own file").unwrap();

    let mut src = Rpc::connect(&source.socket).await;
    let made = src.call("session/new", json!({"cwd": folder, "mcpServers": []})).await;
    let id = made["sessionId"].as_str().unwrap().to_owned();
    src.call("session/prompt", prompt(&id, "p-hi", "hi")).await;
    let recorded = manifest_with_env(&source.home, &id).await;
    assert_eq!(recorded["folder"], folder.to_string_lossy().as_ref(), "{recorded}");

    // The person's own shell (no session env: `cli_caller::in_session_env`), its HOME the
    // source's, so the plain folder maps to the same place under the target's home.
    let mut command = daemon_env::tokio_command(&source.home, daemon_env::Agents::Deny);
    command
        .args(["--json", "session", "move", &id, "--machine", "target", "--send-env", NAME])
        .env(
            "PATH",
            format!("{}:{}", source.home.join("bin").display(), daemon_env::bare_path(&[])),
        )
        .env("HOME", &source.home)
        .env("ACPMUX_HOME", &source.home)
        .env("ACPMUX_SOCKET", &source.socket)
        .env(NAME, SECRET)
        .kill_on_drop(true);
    let out = tokio::time::timeout(Duration::from_secs(90), command.output())
        .await
        .expect("session move ended")
        .expect("run session move");
    let (stdout, stderr) =
        (String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr));
    assert!(out.status.success(), "stdout={stdout} stderr={stderr}");
    assert!(!stdout.contains(SECRET) && !stderr.contains(SECRET), "the CLI never prints it");
    let receipt: Value = serde_json::from_str(stdout.trim()).expect("a receipt");
    let row = &receipt["moves"][0];
    assert_eq!(row["moved"], true, "{receipt}");
    // The env ask: the target named what a start there lacks, before the freeze.
    assert_eq!(row["envLacking"], json!([NAME]), "{receipt}");

    // The folder and its files arrived, under the target's home, and the chat runs there.
    let there = target.home.join("project");
    assert_eq!(
        std::fs::read_to_string(there.join("notes.txt")).ok().as_deref(),
        Some("the chat's own file"),
        "the plain folder's files went with the chat"
    );
    let there = there.canonicalize().unwrap();
    let mut dst = Rpc::connect(&target.socket).await;
    let info = dst.call("_acpmux/info", json!({"sessionId": id})).await;
    assert_eq!(info["cwd"], there.to_string_lossy().as_ref(), "{info}");

    // The manifest travelled and holds for the folder there: its tools and env names are the
    // source's record, rebound, not a new derivation.
    let moved =
        meta_of(&target.home, &id).expect("the moved chat's session.json")["manifest"].clone();
    assert_eq!(moved["folder"], there.to_string_lossy().as_ref(), "{moved}");
    for field in ["allTools", "servers", "env"] {
        assert_eq!(moved[field], recorded[field], "the manifest's {field} came with the chat");
    }

    // Nothing either daemon kept holds the value: no log, record, manifest or session file.
    for home in [&source.home, &target.home] {
        let held = files_holding(home, SECRET.as_bytes());
        assert!(held.is_empty(), "the offered value reached disk: {held:?}");
    }
    for daemon in [&source, &target] {
        let log = daemon_log(daemon);
        assert!(!log.windows(SECRET.len()).any(|w| w == SECRET.as_bytes()), "a daemon logged it");
    }

    // The chat's agent there has it: the value the person offered, not the source's own.
    dst.call("session/prompt", prompt(&id, "p-env", &format!("env: {NAME}"))).await;
    let replies = dst.texts(&id, "agent_message_chunk").await;
    assert_eq!(replies.last().map(String::as_str), Some(&*format!("{NAME}={SECRET}")));

    // The source keeps a closed row naming where it went.
    let kept = src.call("_acpmux/info", json!({"sessionIds": [id], "row": true})).await;
    let left = &kept["rows"][0];
    assert_eq!(left["status"], "closed", "{kept}");
    assert_eq!(left["movedTo"]["host"], "target", "{kept}");
}
