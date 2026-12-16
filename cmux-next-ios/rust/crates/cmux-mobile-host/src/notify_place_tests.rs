//! What the terminal push watch asks the daemon, counted: requests per tree event and per
//! notification against a stand-in daemon that records every request line.

use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Instant;

use tokio::net::UnixListener;

use cmux_mobile_link::api::NotifyEvent;

use super::*;
use crate::notify_terminal::{TERMINAL_SURFACE_GAP, TerminalClassifier, watch_once};

/// A stand-in for the app's daemon. A subscriber gets `events`, then the end of its stream;
/// every other request is recorded and answered by `answer`, which is told the request and
/// how many came before it.
struct Daemon {
    _directory: tempfile::TempDir,
    socket: PathBuf,
    requests: Arc<Mutex<Vec<Value>>>,
    server: tokio::task::JoinHandle<()>,
}

impl Daemon {
    fn start(events: Vec<Value>, answer: impl Fn(&Value, usize) -> Value + Send + Sync + 'static) -> Self {
        let directory = tempfile::tempdir().unwrap();
        let socket = directory.path().join("daemon.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let requests = Arc::new(Mutex::new(Vec::new()));
        let (seen, answer, events) = (Arc::clone(&requests), Arc::new(answer), Arc::new(events));
        let server = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let (seen, answer, events) = (Arc::clone(&seen), Arc::clone(&answer), Arc::clone(&events));
                tokio::spawn(async move {
                    let (read, mut write) = stream.into_split();
                    let Ok(Some(line)) = BufReader::new(read).lines().next_line().await else { return };
                    let request: Value = serde_json::from_str(&line).unwrap();
                    if request["cmd"] == "subscribe" {
                        for event in events.iter() {
                            write.write_all(format!("{event}\n").as_bytes()).await.unwrap();
                        }
                        return;
                    }
                    let before = {
                        let mut seen = seen.lock().unwrap();
                        seen.push(request.clone());
                        seen.len() - 1
                    };
                    let mut reply = answer(&request, before);
                    reply["id"] = request["id"].clone();
                    write.write_all(format!("{reply}\n").as_bytes()).await.unwrap();
                });
            }
        });
        Self { _directory: directory, socket, requests, server }
    }

    /// The requests of one command, in the order they came.
    fn asked(&self, command: &str) -> Vec<Value> {
        self.requests.lock().unwrap().iter().filter(|request| request["cmd"] == command).cloned().collect()
    }

    fn requests(&self) -> usize {
        self.requests.lock().unwrap().len()
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        self.server.abort();
    }
}

/// `tab-place`'s answer for a tab of the workspace "Release prep".
fn place(surface: u64, kind: &str) -> Value {
    json!({"ok":true,"data":{"place":{"surface":surface,"kind":kind,
        "workspace":{"id":3,"key":"ws_a","name":"ws","title":"Release prep"}}}})
}

/// `tab-place`'s answer for a tab the tree does not list.
fn no_place() -> Value {
    json!({"ok":true,"data":{"place":null}})
}

/// What a daemon from before `tab-place` answers to it.
fn unknown_command() -> Value {
    json!({"ok":false,"error":"bad request: unknown variant `tab-place`, expected one of `identify`, `list-workspaces`"})
}

/// The whole tree of a small session: a terminal on each of `surfaces` and a chat of `s1`.
fn tree(surfaces: std::ops::Range<u64>) -> Value {
    let mut tabs: Vec<Value> = surfaces.map(|surface| json!({"surface":surface,"kind":"pty"})).collect();
    tabs.push(json!({"surface":8,"kind":"conversation","conversation":{"agent_session":{"session":"s1"}}}));
    json!({"ok":true,"data":{"workspaces":[
        {"id":3,"key":"ws_a","name":"ws","title":"Release prep","screens":[{"panes":[{"id":1,"tabs":tabs}]}]}]}})
}

/// A daemon from before `tab-place`, whose tree is `tree(surfaces)`.
fn before_tab_place(events: Vec<Value>, surfaces: std::ops::Range<u64>) -> Daemon {
    Daemon::start(events, move |request, _| {
        if request["cmd"] == "tab-place" { unknown_command() } else { tree(surfaces.clone()) }
    })
}

fn notification(n: u64, surface: u64, source: &str) -> Value {
    json!({"event":"notification","notification":n,"title":"Build done","subtitle":"","body":"All targets passed",
        "level":"info","surface":surface,"workspace_id":null,"source":source,"desktop":true,"reply":false})
}

/// The lines a subscriber gets as the tree changes: the coarse one, and the kinds the watch
/// used to read the tree for.
fn tree_events(count: usize) -> Vec<Value> {
    let kinds = ["tree-changed", "tab-changed", "workspace-changed", "pane-changed", "screen-changed"];
    (0..count).map(|index| json!({"event": kinds[index % kinds.len()], "surface": 100})).collect()
}

/// `notifications` notifications, each on its own terminal tab (surfaces from 100), with
/// `tree` tree events before the first and after each.
fn session_events(tree: usize, notifications: u64) -> Vec<Value> {
    let mut events = tree_events(tree);
    for n in 0..notifications {
        events.push(notification(n + 1, 100 + n, "cli"));
        events.extend(tree_events(tree));
    }
    events
}

/// The watch over one subscription to `daemon`: what it pushed.
async fn watched(daemon: &Daemon, places: &Places, classifier: &mut TerminalClassifier) -> Vec<NotifyEvent> {
    let mut pushed = Vec::new();
    watch_once(&daemon.socket, places, classifier, |push| pushed.push(push)).await.unwrap();
    pushed
}

fn named_place(event: &NotifyEvent) -> (Option<&str>, Option<&str>, Option<&str>) {
    (event.workspace.as_deref(), event.workspace_id.as_deref(), event.tab_id.as_deref())
}

#[tokio::test]
async fn the_watch_asks_for_one_tab_per_notification_and_nothing_per_tree_event() {
    for (tree_changes, notifications) in [(3, 2), (300, 8)] {
        let daemon = Daemon::start(session_events(tree_changes, notifications), |request, _| {
            place(request["surface"].as_u64().unwrap(), "pty")
        });
        let pushed = watched(&daemon, &Places::default(), &mut TerminalClassifier::default()).await;

        let whole = daemon.asked("list-workspaces").len();
        assert_eq!(
            whole, 0,
            "{whole} whole-tree reads for {notifications} notifications, {tree_changes} tree events around each"
        );
        let asked: Vec<_> = daemon.asked("tab-place").iter().map(|ask| ask["surface"].as_u64()).collect();
        assert_eq!(asked, (0..notifications).map(|n| Some(100 + n)).collect::<Vec<_>>());
        assert_eq!(daemon.requests() as u64, notifications, "one request a notification, none a tree event");

        assert_eq!(pushed.len() as u64, notifications);
        for (n, push) in pushed.iter().enumerate() {
            let tab = format!("s{}", 100 + n);
            assert_eq!(named_place(push), (Some("Release prep"), Some("ws_a"), Some(tab.as_str())));
        }
    }
}

/// A daemon from before `tab-place`: the tree is read once for a notification, as the watch
/// read it for a tab it did not know, and still not for a tree event.
#[tokio::test]
async fn a_daemon_without_the_command_is_read_whole_once_per_notification() {
    for (tree_changes, notifications) in [(3, 2), (300, 8)] {
        let daemon = before_tab_place(session_events(tree_changes, notifications), 100..108);
        let pushed = watched(&daemon, &Places::default(), &mut TerminalClassifier::default()).await;

        assert_eq!(daemon.asked("list-workspaces").len() as u64, notifications);
        assert_eq!(daemon.asked("tab-place").len() as u64, notifications);
        assert_eq!(daemon.requests() as u64, 2 * notifications);
        assert_eq!(pushed.len() as u64, notifications);
        assert!(pushed.iter().all(|push| push.workspace.as_deref() == Some("Release prep")));
        assert_eq!(pushed[0].tab_id.as_deref(), Some("s100"));
    }
}

/// A notification for a tab the daemon no longer has is answered as it was when the tree
/// read did not show the tab: an agent hook's is not pushed (it may be an agent chat's), a
/// program's or `cmux notify`'s is pushed without a workspace or a tab. Neither names where
/// the tab was.
#[tokio::test]
async fn a_notification_for_a_tab_the_daemon_no_longer_has_names_no_place() {
    let mut hook = notification(2, 7, "agent");
    hook["title"] = json!("Claude finished");
    let events = vec![notification(1, 7, "terminal"), hook, notification(3, 9, "cli")];
    // The terminal is closed after its first notification.
    let daemon = Daemon::start(events, |_, before| if before == 0 { place(7, "pty") } else { no_place() });
    let (places, mut classifier) = (Places::default(), TerminalClassifier::default());
    let pushed = watched(&daemon, &places, &mut classifier).await;

    assert_eq!(daemon.asked("tab-place").len(), 3);
    assert_eq!(daemon.asked("list-workspaces").len(), 0);
    let ids: Vec<_> = pushed.iter().map(|push| push.notification_id.as_deref()).collect();
    assert_eq!(ids, [Some("1"), Some("3")], "the hook on the closed tab is not pushed");
    assert_eq!(named_place(&pushed[0]), (Some("Release prep"), Some("ws_a"), Some("s7")));
    assert_eq!(named_place(&pushed[1]), (None, None, None));
    assert_eq!(pushed[1].kind, "terminal");

    // The place the closed tab had is forgotten: a later alert on it names none either.
    assert_eq!(places.surface(7), None);
    let later = Instant::now() + 2 * TERMINAL_SURFACE_GAP;
    let push = classifier.handle_at(&notification(4, 7, "cli"), &places, later).unwrap();
    assert_eq!(named_place(&push), (None, None, None));
    assert_eq!(push.place, None);
}

/// A daemon that cannot be asked: the push carries the place the daemon gave last.
#[tokio::test]
async fn a_daemon_that_does_not_answer_leaves_the_last_place() {
    let daemon = Daemon::start(vec![], |_, _| place(7, "pty"));
    let places = Places::default();
    learn(&daemon.socket, &places, 7).await;
    let known = places.surface(7);
    assert_eq!(known.as_ref().map(|place| place.workspace.as_str()), Some("Release prep"));

    let nowhere = daemon.socket.with_file_name("no-daemon.sock");
    learn(&nowhere, &places, 7).await;
    learn(&nowhere, &places, 9).await;
    assert_eq!(places.surface(7), known);
    assert_eq!(places.surface(9), None);
    assert_eq!(daemon.requests(), 1);
}

/// A notification on an agent chat's tab is not this watch's to push (acpmux's events push
/// the chat), as before: `tab-place` says the tab is a `conversation`, where the tree this
/// watch's connection read said `browser`, and neither is a terminal.
#[tokio::test]
async fn a_notification_on_a_chat_tab_is_not_pushed_under_either_kind() {
    for kind in ["conversation", "browser"] {
        let events = vec![notification(1, 8, "agent"), notification(2, 8, "cli"), notification(3, 7, "cli")];
        let daemon = Daemon::start(events, move |request, _| {
            let surface = request["surface"].as_u64().unwrap();
            place(surface, if surface == 8 { kind } else { "pty" })
        });
        let pushed = watched(&daemon, &Places::default(), &mut TerminalClassifier::default()).await;
        let ids: Vec<_> = pushed.iter().map(|push| push.notification_id.as_deref()).collect();
        assert_eq!(ids, [Some("3")], "a chat tab the daemon calls {kind}");
        assert_eq!(daemon.asked("tab-place").len(), 3);
        assert_eq!(daemon.asked("list-workspaces").len(), 0);
    }
}

/// A daemon from before `tab-place`, and a tab its tree no longer lists: the tree read for
/// the notification is the one the push is named from, so it names no place.
#[tokio::test]
async fn a_daemon_without_the_command_names_no_place_for_a_tab_its_tree_lost() {
    let daemon = before_tab_place(vec![notification(1, 7, "cli")], 100..102);
    let places = Places::default();
    places.learn(7, Place::from_tab_place(&place(7, "pty")["data"]["place"]));
    assert!(places.surface(7).is_some());
    let pushed = watched(&daemon, &places, &mut TerminalClassifier::default()).await;
    assert_eq!(pushed.len(), 1);
    assert_eq!(named_place(&pushed[0]), (None, None, None));
    assert_eq!(places.surface(7), None);
    assert_eq!(daemon.asked("list-workspaces").len(), 1);
}
