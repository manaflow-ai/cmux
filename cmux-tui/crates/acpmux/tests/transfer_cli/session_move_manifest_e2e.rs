//! RFD 0181 B7 end to end: a chat with its namespace manifest on (`ACPMUX_SESSION_MANIFEST=1`)
//! moved by the real `acpmux session move` between two real daemons, each in its own home with
//! its own socket and state, over the stand-in ssh of `session_move.rs`. Steps 1-10 were each
//! unit-tested; this is the whole path at once:
//!
//! - the chat's plain folder and its files arrive in the same place under the target's home;
//! - its manifest travels with it and is rebound to that folder there (`_acpmux/info` shows
//!   its env names only for a manifest that holds for the chat's folder);
//! - the env ask is answered: the target names the env it lacks before anything is frozen;
//! - `--send-env` sets that value for the chat's agent there, and the value is in no file of
//!   either home (logs, `session.json`, the manifest, the move's record) and not in the CLI's
//!   output;
//! - the source keeps a closed row that names where the chat went;
//! - the target re-derives none of the chat's setup (`manifestDerives`: tool listing, Codex ask,
//!   folder record all 0), where the source's first start derived it;
//! - the port its dev server showed travels too (step 18): the target's `manifestPorts` counts it
//!   recorded, and its start there found it held (`takenAtStart`), counts only, never the port.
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

/// The env names chat `id`'s manifest asks a move's target about, as `_acpmux/info` shows them
/// (`manifestEnv.names`, `session_manifest::env_to_ask`): shown only while the manifest is on and
/// holds for the chat's folder, so names there mean the record is kept for where the chat runs.
async fn manifest_env(rpc: &mut Rpc, id: &str) -> Value {
    let info = rpc.call("_acpmux/info", json!({"sessionId": id})).await;
    info["manifestEnv"]["names"].clone()
}

/// [`manifest_env`] once it names `NAME` (the first start keeps the env names after its launch),
/// waited for up to 20 s.
async fn manifest_with_env(rpc: &mut Rpc, id: &str) -> Value {
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    loop {
        let names = manifest_env(rpc, id).await;
        if names.as_array().is_some_and(|n| n.iter().any(|n| n == NAME)) {
            return names;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "the chat's manifest never recorded {NAME}: {names}"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

/// Chat `id`'s `manifestPorts` once it records `n` ports (a preview watch finds the server
/// listening within a few seconds), waited for up to 30 s.
async fn ports_recorded(rpc: &mut Rpc, id: &str, n: u64) -> Value {
    let deadline = std::time::Instant::now() + Duration::from_secs(30);
    loop {
        let info = rpc.call("_acpmux/info", json!({"sessionId": id})).await;
        let ports = info["manifestPorts"].clone();
        if ports["recorded"].as_u64() == Some(n) {
            return ports;
        }
        assert!(
            std::time::Instant::now() < deadline,
            "chat {id} never recorded {n} ports: {ports}"
        );
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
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
    let recorded = manifest_with_env(&mut src, &id).await;
    // The tool settings its manifest holds (`manifestTools`), read on the source before the move.
    let tools = src.call("_acpmux/info", json!({"sessionId": id})).await["manifestTools"].clone();
    assert!(tools.is_object(), "the manifest shows its tool settings: {tools}");
    // The source derived its setup at the chat's first start (the before number, step 14).
    let first = src.call("_acpmux/info", json!({"sessionId": id})).await["manifestDerives"].clone();
    assert!(first["toolListing"].as_u64() >= Some(1), "the first start derived: {first}");
    assert_eq!(first["folderRecorded"], 1, "the first start recorded the folder: {first}");
    // Its dev server (step 18): a loopback listener this test holds through the move, as a server
    // the chat started would go on running; the preview records its port in the manifest.
    let server = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = server.local_addr().unwrap().port();
    let said = format!("dev-server: {} {port}", source.home.join("dev-server.output").display());
    src.call("session/prompt", prompt(&id, "p-dev", &said)).await;
    let shown = ports_recorded(&mut src, &id, 1).await;
    assert!(!shown.to_string().contains(&port.to_string()), "no port number shown: {shown}");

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

    // The manifest travelled and holds for the folder there: the target shows the same env
    // names, which it shows only for a manifest whose folder is the chat's (`rebind`).
    assert_eq!(manifest_env(&mut dst, &id).await, recorded, "the manifest came with the chat");
    // The same tool settings arrived, for the folder there (step 13: the tool listing, the MCP
    // server names and Codex's answer were carried, not derived again).
    let mut expected = tools.clone();
    expected["folder"] = json!(there);
    assert_eq!(info["manifestTools"], expected, "the tool settings came with the chat: {info}");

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

    // B7's measure (step 14): the target, a daemon that ran nothing else, re-derived none of the
    // chat's setup over the move and the turn there: no tool listing, no Codex ask, no new folder
    // record.
    let there = dst.call("_acpmux/info", json!({"sessionId": id})).await["manifestDerives"].clone();
    assert_eq!(
        there,
        json!({"toolListing": 0, "codexAsked": 0, "folderRecorded": 0}),
        "the target re-derived setup (the source's first start: {first})"
    );

    // The port travelled (step 18): the target counts it recorded, and its start there, a
    // daemon that started nothing else, found it held by the server this test still runs.
    let ports = ports_recorded(&mut dst, &id, 1).await;
    assert_eq!(ports["takenAtStart"], 1, "the target's start found the port held: {ports}");
    assert!(!ports.to_string().contains(&port.to_string()), "no port number shown: {ports}");
    drop(server);

    // The source keeps a closed row naming where it went.
    let kept = src.call("_acpmux/info", json!({"sessionIds": [id], "row": true})).await;
    let left = &kept["rows"][0];
    assert_eq!(left["status"], "closed", "{kept}");
    assert_eq!(left["movedTo"]["host"], "target", "{kept}");
}
