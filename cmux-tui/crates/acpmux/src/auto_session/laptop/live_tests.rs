use super::*;
use cmux_cloud_api::auto_sessions::SignedIn;

/// A stand-in `cmux`: logs each call's arguments, listens as a carrier (its ready line, then
/// its stdin until it is stopped) and answers `link live` as done.
const FAKE: &str = r#"#!/bin/sh
echo "$*" >> "$(dirname "$0")/calls"
case "$1 $2" in
  "carrier serve") echo '{"ok":true,"socket":"x","route":"carrier"}' >&2; exec cat > /dev/null ;;
  "link live") echo '{"ok":true}' ;;
  *) exit 2 ;;
esac
"#;

fn fake(dir: &Path) -> OsString {
    use std::os::unix::fs::PermissionsExt;
    let path = dir.join("cmux");
    std::fs::write(&path, FAKE).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path.into_os_string()
}

fn calls(dir: &Path) -> Vec<String> {
    std::fs::read_to_string(dir.join("calls"))
        .unwrap_or_default()
        .lines()
        .map(str::to_owned)
        .collect()
}

fn to(machine: &str, folder: &Path) -> Option<LiveTo> {
    Some(LiveTo { machine: machine.into(), team: Some("team_1".into()), folder: folder.into() })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_chat_syncs_with_its_holder_and_stops_when_it_comes_home() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let signed =
        SignedIn { api: "https://api.example".into(), credential: "tok".into(), team: None };
    let scope = cmux_scope::Scope::new("live test");
    let live = CliLive::new(fake(dir), signed, dir.join("sockets"), "/m/auto/", scope.child("t"));
    let folder = dir.join("work");

    // The machine holds the chat: the carrier listens, then the folder's sync starts.
    live.set("chat-1", to("vm_a", &folder));
    live.settled("chat-1").await;
    let sock = dir.join("sockets/chat1.sock");
    assert_eq!(
        calls(dir),
        vec![
            format!(
                "carrier serve --machine vm_a --socket {} --cloud-api https://api.example --team team_1",
                sock.display()
            ),
            format!(
                "link live start --socket {} --at /m/auto/chat-1 --chat chat-1 {}",
                sock.display(),
                folder.display()
            ),
        ]
    );

    // The same holder again changes nothing.
    live.set("chat-1", to("vm_a", &folder));
    live.settled("chat-1").await;
    assert_eq!(calls(dir).len(), 2);

    // Home: the sync stops; a second stop does nothing.
    live.set("chat-1", None);
    live.set("chat-1", None);
    live.settled("chat-1").await;
    let all = calls(dir);
    assert_eq!(all.len(), 3, "{all:#?}");
    assert_eq!(all[2], "link live stop --chat chat-1");

    // Another machine takes it: the old sync (none now) is stopped first, then the new one.
    live.set("chat-1", to("vm_a", &folder));
    live.set("chat-1", to("vm_b", &folder));
    live.settled("chat-1").await;
    let all = calls(dir);
    assert_eq!(all.len(), 8, "{all:#?}");
    assert!(all[3].starts_with("carrier serve --machine vm_a"), "{all:#?}");
    assert_eq!(all[5], "link live stop --chat chat-1");
    assert!(all[6].starts_with("carrier serve --machine vm_b"), "{all:#?}");
    assert!(all[7].starts_with("link live start"), "{all:#?}");

    live.set("chat-1", None);
    live.settled("chat-1").await;
    assert_eq!(calls(dir).len(), 9);
    let _ = scope.close(Duration::from_secs(5)).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_carrier_that_cannot_listen_starts_no_sync() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let cli = dir.join("cmux");
    std::fs::write(&cli, "#!/bin/sh\necho \"$*\" >> \"$(dirname \"$0\")/calls\"\necho '{\"ok\":false,\"error_code\":\"ticket\"}' >&2\nexit 2\n").unwrap();
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let signed =
        SignedIn { api: "https://api.example".into(), credential: "tok".into(), team: None };
    let scope = cmux_scope::Scope::new("live test");
    let live = CliLive::new(cli.into_os_string(), signed, dir.join("s"), "/m", scope.child("t"));
    live.set("c", to("vm_a", dir));
    live.settled("c").await;
    // No `link live start`, and nothing to stop afterwards.
    live.set("c", None);
    live.settled("c").await;
    let all = calls(dir);
    assert_eq!(all.len(), 1, "{all:#?}");
    assert!(all[0].starts_with("carrier serve"));
    let _ = scope.close(Duration::from_secs(5)).await;
}
