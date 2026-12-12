//! The feed-lock lead of the daemon stalls: a notification commit takes the local feed's lock
//! (`decide_feed_post`) before the workspace registry, and keeps it across the registry wait and
//! the writer receipt. While another holder keeps the registry (a maintenance tick, a slow
//! commit), a feed reader that needs no registry (`feed-local-list`: the app's feed handoff, the
//! CLI) waits for that holder too.

use super::*;
use std::sync::mpsc::sync_channel;
use std::time::{Duration, Instant};

#[test]
fn a_feed_list_does_not_wait_for_the_registry_behind_a_notification_commit() {
    let mux = unique_test_mux("feed-lock-held");
    let surface = mux.new_workspace(None, None).unwrap().id;

    // The test holds the feed lock first, so the commit stops at it after its staging (which
    // takes the registry for itself) and before its registry wait.
    let feed = mux.feed_local.live.lock().unwrap();
    let poster = {
        let mux = mux.clone();
        std::thread::spawn(move || {
            mux.post_notification("held".into(), "".into(), NotificationLevel::Info, Some(surface))
        })
    };
    let deadline = Instant::now() + Duration::from_secs(10);
    while !mux.resource_notifications(16).iter().any(|notification| notification.title == "held") {
        assert!(Instant::now() < deadline, "the notification never staged");
        std::thread::sleep(Duration::from_millis(1));
    }
    // Staged: the commit's last registry take before the feed lock (its session id) is a few
    // instructions on; give it time to pass, then hold the registry as a slow holder would.
    std::thread::sleep(Duration::from_millis(200));
    let (entered, entered_receiver) = sync_channel(1);
    let (release, release_receiver) = sync_channel(1);
    let holder = {
        let mux = mux.clone();
        std::thread::spawn(move || mux.hold_workspace_registry_for_test(entered, release_receiver))
    };
    entered_receiver.recv().unwrap();
    drop(feed);
    // The commit takes the feed lock and waits for the registry.
    let deadline = Instant::now() + Duration::from_secs(5);
    let feed_held = loop {
        if mux.feed_local.live.try_lock().is_err() {
            break true;
        }
        if Instant::now() >= deadline || poster.is_finished() {
            break false;
        }
        std::thread::sleep(Duration::from_millis(1));
    };

    let (listed, listed_receiver) = sync_channel(1);
    let reader = {
        let mux = mux.clone();
        std::thread::spawn(move || {
            let _ = listed.send(mux.feed_local_list(&cmux_feed_core::ListFilter::default()).len());
        })
    };
    let answered = listed_receiver.recv_timeout(Duration::from_secs(2));

    release.send(()).unwrap();
    holder.join().unwrap();
    poster.join().unwrap().unwrap();
    reader.join().unwrap();
    stop_test_daemon(mux);

    assert!(feed_held, "the notification commit never held the feed lock while it waited");
    assert!(
        answered.is_ok(),
        "feed-local-list waited for the registry: a notification commit held the feed lock \
         across its registry wait"
    );
}
