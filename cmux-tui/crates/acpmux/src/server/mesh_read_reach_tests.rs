//! A connection that cannot open a hub machine's chat is listed none of them (Leo, 2026-11-30,
//! ask-ec0d833995). Shares `mesh_read_tests`' stand-in hub and clients.

use super::tests::{Client, DEVICE, DaemonIdentity, LISTED, daemon_a, http_hub, mesh_answer};
use super::*;

/// How many rows of machine-b's hub chat `LISTED` each list read gives `client`: the whole list,
/// a page by `limit`, a watch's list and ACP's `session/list`.
async fn hub_rows_listed(client: &mut Client) -> Vec<usize> {
    let reads = [
        (method::MUX_SESSIONS, json!({})),
        (method::MUX_SESSIONS, json!({"limit": 50})),
        (method::MUX_WATCH, json!({})),
        (method::SESSION_LIST, json!({})),
    ];
    let mut counts = Vec::new();
    for (m, params) in reads {
        let reply = client.request(m, params.clone()).await.unwrap();
        let rows = reply["sessions"].as_array().unwrap_or_else(|| panic!("{m} {params}: {reply}"));
        counts.push(rows.iter().filter(|row| row.to_string().contains(LISTED)).count());
    }
    counts
}

/// Leo, 2026-11-30: "i feel like 54008 shouldnt land we should just prevent the problem from being
/// fixed at the root". A browser with no device of its own was listed every hub machine's chat and
/// refused `device.required` on each open (cmux#54008 drew that refusal in the pane). It is listed
/// none now, so no open of one is refused; the app, and a browser with its own device, still list
/// them.
#[tokio::test]
async fn a_web_connection_without_a_device_lists_no_hub_row() {
    let info = json!({"sessionId": LISTED, "name": "own-e2e"});
    let (url, _seen) = http_hub(Box::new(move |_, s| mesh_answer(s, &info))).await;
    let a = daemon_a(&url, Arc::new(DaemonIdentity::default()));

    let mut web = Client::connect(&a, Origin::Web);
    assert_eq!(hub_rows_listed(&mut web).await, [0, 0, 0, 0], "a browser with no device");

    let mut app = Client::connect(&a, Origin::LocalApp);
    assert_eq!(hub_rows_listed(&mut app).await, [1, 1, 1, 1], "the app");

    let mut device = Client::connect(&a, Origin::Web);
    device.request("_acpmux/device_hello", json!({"credential": DEVICE})).await.unwrap();
    assert_eq!(hub_rows_listed(&mut device).await, [1, 1, 1, 1], "a browser with a device");
    // What it lists, it opens.
    let read = device.read().await.unwrap();
    assert_eq!(read["via"], "hub", "{read}");
}

/// A browser with no device hears no change of a hub machine's chat, and a watch that follows
/// from its cursor reads none: its list holds none (above).
#[tokio::test]
async fn a_web_connection_without_a_device_hears_no_hub_row_change() {
    let info = json!({"sessionId": LISTED, "name": "own-e2e"});
    let (url, _seen) = http_hub(Box::new(move |_, s| mesh_answer(s, &info))).await;
    let a = daemon_a(&url, Arc::new(DaemonIdentity::default()));
    let mut web = Client::connect(&a, Origin::Web);
    let mut app = Client::connect(&a, Origin::LocalApp);
    let watched = web.request(method::MUX_WATCH, json!({})).await.unwrap();
    let after = watched["listSeq"].as_u64().unwrap_or_default();
    app.request(method::MUX_WATCH, json!({})).await.unwrap();

    // machine-b's chat changes: the book's next read has it waiting.
    let hosts = std::collections::BTreeMap::from([("machine-b".to_owned(), 2)]);
    let row = crate::mesh::BookSession {
        name: "own-e2e".into(),
        session_id: LISTED.into(),
        host: "machine-b".into(),
        daemon_id: "inst_b".into(),
        harness: "fake".into(),
        state: "waiting".into(),
        last_seen_at: 2,
        ..Default::default()
    };
    a.set_mesh_book(hosts, vec![row]);

    // The app hears it.
    let heard = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let line = app.rx.recv().await.unwrap();
            if line.contains(method::MUX_SESSION_CHANGED) && line.contains(LISTED) {
                return line;
            }
        }
    })
    .await;
    assert!(heard.is_ok(), "the app heard no change of the hub row");

    // The browser does not, and its follow from the watch's cursor lists none.
    let epoch = watched["listEpoch"].clone();
    let follow = web
        .request(method::MUX_WATCH, json!({"afterSeq": after, "listEpoch": epoch}))
        .await
        .unwrap();
    assert_eq!(follow["follow"], true, "{follow}");
    assert!(!follow.to_string().contains(LISTED), "{follow}");
    while let Ok(line) = web.rx.try_recv() {
        assert!(
            !(line.contains(method::MUX_SESSION_CHANGED) && line.contains(LISTED)),
            "a browser with no device heard a hub row's change: {line}"
        );
    }
}
