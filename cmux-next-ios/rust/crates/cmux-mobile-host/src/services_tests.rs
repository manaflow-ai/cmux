use super::*;

#[test]
fn upload_completion_recovers_interrupted_publication_and_checks_bytes() {
    let folder = tempfile::tempdir().unwrap();
    let parts = upload_parts_dir(folder.path(), "phone").unwrap();
    let part = parts.join(".recovery.part");
    let receipt = parts.join(".recovery.done");
    std::fs::write(folder.path().join("a.txt"), "old").unwrap();
    std::fs::write(&part, "new").unwrap();
    // Simulate process loss after the second hard link and during receipt
    // serialization. The partial temporary receipt is never authoritative.
    let published = link_upload(folder.path(), "a.txt", &part).unwrap();
    std::fs::write(parts.join(".recovery.interrupted.part"), "{broken").unwrap();
    let hash = format!("{:x}", Sha256::digest(b"new"));
    let recovered =
        publish_resumable_upload(folder.path(), "a.txt", &part, &receipt, 3, Some(&hash)).unwrap();
    assert_eq!(recovered, published);
    assert!(!folder.path().join("a 3.txt").exists());
    assert!(!part.exists());
    assert_eq!(
        completed_upload(&receipt, folder.path(), "a.txt", 3, Some(&hash)).unwrap(),
        Some(published.clone())
    );
    let wrong_hash = "0".repeat(64);
    assert!(completed_upload(&receipt, folder.path(), "a.txt", 3, Some(&wrong_hash)).is_err());
    // Same inode, same size is insufficient proof of completion.
    std::fs::write(&published, "bad").unwrap();
    assert!(completed_upload(&receipt, folder.path(), "a.txt", 3, Some(&hash)).is_err());
}

#[test]
fn upload_completion_refuses_legacy_hashless_and_partial_receipts() {
    let folder = tempfile::tempdir().unwrap();
    let parts = upload_parts_dir(folder.path(), "phone").unwrap();
    let receipt = parts.join(".legacy.done");
    let published = folder.path().join("a.txt");
    std::fs::write(&published, b"new").unwrap();
    let meta = std::fs::metadata(&published).unwrap();
    let legacy = serde_json::json!({
        "name": "a.txt", "size": 3, "file": "a.txt",
        "device": meta.dev(), "inode": meta.ino()
    });
    let hash = format!("{:x}", Sha256::digest(b"new"));
    // Development receipts without a recorded digest cannot establish the
    // original content. Never silently upgrade them from current bytes.
    for bytes in [serde_json::to_vec(&legacy).unwrap(), b"{broken".to_vec()] {
        std::fs::write(&receipt, &bytes).unwrap();
        for supplied in [None, Some(hash.as_str())] {
            assert!(completed_upload(&receipt, folder.path(), "a.txt", 3, supplied).is_err());
        }
        assert_eq!(std::fs::read(&receipt).unwrap(), bytes);
        assert_eq!(std::fs::read(&published).unwrap(), b"new");
    }
}

#[test]
fn upload_parts_stay_inside_authorized_folder_and_are_private() {
    use std::os::unix::fs::PermissionsExt;
    let workspace = tempfile::tempdir().unwrap();
    let folder = workspace.path().join("project");
    std::fs::create_dir(&folder).unwrap();
    // A publish folder resolving to the workspace root used to stage in
    // its parent. The caller may pass precisely that authorized root.
    let parts = upload_parts_dir(&folder, "phone-a").unwrap();
    assert_eq!(parts.parent(), Some(std::fs::canonicalize(&folder).unwrap().as_path()));
    assert_eq!(std::fs::metadata(&parts).unwrap().permissions().mode() & 0o777, 0o700);
    let other = upload_parts_dir(&folder, "phone-b").unwrap();
    assert_ne!(parts, other);
    // Existing permissive staging directories are made private again.
    std::fs::set_permissions(&parts, std::fs::Permissions::from_mode(0o755)).unwrap();
    upload_parts_dir(&folder, "phone-a").unwrap();
    assert_eq!(std::fs::metadata(parts).unwrap().permissions().mode() & 0o777, 0o700);
}

#[test]
fn upload_parts_refuse_symlink_aliases_between_devices() {
    let workspace = tempfile::tempdir().unwrap();
    let first = upload_parts_dir(workspace.path(), "phone-a").unwrap();
    let alias = workspace.path().join(format!(".parts-{:x}", Sha256::digest(b"phone-b")));
    std::os::unix::fs::symlink(&first, &alias).unwrap();
    assert!(upload_parts_dir(workspace.path(), "phone-b").is_err());
}

#[test]
fn stale_cleanup_does_not_follow_file_symlinks() {
    let workspace = tempfile::tempdir().unwrap();
    let folder = workspace.path().join("parts");
    let outside = workspace.path().join("outside.part");
    std::fs::create_dir(&folder).unwrap();
    std::fs::write(&outside, b"keep").unwrap();
    std::os::unix::fs::symlink(&outside, folder.join(".stale.part")).unwrap();

    cleanup_stale_upload_parts(&folder);

    assert!(outside.exists());
    assert!(folder.join(".stale.part").exists());
}

#[test]
fn stale_cleanup_keeps_descriptor_when_folder_path_is_replaced() {
    use std::os::unix::fs::symlink;

    let workspace = tempfile::tempdir().unwrap();
    let folder = workspace.path().join("parts");
    let moved = workspace.path().join("parts-moved");
    let outside = workspace.path().join("outside");
    std::fs::create_dir(&folder).unwrap();
    std::fs::create_dir(&outside).unwrap();
    let stale = folder.join(".old.part");
    let victim = outside.join(".victim.part");
    std::fs::write(&stale, b"old").unwrap();
    std::fs::write(&victim, b"keep").unwrap();
    let old = std::time::SystemTime::now() - UPLOAD_PART_MAX_AGE - Duration::from_secs(1);
    std::fs::File::open(&stale).unwrap().set_modified(old).unwrap();
    std::fs::File::open(&victim).unwrap().set_modified(old).unwrap();

    let directory = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(&folder)
        .unwrap();
    std::fs::rename(&folder, &moved).unwrap();
    symlink(&outside, &folder).unwrap();

    cleanup_stale_upload_parts_fd(&directory);

    assert!(!moved.join(".old.part").exists());
    assert!(victim.exists(), "cleanup must not follow a replaced folder path");
}

/// The query is the bytes hostd always sent, its capability names now from the registry.
#[test]
fn surface_query_is_unchanged() {
    assert_eq!(
        surface_query(),
        "{\"cmd\":\"set-client-info\",\"id\":\"cmux-mobile-surface-hello\",\"name\":\"cmux-mobile-host\",\"kind\":\"cli\",\"capabilities\":[\"conversation-tabs-v1\",\"page-tabs-v1\"]}\n{\"cmd\":\"list-workspaces\",\"id\":\"cmux-mobile-surface\"}\n"
    );
}

/// A reply in one frame past tungstenite's default 16 MiB frame limit reads whole: an older
/// acpmux sends its whole watch list so (24.8 MB on one Mac, 2026-11-06), and the push
/// watcher dropped it and asked again about every minute.
#[tokio::test]
async fn the_acpmux_socket_takes_a_frame_past_16_mib() {
    use futures_util::{SinkExt as _, StreamExt as _};
    use tokio_tungstenite::tungstenite::Message as WsMessage;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("ws://{}/", listener.local_addr().unwrap());
    let reply = "x".repeat(20 << 20);
    let sent = reply.clone();
    let server = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let limits = tokio_tungstenite::tungstenite::protocol::WebSocketConfig::default()
            .max_message_size(Some(ACPMUX_MAX_MESSAGE_BYTES))
            .max_frame_size(Some(ACPMUX_MAX_MESSAGE_BYTES));
        let mut socket = tokio_tungstenite::accept_async_with_config(stream, Some(limits)).await.unwrap();
        socket.send(WsMessage::Text(sent.into())).await.unwrap();
        // Held open until the client has read the frame.
        let _ = socket.next().await;
    });
    let target = AcpmuxTarget::Fixed { url, token: None };
    let mut socket = connect_acpmux_as(&target, None).await.unwrap();
    let read = socket.next().await.expect("a frame").expect("read whole, not refused for its size");
    assert_eq!(read.into_text().unwrap().len(), reply.len());
    drop(socket);
    server.await.unwrap();
}

/// The daemon down: only the Chat Folders are shared and no Mac page loads.
#[tokio::test]
async fn with_no_daemon_the_browser_checks_fail_closed() {
    use crate::browser_policy::MacPages;
    let base = tempfile::tempdir().unwrap();
    let chat = base.path().join("chat");
    std::fs::create_dir_all(&chat).unwrap();
    let config = ServiceConfig {
        tui_socket_dir: base.path().to_path_buf(),
        default_session: "main".into(),
        default_socket: Some(base.path().join("gone.sock")),
        file_roots: vec![chat.clone()],
        acpmux: AcpmuxTarget::Fixed { url: "ws://127.0.0.1:1".into(), token: None },
        pairing: None,
        agent_tab_host: None,
        uploads_dir: base.path().join("uploads"),
        chief_socket: None,
        browser: crate::browser::BrowserConfig::default(),
        surface: Default::default(),
        viewport_sync: None,
    };
    let view = config.view().await;
    assert!(view.browser_urls.is_empty());
    assert_eq!(view.roots, vec![chat]);
}

#[test]
fn the_macs_browser_tabs_are_listed() {
    let reply = serde_json::json!({"ok": true, "data": {"workspaces": [{"screens": [{"panes": [
        {"tabs": [{"surface": 9, "kind": "browser", "url": "file:///Users/me/a%20b.html"},
                  {"surface": 10, "kind": "pty", "url": "https://not-a-browser.example/", "cwd": "/Users/me"},
                  {"surface": 11, "kind": "browser", "url": ""}]},
        {"tabs": [{"surface": 12, "kind": "browser", "url": "https://cmux.com/"},
                  {"surface": 13, "kind": "browser", "url": "https://cmux.com/"}]}]}]}]}});
    assert_eq!(
        browser_urls_in(&reply),
        vec!["file:///Users/me/a%20b.html".to_owned(), "https://cmux.com/".into()]
    );
    assert!(browser_urls_in(&serde_json::json!({"ok": false})).is_empty());
}

/// The phone reads and answers diff comment threads only of a git worktree
/// a tab of this Mac is in (at its root or below), never of another folder.
#[test]
fn diff_comments_only_of_a_worktree_a_tab_is_in() {
    let base = tempfile::tempdir().unwrap();
    let base = std::fs::canonicalize(base.path()).unwrap();
    let repo = base.join("repo");
    let other = base.join("other");
    let plain = base.join("plain");
    for dir in [repo.join(".git"), repo.join("src"), other.join(".git"), plain.clone()] {
        std::fs::create_dir_all(dir).unwrap();
    }
    let reply = serde_json::json!({"data": {"workspaces": [{"screens": [{"panes": [
        {"id": 3, "active_tab": 0, "tabs": [{"cwd": repo.join("src")}, {"cwd": plain}]}]}]}]}});
    assert!(worktree_of_a_tab(&reply, repo.to_str().unwrap()));
    assert!(!worktree_of_a_tab(&reply, other.to_str().unwrap()), "no tab is in it");
    assert!(!worktree_of_a_tab(&reply, plain.to_str().unwrap()), "not a worktree");
    assert!(!worktree_of_a_tab(&reply, base.join("gone").to_str().unwrap()));
    assert!(!worktree_of_a_tab(&serde_json::json!({"ok": false}), repo.to_str().unwrap()));
    let line = |root: &std::path::Path| {
        serde_json::to_vec(&serde_json::json!({"protocol": "cmux.protocol/2", "type": "request", "id": "r1",
            "operation": "diff.comments.list", "params": {"machine": "current", "session": "current", "root": root}}))
        .unwrap()
    };
    assert_eq!(side_requirements(&line(&repo)), Some((true, false, false)));
}

/// The forwarding loop uses the cached tree and does no socket I/O.
#[test]
fn a_phones_new_tab_line_gets_the_macs_folder() {
    let base = tempfile::tempdir().unwrap();
    let project = std::fs::canonicalize(base.path()).unwrap().join("project");
    std::fs::create_dir_all(&project).unwrap();
    let reply = serde_json::json!({"data": {"workspaces": [{"screens": [{"panes": [
        {"id": 3, "active_tab": 0, "tabs": [{"cwd": project}]}]}]}]}});
    let line =
        with_pane_folder(Some(&reply), br#"{"id":1,"cmd":"new-tab","pane":3,"cols":80,"rows":24}"#.to_vec());
    let sent: Value = serde_json::from_slice(&line).unwrap();
    assert_eq!(sent["cwd"].as_str(), project.to_str());
    let own = br#"{"id":2,"cmd":"new-tab","pane":3,"cwd":"/x"}"#.to_vec();
    assert_eq!(with_pane_folder(Some(&reply), own.clone()), own);
    let other = br#"{"id":3,"cmd":"select-tab","surface":1}"#.to_vec();
    assert_eq!(with_pane_folder(Some(&reply), other.clone()), other);
}

#[test]
fn a_phones_new_terminal_opens_in_its_panes_folder() {
    let base = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(base.path()).unwrap();
    let (project, other) = (root.join("project"), root.join("other"));
    std::fs::create_dir_all(&project).unwrap();
    std::fs::create_dir_all(&other).unwrap();
    let reply = serde_json::json!({"data": {"workspaces": [{"screens": [{"panes": [
        {"id": 7, "active_tab": 1, "tabs": [{"cwd": other}, {"cwd": project}]},
        {"id": 8, "active_tab": 0, "tabs": [{"kind": "browser"}]},
        {"id": 9, "active_tab": 0, "tabs": [{"cwd": "/"}]},
    ]}]}]}});
    let at = |pane| pane_folder(&reply, pane, Some(&root.join("home")));
    // The active tab's folder; a pane without one takes the workspace's.
    assert_eq!(at(7).as_deref(), project.to_str());
    assert_eq!(at(8).as_deref(), other.to_str());
    // Never `/` or home (or above): the daemon's default stands.
    assert_eq!(at(9), None);
    assert_eq!(pane_folder(&reply, 7, Some(&project.join("me"))), None);
    // An unknown pane: nothing.
    assert_eq!(at(42), None);
}

#[test]
fn browser_tabs_are_a_capability_only_with_a_browser_host() {
    let mut config = crate::config::ServiceConfig {
        tui_socket_dir: std::path::PathBuf::from("/tmp"),
        default_session: "main".into(),
        default_socket: None,
        file_roots: Vec::new(),
        acpmux: crate::config::AcpmuxTarget::Fixed { url: "ws://127.0.0.1:1".into(), token: None },
        pairing: None,
        agent_tab_host: None,
        uploads_dir: std::path::PathBuf::from("/tmp"),
        chief_socket: None,
        browser: crate::browser::BrowserConfig::default(),
        surface: Default::default(),
        viewport_sync: None,
    };
    assert_eq!(
        capabilities(&config),
        [
            "removal-v1",
            "file-preview-v1",
            "localhost-forward-v1",
            "localhost-hosts-v1",
            "cloud-directory-v1",
            "cloud-acpmux-v1",
            "needs-you-v1",
            "appearance-v1",
            "pair-requests-v1",
            "phone-frames-v1",
            "tab-snapshots-v1",
            "phone-page-v1",
            "mailbox-send-v1",
            "bundle-v1",
            "zstd-stream-v1",
            "api-describe-v1"
        ]
    );
    let launcher: crate::browser::Launcher =
        std::sync::Arc::new(|_| Box::pin(async { Err::<crate::browser::RunningHost, _>("none".to_owned()) }));
    config.browser = crate::browser::BrowserConfig::new(Some(launcher), 1);
    assert_eq!(
        capabilities(&config),
        [
            "removal-v1",
            "file-preview-v1",
            "localhost-forward-v1",
            "localhost-hosts-v1",
            "cloud-directory-v1",
            "cloud-acpmux-v1",
            "needs-you-v1",
            "appearance-v1",
            "pair-requests-v1",
            "phone-frames-v1",
            "tab-snapshots-v1",
            "phone-page-v1",
            "mailbox-send-v1",
            "bundle-v1",
            "zstd-stream-v1",
            "api-describe-v1",
            BROWSER_STREAM,
            BROWSER_VIDEO_TRACK
        ]
    );
}

fn cloud_link(machine: &str, team: &str, owner: bool, status: &str, ran: bool) -> control::CloudLink {
    control::CloudLink {
        machine_id: machine.into(),
        team_id: team.into(),
        name: format!("{machine} box"),
        socket: Some("/tmp/cloud.sock".into()),
        owner,
        status: status.into(),
        ran,
    }
}

#[test]
fn cloud_directory_says_paid_status_and_ran_and_never_a_socket_or_owner() {
    let mut asleep = cloud_link("m2", "t", true, "paused", true);
    asleep.socket = None;
    let snapshot = control::CloudLinks {
        paid: true,
        desktops: true,
        links: vec![
            cloud_link("m1", "t", true, "running", true),
            asleep,
            // Not owned: never listed.
            cloud_link("m3", "t", false, "running", true),
            // Listed twice: ambiguous, never listed.
            cloud_link("m4", "t", true, "running", true),
            cloud_link("m4", "t", true, "paused", true),
            // A status word the phone cannot read becomes unknown.
            cloud_link("m5", "t", true, "Run ning/../", false),
        ],
    };
    let reply = cloud_directory_reply(snapshot);
    assert_eq!(
        reply,
        serde_json::json!({"paid": true, "desktops": true, "machines": [
            {"machine_id": "m1", "team_id": "t", "name": "m1 box", "status": "running", "ran": true, "linked": true},
            {"machine_id": "m2", "team_id": "t", "name": "m2 box", "status": "paused", "ran": true, "linked": false},
            {"machine_id": "m5", "team_id": "t", "name": "m5 box", "status": "unknown", "ran": false, "linked": true},
        ]})
    );
    let text = reply.to_string();
    assert!(!text.contains("socket") && !text.contains("cloud.sock") && !text.contains("owner"));
    // An older app's snapshot: not paid, nothing has run.
    assert_eq!(
        cloud_directory_reply(control::CloudLinks::default()),
        serde_json::json!({"paid": false, "desktops": false, "machines": []})
    );
}

#[test]
fn only_one_owned_link_is_a_cloud_machine_the_phone_may_reach() {
    let owned = || cloud_link("m", "t", true, "running", true);
    assert_eq!(owned_cloud_link(vec![owned()], "m", "t").unwrap(), owned());
    for links in [
        vec![],
        vec![cloud_link("m", "t", false, "running", true)],
        vec![owned(), owned()],
        vec![cloud_link("m", "other", true, "running", true)],
    ] {
        assert_eq!(owned_cloud_link(links, "m", "t").unwrap_err().code, "forbidden");
    }
}

#[test]
fn surface_streams_cloud_desktops_only_with_a_surface_source() {
    let launcher: crate::browser::Launcher =
        std::sync::Arc::new(|_| Box::pin(async { Err::<crate::browser::RunningHost, _>("none".to_owned()) }));
    let mut config = crate::config::ServiceConfig {
        tui_socket_dir: std::path::PathBuf::from("/tmp"),
        default_session: "main".into(),
        default_socket: None,
        file_roots: Vec::new(),
        acpmux: crate::config::AcpmuxTarget::Fixed { url: "ws://127.0.0.1:1".into(), token: None },
        pairing: None,
        agent_tab_host: None,
        uploads_dir: std::path::PathBuf::from("/tmp"),
        chief_socket: None,
        browser: crate::browser::BrowserConfig::default(),
        surface: Default::default(),
        viewport_sync: None,
    };
    assert!(!capabilities(&config).contains(&CLOUD_DESKTOP));
    config.surface = crate::surface::SurfaceConfig::new(Some(launcher), 1);
    assert!(capabilities(&config).ends_with(&[SURFACE_STREAM, CLOUD_DESKTOP]));
    // A Mac whose app cannot stream simulators still streams Cloud desktops, and never says
    // `surface-stream-v1` (its phone would wait on a simulator that never opens).
    config.surface = config.surface.clone().without_simulators();
    assert!(!capabilities(&config).contains(&SURFACE_STREAM));
    assert!(capabilities(&config).ends_with(&[CLOUD_DESKTOP]));
    assert!(!capabilities(&config).contains(&MAC_DISPLAY));
    // The app that also captures this Mac's displays says so (`CMUX_MOBILE_MAC_DISPLAY=1`).
    config.surface = config.surface.clone().with_mac_display();
    assert!(capabilities(&config).ends_with(&[CLOUD_DESKTOP, MAC_DISPLAY]));
    // No source at all: no display either.
    config.surface = crate::surface::SurfaceConfig::default().with_mac_display();
    assert!(!capabilities(&config).contains(&MAC_DISPLAY));
}

/// Everything `version` can list is a host name in the registry, and every host name there
/// is one `version` can list.
#[test]
fn version_capabilities_are_the_registry_host_names() {
    let listed: Vec<&str> = CAPABILITIES
        .iter()
        .copied()
        .chain([
            BROWSER_STREAM,
            BROWSER_VIDEO_TRACK,
            SURFACE_STREAM,
            CLOUD_DESKTOP,
            MAC_DISPLAY,
            crate::try_pr::CAPABILITY,
            names::SITE_DATA_HANDOFF,
        ])
        .collect();
    let host: Vec<&str> = names::ALL.iter().filter(|c| c.side == names::Side::Host).map(|c| c.name).collect();
    assert_eq!(listed, host);
}

/// `link_min` is additive: at 1 (every phone served) it stays off the wire, so today's reply
/// is byte-for-byte what shipped phones read; once raised, a reader that knows only today's
/// fields still decodes the reply and a newer one sees the floor.
#[test]
fn an_old_reader_decodes_version_with_link_min() {
    #[derive(serde::Deserialize)]
    struct OldReply {
        hostd: String,
        link: u32,
        capabilities: Vec<String>,
    }
    const { assert!(LINK_MIN <= LINK_PROTOCOL) };
    let today: Value = version_reply_for(&[names::REMOVAL], LINK_MIN);
    assert_eq!(today.get("link_min").is_some(), LINK_MIN > 1);
    let raised = version_reply_for(&[names::REMOVAL], 2).to_string();
    let old: OldReply = serde_json::from_str(&raised).expect("an old reader decodes it");
    assert_eq!(old.link, LINK_PROTOCOL);
    assert!(!old.hostd.is_empty());
    assert_eq!(old.capabilities, vec![names::REMOVAL.to_owned()]);
    let reply: Value = serde_json::from_str(&raised).unwrap();
    assert_eq!(reply["link_min"], 2);
}

#[test]
fn upload_names_are_safe() {
    assert_eq!(safe_file_name("photo.jpg"), "photo.jpg");
    assert_eq!(safe_file_name("../../etc/passwd"), "passwd");
    assert_eq!(safe_file_name("a\\b.txt"), "b.txt");
    assert_eq!(safe_file_name(".bashrc"), "bashrc");
    assert_eq!(safe_file_name("..."), "attachment");
    assert_eq!(safe_file_name("a\nb:c"), "a_b_c");
    assert_eq!(safe_file_name(""), "attachment");
    assert!(safe_file_name(&"é".repeat(200)).len() <= 120);
}

#[test]
fn publish_never_replaces() {
    let folder = tempfile::tempdir().unwrap();
    std::fs::write(folder.path().join("a.txt"), "old").unwrap();
    let part = folder.path().join(".x.part");
    std::fs::write(&part, "new").unwrap();
    let path = publish_upload(folder.path(), "a.txt", &part).unwrap();
    assert_eq!(path, folder.path().join("a 2.txt"));
    assert_eq!(std::fs::read_to_string(folder.path().join("a.txt")).unwrap(), "old");
    assert_eq!(std::fs::read_to_string(&path).unwrap(), "new");
    assert!(!part.exists());
}

#[test]
fn acpmux_messages_are_joined() {
    let mut assembler = MessageAssembler::default();
    assert_eq!(assembler.push(br#"{"jsonrpc":"2.0","params":{"a":"#).unwrap(), None);
    assert_eq!(
        assembler.push(br#""xy"}}"#).unwrap().as_deref(),
        Some(r#"{"jsonrpc":"2.0","params":{"a":"xy"}}"#)
    );
    assert_eq!(assembler.push(br#"{"b":1}"#).unwrap().as_deref(), Some(r#"{"b":1}"#));
    assert_eq!(assembler.push(b"not json").unwrap_err().code, "bad_request");
}

#[tokio::test]
async fn cloud_handshake_refuses_old_daemons_before_sending_mobile_commands() {
    for (caps, allowed) in [
        (serde_json::json!([]), false),
        (serde_json::json!(["agent-session-tabs-v1"]), false),
        (serde_json::json!(["cloud-mobile-chat-v1"]), true),
    ] {
        let replies = format!(
            "{}\n{}\n",
            serde_json::json!({"id":"cloud-mobile-identify","ok":true,"data":{"capabilities":caps}}),
            serde_json::json!({"id":"cloud-mobile-host","ok":true})
        );
        let mut read = std::io::Cursor::new(replies.into_bytes());
        let mut write = Vec::new();
        let result = cloud_mobile_handshake(&mut read, &mut write).await;
        assert_eq!(result.is_ok(), allowed);
        let commands: Vec<Value> = String::from_utf8(write)
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        assert_eq!(commands[0]["cmd"], "identify");
        assert_eq!(commands.len(), if allowed { 2 } else { 1 });
        if allowed {
            assert_eq!(commands[1]["capabilities"][0], "cloud-mobile-chat-v1");
        }
    }
}

#[tokio::test]
async fn cloud_native_line_preserves_partial_data_when_read_is_cancelled() {
    let (mut writer, reader) = tokio::io::duplex(64);
    writer.write_all(b"{\"id\":1").await.unwrap();
    let mut reader = BufReader::new(reader);
    let mut partial = Vec::new();
    assert!(
        tokio::time::timeout(Duration::from_millis(5), read_cloud_line(&mut reader, &mut partial),)
            .await
            .is_err()
    );
    assert_eq!(partial, br#"{"id":1"#);
    writer.write_all(b"}\n").await.unwrap();
    assert_eq!(read_cloud_line(&mut reader, &mut partial).await.unwrap(), br#"{"id":1}"#);
}

#[tokio::test]
async fn cloud_native_line_rejects_oversize_before_newline() {
    let (mut writer, reader) = tokio::io::duplex(MAX_CLOUD_NATIVE_LINE + 16);
    writer.write_all(&vec![b'x'; MAX_CLOUD_NATIVE_LINE + 1]).await.unwrap();
    let mut reader = BufReader::new(reader);
    let mut partial = Vec::new();
    assert_eq!(read_cloud_line(&mut reader, &mut partial).await.unwrap_err().code, "bad_request");
}

#[test]
fn session_names() {
    assert!(valid_session_name("main"));
    assert!(valid_session_name("dev-1.x"));
    assert!(!valid_session_name("../x"));
    assert!(!valid_session_name(".hidden"));
    assert!(!valid_session_name(""));
}

#[tokio::test]
async fn a_fifo_inside_a_root_is_refused_without_blocking() {
    let root = tempfile::tempdir().unwrap();
    let fifo = root.path().join("pipe");
    let c = std::ffi::CString::new(fifo.to_str().unwrap()).unwrap();
    // SAFETY: a valid NUL-terminated path and mode.
    assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
    let resolved = confine(&[root.path().to_path_buf()], &fifo).unwrap();
    let mut options = tokio::fs::OpenOptions::new();
    options.read(true).custom_flags(libc::O_NONBLOCK);
    let open = options.open(&resolved);
    let file =
        tokio::time::timeout(std::time::Duration::from_secs(2), open).await.expect("open blocked").unwrap();
    assert!(!file.metadata().await.unwrap().is_file());
}

#[test]
fn workspace_folders_share_projects_never_home_or_above() {
    // Full verify D9: the phone's chat edits files in its workspace folder,
    // which the Mac shares with phones (agentcwd); home and its ancestors never.
    let home = Path::new("/Users/me");
    let folders = vec![
        PathBuf::from("/Users/me/code/app"),
        PathBuf::from("/Users/me"),
        PathBuf::from("/Users"),
        PathBuf::from("/"),
        PathBuf::from("/tmp/scratch"),
        PathBuf::from("/Users/me/code/app"),
        // A cwd any output can set (OSC 7) inside credential trees: never shared.
        PathBuf::from("/Users/me/.ssh"),
        PathBuf::from("/Users/me/Library/Keychains"),
        PathBuf::from("/Users/me/.config/gh"),
    ];
    assert_eq!(
        shareable_workspace_folders(folders, home),
        vec![PathBuf::from("/Users/me/code/app"), PathBuf::from("/tmp/scratch")]
    );
}

#[test]
fn a_file_in_a_workspace_folder_is_inside_the_shared_roots() {
    let project = tempfile::tempdir().unwrap();
    std::fs::write(project.path().join("README.md"), "r").unwrap();
    let home = tempfile::tempdir().unwrap();
    let roots =
        shared_file_roots(&[], vec![project.path().to_path_buf(), home.path().to_path_buf()], home.path());
    assert!(confine(&roots, &project.path().join("README.md")).is_ok());
    assert_eq!(roots.len(), 1, "home is never a root: {roots:?}");
    // A home that doesn't resolve shares no workspace folder at all.
    let gone = home.path().join("missing");
    assert!(shared_file_roots(&[], vec![project.path().to_path_buf()], &gone).is_empty());
}

#[test]
fn confine_keeps_reads_inside_roots() {
    let root = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("a.txt"), "a").unwrap();
    std::fs::write(outside.path().join("secret"), "s").unwrap();
    std::os::unix::fs::symlink(outside.path().join("secret"), root.path().join("link")).unwrap();
    let roots = vec![root.path().to_path_buf()];
    assert!(confine(&roots, &root.path().join("a.txt")).is_ok());
    assert_eq!(confine(&roots, &root.path().join("link")).unwrap_err().code, "forbidden");
    assert_eq!(confine(&roots, &root.path().join("../x")).unwrap_err().code, "not_found");
    assert_eq!(confine(&roots, Path::new("a.txt")).unwrap_err().code, "bad_request");
    assert_eq!(confine(&[], &root.path().join("a.txt")).unwrap_err().code, "forbidden");
}
