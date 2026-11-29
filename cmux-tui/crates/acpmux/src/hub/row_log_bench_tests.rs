//! The row log's before and after numbers, in one harness (cmuxterm-hq
//! `docs/design/acpmux-session-list-row-log.md`): a follow at 525 chats and at 11,000, and the first
//! list frame while 30 peer links reconnect. It replaces `watch_delta_bench.rs`, which measured the
//! peer delta this follow replaced.

use super::*;

fn p95(mut samples: Vec<Duration>) -> Duration {
    samples.sort_unstable();
    samples[(samples.len() * 95 / 100).min(samples.len() - 1)]
}

/// The lane's bar, in one harness: a follow after one change costs the same at 525 chats and at
/// 11,000 (god), and the app's first list frame after its socket is up stays under 500 ms while
/// 30 peer links reconnect at once. "whole" is what every link did before (`_acpmux/watch` with no
/// cursor: its own list); "follow" is what a link does now. "first page" is the app's watch with
/// `limit: 200`, "whole read" `_acpmux/sessions` with none.
/// `cargo test -p acpmux --release --lib list_follow_bench -- --ignored --nocapture`
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "bench: prints the before and after numbers"]
async fn list_follow_bench() {
    let (mut follow, mut pages, mut renamed_pages) = (Vec::new(), Vec::new(), Vec::new());
    for chats in [525, 11_000] {
        let hub = hub_with(chats, 0, 0).await;
        let mut link = Client::new(&hub, Origin::Peer).await;
        let first = link.call(method::MUX_WATCH, json!({"enabled": true})).await;
        let (mut cursor, epoch) = (first["listSeq"].as_u64().unwrap(), first["listEpoch"].clone());
        let (mut samples, mut whole) = (Vec::new(), Vec::new());
        for n in 0..200 {
            record(&hub, &format!("chat-{}", n % chats), "renamed");
            let started = Instant::now();
            let reply = link
                .call(
                    method::MUX_WATCH,
                    json!({"enabled": true, "afterSeq": cursor, "listEpoch": epoch}),
                )
                .await;
            samples.push(started.elapsed());
            cursor = reply["listSeq"].as_u64().unwrap();
        }
        for n in 0..10 {
            record(&hub, &format!("chat-{}", n % chats), "renamed");
            let mut fresh = Client::new(&hub, Origin::Peer).await;
            let started = Instant::now();
            fresh.call(method::MUX_WATCH, json!({"enabled": true})).await;
            whole.push(started.elapsed());
        }
        // The most bytes one follow holds at once (the test allocator's count on this thread), as
        // `watch_delta_bench.rs` measured the delta it replaced.
        #[cfg(target_os = "linux")]
        {
            let before = hub.list_cursor().0;
            record(&hub, "chat-0", "renamed");
            let (built, peak) = crate::hub::peer_snapshot::thread_peak_bytes(|| {
                hub.list_follow(before, true, false, 1 << 20)
            });
            assert!(built.is_some(), "the log follows its own head");
            eprintln!("PERF follow peak bytes chats={chats}: {peak}");
        }
        // The app's first page (`limit: 200`) and a whole read's first reply (`_acpmux/sessions`
        // with no `limit`), each on a new connection after a change, as an app opens: 100 of
        // each, so the p95 is not the slowest one. The daemon sorted its list's kept order once
        // when it loaded (`Hub::load_logs`), as a hub of this test does here.
        let _ = hub.own_rows_from(None, 0);
        let (mut page, mut read) = (Vec::new(), Vec::new());
        for n in 0..100 {
            record(&hub, &format!("chat-{}", n % chats), "renamed");
            let mut app = Client::new(&hub, Origin::Local).await;
            let started = Instant::now();
            app.call(method::MUX_WATCH, json!({"enabled": true, "limit": 200})).await;
            page.push(started.elapsed());
            record(&hub, &format!("chat-{}", (n + 1) % chats), "renamed");
            let started = Instant::now();
            app.call(method::MUX_SESSIONS, json!({})).await;
            read.push(started.elapsed());
        }
        // Where a first page's time goes, each part alone, after a change as above; and what
        // sorting every chat costs, which a page no longer does (`list_order.rs`).
        let mut parts: [Vec<Duration>; 4] = Default::default();
        let params = json!({"enabled": true, "limit": 200});
        for n in 0..100 {
            record(&hub, &format!("chat-{}", n % chats), "renamed");
            let started = Instant::now();
            let _ = hub.list_cursor();
            parts[0].push(started.elapsed());
            let started = Instant::now();
            let (built, _) = hub.session_page_rows(&params, false).unwrap();
            parts[1].push(started.elapsed());
            let started = Instant::now();
            let _ = crate::hub::list_guard::serialize_in_order(&built);
            parts[2].push(started.elapsed());
            let started = Instant::now();
            let _ = hub.list_rows(false, false);
            parts[3].push(started.elapsed());
        }
        let [cursor_at, page_at, text_at, sort_at] = parts.map(p95);
        eprintln!(
            "PERF first page parts chats={chats}: list_cursor {cursor_at:?}, rows picked and built {page_at:?}, serialize {text_at:?}; every chat sorted (not on a page) {sort_at:?}"
        );
        // The same first page after a rename, which changes its own row only (`append` sends it
        // with `Events::send_row`): the other closed rows keep their bytes.
        let mut renamed = Vec::new();
        for n in 0..100 {
            hub.own_row_changed_for_test(&format!("chat-{}", n % chats), "renamed");
            let mut app = Client::new(&hub, Origin::Local).await;
            let started = Instant::now();
            app.call(method::MUX_WATCH, json!({"enabled": true, "limit": 200})).await;
            renamed.push(started.elapsed());
        }
        let renamed = p95(renamed);
        eprintln!("PERF open chats={chats}: first page after a rename p95 {renamed:?}");
        renamed_pages.push(renamed);
        let (f, w) = (p95(samples), p95(whole));
        eprintln!("PERF reconnect chats={chats}: follow p95 {f:?}, whole list p95 {w:?}");
        let (p, r) = (p95(page), p95(read));
        eprintln!(
            "PERF open chats={chats}: first page p95 {p:?}, whole read first reply p95 {r:?}"
        );
        follow.push(f);
        pages.push(p);
    }
    eprintln!(
        "PERF follow god/small p95 ratio {:.2}",
        follow[1].as_secs_f64() / follow[0].as_secs_f64()
    );
    eprintln!(
        "PERF first page god/small p95 ratio {:.2}",
        pages[1].as_secs_f64() / pages[0].as_secs_f64()
    );
    eprintln!(
        "PERF first page after a rename god/small p95 ratio {:.2}",
        renamed_pages[1].as_secs_f64() / renamed_pages[0].as_secs_f64()
    );

    // The first page at both sizes in one loop, one sample of each in turn, so a noisy moment of
    // the machine falls on both: after a one-row rename (what `append` sends for most records)
    // and after a change that makes every closed row stale (`tags`, `created`).
    let hubs = [hub_with(525, 0, 0).await, hub_with(11_000, 0, 0).await];
    for hub in &hubs {
        let _ = hub.own_rows_from(None, 0);
    }
    for (change, all_stale) in [("a rename", false), ("an all-rows change", true)] {
        let mut taken: [Vec<Duration>; 2] = Default::default();
        for n in 0..200 {
            for (hub, samples) in hubs.iter().zip(taken.iter_mut()) {
                let chat = format!("chat-{}", n % 525);
                if all_stale {
                    record(hub, &chat, "renamed");
                } else {
                    hub.own_row_changed_for_test(&chat, "renamed");
                }
                let mut app = Client::new(hub, Origin::Local).await;
                let started = Instant::now();
                app.call(method::MUX_WATCH, json!({"enabled": true, "limit": 200})).await;
                samples.push(started.elapsed());
            }
        }
        let [small, god] = taken.map(p95);
        eprintln!(
            "PERF first page interleaved after {change}: 525 p95 {small:?}, 11000 p95 {god:?}, god/small {:.2}",
            god.as_secs_f64() / small.as_secs_f64()
        );
    }
    drop(hubs);

    // The app's first frame after its socket is up (from connect, through `initialize`, to the
    // first page's reply) with 525 chats and 30 peers of 20 rows: alone ("quiet"), and while 30
    // links reconnect.
    for storm in ["quiet", "whole", "follow"] {
        let hub = hub_with(525, 30, 20).await;
        let (head, epoch) = {
            let (h, e) = hub.list_cursor();
            (h, e.to_owned())
        };
        let mut links = Vec::new();
        for _ in 0..if storm == "quiet" { 0 } else { 30 } {
            let hub = hub.clone();
            let epoch = epoch.clone();
            links.push(tokio::spawn(async move {
                for _ in 0..10 {
                    let mut link = Client::new(&hub, Origin::Peer).await;
                    let params = if storm == "follow" {
                        json!({"enabled": true, "afterSeq": head, "listEpoch": epoch})
                    } else {
                        json!({"enabled": true})
                    };
                    let (id, input) = (link.next, link.input.clone());
                    input
                        .send(Message::request(id, method::MUX_WATCH, params).to_line())
                        .await
                        .unwrap();
                    // A refusal (`list.paced`) or a reply: either ends this reconnect.
                    while let Ok(Some(line)) =
                        tokio::time::timeout(Duration::from_secs(60), link.output.recv()).await
                    {
                        let message: Value = serde_json::from_str(&line).unwrap();
                        if message["id"] == id {
                            break;
                        }
                    }
                    record(&hub, "chat-1", "renamed");
                }
            }));
        }
        let (mut frames, mut refused) = (Vec::new(), 0);
        for _ in 0..20 {
            let started = Instant::now();
            let mut app = Client::new(&hub, Origin::Local).await;
            let id = app.next;
            app.input
                .send(
                    Message::request(id, method::MUX_WATCH, json!({"enabled": true, "limit": 200}))
                        .to_line(),
                )
                .await
                .unwrap();
            loop {
                let message: Value =
                    serde_json::from_str(&app.output.recv().await.unwrap()).unwrap();
                if message["id"] == id {
                    refused += usize::from(message.get("error").is_some());
                    break;
                }
            }
            frames.push(started.elapsed());
        }
        for link in links {
            link.await.unwrap();
        }
        eprintln!(
            "PERF first frame after socket ready, 525 chats + 30 peers, links reconnecting ({storm}): p95 {:?}, max {:?}, refused {refused}/20",
            p95(frames.clone()),
            frames.iter().max().unwrap()
        );
    }
}

/// A hello's wait while whole watches build their lists, as on fs-agent-lane-28
/// (2026-11-29T12:15Z: three watches held workers 47 s, and the daemon bench's connect answered in
/// 1.2 to 5.3 s). Two workers, as a loaded host leaves the daemon, and four peer links reading
/// whole watches of 11,000 chats over and over; a new connection's `initialize` is timed meanwhile.
/// A list built on a worker queues every hello behind it; one built off the workers
/// (`qos::off_worker`) does not.
/// `cargo test -p acpmux --release --lib hello_beside_watch_bench -- --ignored --nocapture`
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "bench: prints the hello's wait beside whole watches"]
async fn hello_beside_watch_bench() {
    let hub = hub_with(11_000, 0, 0).await;
    let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let mut readers = Vec::new();
    for _ in 0..4 {
        let (hub, stop) = (hub.clone(), stop.clone());
        readers.push(tokio::spawn(async move {
            let mut n = 0_u32;
            while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                let mut link = Client::new(&hub, Origin::Peer).await;
                link.call(method::MUX_WATCH, json!({"enabled": true})).await;
                n += 1;
            }
            n
        }));
    }
    tokio::time::sleep(Duration::from_millis(300)).await;
    let mut hellos = Vec::new();
    for _ in 0..40 {
        let started = Instant::now();
        let _ = Client::new(&hub, Origin::Local).await;
        hellos.push(started.elapsed());
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    stop.store(true, std::sync::atomic::Ordering::Relaxed);
    let mut watches = 0;
    for r in readers {
        watches += r.await.unwrap();
    }
    let max = *hellos.iter().max().unwrap();
    eprintln!(
        "PERF hello beside 4 whole watches (11000 chats, 2 workers): p95 {:?} max {max:?}, {watches} watches",
        p95(hellos)
    );
}
