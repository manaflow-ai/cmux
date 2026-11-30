use super::*;

fn index() -> Value {
    json!([
        {"build": "300", "shortVersion": "1.0.0-nightly.300", "date": "2026-10-21", "highlights": 2, "head": "cccccccc"},
        {"build": "200", "shortVersion": "1.0.0-nightly.200", "date": "2026-10-20", "highlights": 0, "head": "bbbbbbbb"},
        {"build": "100", "shortVersion": "1.0.0-nightly.100", "date": "2026-10-19", "highlights": 1},
    ])
}

fn tracks_for(installed: &str, followed: &str, limit: i64) -> Vec<Track> {
    let request = json!({
        "index": index(),
        "verdicts": {"300": "fail", "200": "pass", "100": "skipped"},
        "pulled": [{"build": "300", "reason": "crashes on launch"}],
        "installedBuild": installed, "keptBuilds": ["100"], "followed": followed, "limit": limit,
    });
    tracks(&de(&request).unwrap())
}

fn builds(track: &Track) -> Vec<&str> {
    track.builds.iter().map(|b| b.build.as_str()).collect()
}

#[test]
fn one_track_per_ring_slowest_first_and_only_the_followed_one_marked() {
    let tracks = tracks_for("200", "canary", 10);
    assert_eq!(tracks.iter().map(|t| t.ring).collect::<Vec<_>>(), RINGS);
    assert_eq!(
        tracks.iter().filter(|t| t.is_followed).map(|t| t.ring).collect::<Vec<_>>(),
        ["canary"]
    );
    assert_eq!(tracks.iter().map(|t| t.builds.len()).collect::<Vec<_>>(), [0, 3, 0, 3]);
}

#[test]
fn each_build_carries_its_verdict_pull_and_kept_copy() {
    let tracks = tracks_for("200", "nightly", 10);
    let nightly = &tracks[1];
    assert_eq!(
        nightly.builds.iter().map(|b| b.health).collect::<Vec<_>>(),
        ["pulled", "promoted", "pending"]
    );
    assert_eq!(nightly.builds[0].pulled_reason.as_deref(), Some("crashes on launch"));
    assert_eq!(nightly.builds.iter().map(|b| b.is_kept).collect::<Vec<_>>(), [false, false, true]);
    assert_eq!(
        nightly
            .builds
            .iter()
            .filter(|b| b.is_installed)
            .map(|b| b.build.as_str())
            .collect::<Vec<_>>(),
        ["200"]
    );
    assert_eq!(nightly.builds[0].commit.as_deref(), Some("cccccccc"));
    assert_eq!(nightly.builds[2].commit, None);
    assert_eq!(
        nightly.release_url.as_deref(),
        Some("https://github.com/manaflow-ai/cmux/releases/tag/nightly-next")
    );
    assert_eq!(tracks[3].release_url, None);
}

#[test]
fn the_dev_track_also_lists_the_feeds_builds_the_index_lacks() {
    let request = json!({
        "index": index(), "verdicts": {}, "pulled": [{"build": "250", "reason": "bad"}],
        "installedBuild": "400", "keptBuilds": ["150"], "followed": "dev", "tipFeed": true,
        "feedItems": [
            {"version": "400", "displayVersion": "1.0.0-tip.400", "date": 1_793_558_519.0},
            {"version": "300", "displayVersion": "300"},
            {"version": "250", "displayVersion": "250"},
            {"version": "150", "displayVersion": "1.0.0-tip.150"},
        ],
    });
    let tracks = tracks(&de(&request).unwrap());
    let dev = &tracks[3];
    assert_eq!(builds(dev), ["400", "300", "200", "150", "100"]);
    assert_eq!(dev.builds[0].short_version, "1.0.0-tip.400");
    assert_eq!(dev.builds[0].date, "2026-11-01");
    assert!(dev.builds[0].is_installed);
    assert!(dev.builds[3].is_kept);
    // The tip feed's builds are not nightlies: Nightly stays the index alone.
    assert_eq!(builds(&tracks[1]), ["300", "200", "100"]);
}

#[test]
fn the_nightly_track_lists_feed_builds_its_ring_is_offered() {
    let request = json!({
        "index": index(), "pulled": [], "installedBuild": "500", "followed": "nightly",
        "feedItems": [
            {"version": "500", "displayVersion": "1.0.0-nightly.500", "channel": "cmux-next"},
            {"version": "500", "displayVersion": "dup", "channel": "cmux-next"},
            {"version": "450", "displayVersion": "dev", "channel": "cmux-next-dev"},
            {"version": "420", "displayVersion": "default"},
            {"version": "", "displayVersion": "blank"},
        ],
    });
    let tracks = tracks(&de(&request).unwrap());
    assert_eq!(builds(&tracks[1]), ["500", "420", "300", "200", "100"]);
    assert!(tracks[1].builds[0].is_installed);
    // Following Dev lets the Nightly track list a Dev build too.
    let mut faster = request.clone();
    faster["followed"] = json!("dev");
    assert_eq!(builds(&tracks_for_value(&faster)[1]), ["500", "450", "420", "300", "200", "100"]);
}

fn tracks_for_value(request: &Value) -> Vec<Track> {
    tracks(&de(request).unwrap())
}

#[test]
fn the_running_build_off_the_recent_list_marks_nothing() {
    assert!(
        tracks_for("50", "nightly", 10).iter().all(|t| t.builds.iter().all(|b| !b.is_installed))
    );
    assert_eq!(builds(&tracks_for("200", "nightly", 2)[1]), ["300", "200"]);
    assert!(tracks_for("200", "nightly", -1).iter().all(|t| t.builds.is_empty()));
}

#[test]
fn rings_accept_their_own_tag_and_every_slower_one() {
    let mut canary: Vec<_> = accepted_channels("canary").into_iter().collect();
    canary.sort_unstable();
    assert_eq!(canary, ["cmux-next", "cmux-next-canary", "cmux-next-stable"]);
    assert_eq!(accepted_channels("stable").len(), 1);
    assert!(accepted_channels("bogus").is_empty());
}

#[test]
fn days_are_utc_calendar_dates() {
    assert_eq!(day(0.0), "1970-01-01");
    assert_eq!(day(1_793_558_519.0), "2026-11-01");
    assert_eq!(day(951_782_400.0), "2000-02-29");
    assert_eq!(day(-1.0), "1969-12-31");
}

fn way(
    installed: &str,
    offered: &[&str],
    promoted: &[&str],
    pulled: &[&str],
    kept: &[&str],
) -> Value {
    ring_return(
        &de(&json!({
            "installedBuild": installed, "offered": offered, "promoted": promoted,
            "pulled": pulled, "kept": kept,
        }))
        .unwrap(),
    )
}

#[test]
fn a_dev_build_goes_back_to_the_newest_kept_build_on_the_ring() {
    let offered = ["300", "200"];
    // 450 was a Dev build: not on Nightly, so the way back skips it.
    assert_eq!(
        way("500", &offered, &[], &[], &["450", "300", "200"]),
        json!({"kind": "goBack", "index": 1})
    );
    // A promoted build counts as Nightly after it leaves the feed.
    assert_eq!(
        way("500", &offered, &["120"], &[], &["450", "120"]),
        json!({"kind": "goBack", "index": 1})
    );
}

#[test]
fn a_pulled_build_is_never_the_way_back() {
    assert_eq!(
        way("500", &["300", "200"], &["320", "300"], &["320"], &["320", "300"]),
        json!({"kind": "goBack", "index": 1})
    );
    assert_eq!(way("500", &["200"], &["320"], &["320"], &["320"]), json!({"kind": "waits"}));
}

#[test]
fn nothing_kept_on_the_ring_waits() {
    assert_eq!(way("500", &["300", "200"], &[], &[], &["450"]), json!({"kind": "waits"}));
    assert_eq!(way("500", &["300", "200"], &[], &[], &[]), json!({"kind": "waits"}));
}

#[test]
fn the_running_build_on_the_ring_or_behind_it_takes_the_normal_path() {
    let offered = ["300", "200"];
    assert_eq!(way("300", &offered, &[], &[], &["200"]), json!({"kind": "none"}));
    assert_eq!(way("500", &offered, &["500"], &[], &["300"]), json!({"kind": "none"}));
    assert_eq!(way("250", &offered, &[], &[], &["200"]), json!({"kind": "none"}));
}

#[test]
fn ops_run_through_call() {
    let reply = super::super::call(
        "channels.ring_return",
        &json!({"installedBuild": "500", "offered": ["300"], "kept": ["300"]}),
    )
    .unwrap();
    assert_eq!(reply, json!({"kind": "goBack", "index": 0}));
    let reply = super::super::call(
        "channels.tracks",
        &json!({"index": [], "installedBuild": "1", "followed": "nightly"}),
    )
    .unwrap();
    assert_eq!(reply.as_array().map(Vec::len), Some(4));
    assert_eq!(
        reply[1]["releaseURL"],
        json!("https://github.com/manaflow-ai/cmux/releases/tag/nightly-next")
    );
    let reply = super::super::call(
        "channels.nightly_feed_only",
        &json!({"feedItems": [
            {"version": "9", "displayVersion": "9", "channel": "cmux-next-dev"},
            {"version": "8", "displayVersion": "8", "channel": "cmux-next"},
            {"version": "7", "displayVersion": "7"},
            {"version": "8", "displayVersion": "8"},
        ], "indexed": ["7"], "followed": "nightly"}),
    )
    .unwrap();
    assert_eq!(reply, json!([1]));
    assert_eq!(super::super::call("channels.bogus", &json!({})), Err(OpError::Unknown));
    assert!(matches!(super::super::call("channels.tracks", &json!({})), Err(OpError::Invalid(_))));
}
