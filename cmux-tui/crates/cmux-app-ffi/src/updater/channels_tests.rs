use super::*;

fn entry(build: &str, head: Option<&str>) -> IndexEntry {
    IndexEntry {
        build: build.into(),
        short_version: format!("1.0.0-nightly.{build}"),
        date: "2026-10-20".into(),
        head: head.map(Into::into),
    }
}

fn index() -> Vec<IndexEntry> {
    vec![entry("300", Some("cccccccc")), entry("200", Some("bbbbbbbb")), entry("100", None)]
}

fn input(installed: &str, followed: Ring, limit: i64) -> TracksInput {
    TracksInput {
        index: index(),
        verdicts: HashMap::from([
            ("300".into(), "fail".into()),
            ("200".into(), "pass".into()),
            ("100".into(), "skipped".into()),
        ]),
        pulled: vec![Pulled { build: "300".into(), reason: "crashes on launch".into() }],
        installed_build: installed.into(),
        kept_builds: HashSet::from(["100".to_owned()]),
        followed,
        limit,
        feed_items: Vec::new(),
        tip_feed: false,
    }
}

fn track(tracks: &[Track], ring: Ring) -> Track {
    tracks.iter().find(|t| t.ring == ring).cloned().expect("every ring has a track")
}

fn builds(track: &Track) -> Vec<&str> {
    track.builds.iter().map(|b| b.build.as_str()).collect()
}

fn item(version: &str, channel: Option<&str>) -> FeedItem {
    FeedItem {
        version: version.into(),
        sparkle_channel: channel.map(Into::into),
        ..FeedItem::default()
    }
}

#[test]
fn one_track_per_ring_slowest_first_and_only_the_followed_one_marked() {
    let tracks = tracks(&input("200", Ring::Canary, 10));
    assert_eq!(tracks.iter().map(|t| t.ring).collect::<Vec<_>>(), Ring::ALL.to_vec());
    assert_eq!(
        tracks.iter().filter(|t| t.is_followed).map(|t| t.ring).collect::<Vec<_>>(),
        vec![Ring::Canary]
    );
    assert_eq!(tracks.iter().map(|t| t.builds.len()).collect::<Vec<_>>(), vec![0, 3, 0, 3]);
}

#[test]
fn each_build_carries_its_verdict_pull_and_kept_copy() {
    let nightly = track(&tracks(&input("200", Ring::Nightly, 10)), Ring::Nightly);
    let health: Vec<Health> = nightly.builds.iter().map(|b| b.health).collect();
    assert_eq!(health, vec![Health::Pulled, Health::Promoted, Health::Pending]);
    assert_eq!(
        nightly.builds.first().and_then(|b| b.pulled_reason.as_deref()),
        Some("crashes on launch")
    );
    assert_eq!(
        nightly.builds.iter().map(|b| b.is_kept).collect::<Vec<_>>(),
        vec![false, false, true]
    );
    assert_eq!(nightly.installed().map(|b| b.build.as_str()), Some("200"));
    assert_eq!(
        nightly.release_url.as_deref(),
        Some("https://github.com/manaflow-ai/cmux/releases/tag/nightly-next")
    );
}

#[test]
fn the_dev_track_also_lists_the_feeds_builds_the_index_lacks_newest_first() {
    let mut tip = input("400", Ring::Dev, 10);
    tip.verdicts.clear();
    tip.pulled = vec![Pulled { build: "250".into(), reason: "bad".into() }];
    tip.kept_builds = HashSet::from(["150".to_owned()]);
    tip.tip_feed = true;
    tip.feed_items = vec![
        FeedItem {
            display_version: Some("1.0.0-tip.400".into()),
            date: Some(1_793_558_519.0),
            ..item("400", None)
        },
        item("300", None),
        item("250", None),
        FeedItem { display_version: Some("1.0.0-tip.150".into()), ..item("150", None) },
    ];
    let tracks = tracks(&tip);
    let dev = track(&tracks, Ring::Dev);
    assert_eq!(builds(&dev), vec!["400", "300", "200", "150", "100"]);
    assert_eq!(dev.installed().map(|b| b.short_version.as_str()), Some("1.0.0-tip.400"));
    assert_eq!(dev.installed().map(|b| b.date.as_str()), Some("2026-11-01"));
    assert!(dev.builds.iter().any(|b| b.build == "150" && b.is_kept));
    // The tip feed's builds are not nightlies: Nightly stays the index alone.
    assert_eq!(builds(&track(&tracks, Ring::Nightly)), vec!["300", "200", "100"]);
}

#[test]
fn the_nightly_track_lists_offered_feed_builds_ahead_of_the_index() {
    let mut ahead = input("400", Ring::Nightly, 10);
    ahead.feed_items = vec![
        item("400", Some("cmux-next")),
        item("500", Some("cmux-next-dev")),
        item("400", Some("cmux-next")),
        item("300", Some("cmux-next")),
    ];
    let nightly = track(&tracks(&ahead), Ring::Nightly);
    assert_eq!(builds(&nightly), vec!["400", "300", "200", "100"]);
    let versions: Vec<&str> = nightly_feed_only(&ahead.feed_items, &ahead.index, Ring::Dev)
        .iter()
        .map(|i| i.version.as_str())
        .collect();
    assert_eq!(versions, vec!["400", "500"]);
}

#[test]
fn the_running_build_off_the_recent_list_marks_nothing() {
    assert!(tracks(&input("50", Ring::Nightly, 10)).iter().all(|t| t.installed().is_none()));
    assert_eq!(
        builds(&track(&tracks(&input("200", Ring::Nightly, 2)), Ring::Nightly)),
        vec!["300", "200"]
    );
    assert!(tracks(&input("200", Ring::Nightly, -1)).iter().all(|t| t.builds.is_empty()));
}

#[test]
fn compare_goes_from_the_installed_builds_commit() {
    let nightly = track(&tracks(&input("200", Ring::Nightly, 10)), Ring::Nightly);
    let installed = nightly.installed();
    let urls: Vec<Option<String>> =
        nightly.builds.iter().map(|b| b.compare_url(installed)).collect();
    assert_eq!(
        urls,
        vec![
            Some("https://github.com/manaflow-ai/cmux/compare/bbbbbbbb...cccccccc".into()),
            None,
            None
        ]
    );
    let commits: Vec<Option<String>> = nightly.builds.iter().map(Build::commit_url).collect();
    assert_eq!(
        commits.first().cloned().flatten().as_deref(),
        Some("https://github.com/manaflow-ai/cmux/commit/cccccccc")
    );
    assert_eq!(commits.last().cloned().flatten(), None);
}

#[test]
fn a_feed_value_that_is_not_a_commit_never_becomes_a_link() {
    let odd = Build { build: "1".into(), commit: Some("../../evil".into()), ..Build::default() };
    let other = Build { build: "0".into(), commit: Some("abcdef12".into()), ..Build::default() };
    assert_eq!(odd.commit_url(), None);
    assert_eq!(odd.compare_url(Some(&other)), None);
    assert!(!is_commit("abc123"));
    assert!(is_commit("abc1234"));
}

fn strings(list: &[&str]) -> Vec<String> {
    list.iter().map(|s| (*s).to_owned()).collect()
}

fn set(list: &[&str]) -> HashSet<String> {
    list.iter().map(|s| (*s).to_owned()).collect()
}

#[test]
fn a_dev_build_nightly_has_not_reached_goes_back_to_the_newest_kept_nightly_build() {
    let offered = strings(&["300", "200"]);
    let way = ring_return("500", &offered, &set(&[]), &set(&[]), &strings(&["450", "300", "200"]));
    assert_eq!(way, Way::GoBack { index: 1 });
    let promoted =
        ring_return("500", &offered, &set(&["120"]), &set(&[]), &strings(&["450", "120"]));
    assert_eq!(promoted, Way::GoBack { index: 1 });
}

#[test]
fn a_pulled_build_is_never_the_way_back_even_with_its_canary_pass() {
    let offered = strings(&["300", "200"]);
    let way = ring_return(
        "500",
        &offered,
        &set(&["320", "300"]),
        &set(&["320"]),
        &strings(&["320", "300"]),
    );
    assert_eq!(way, Way::GoBack { index: 1 });
    let waits =
        ring_return("500", &strings(&["200"]), &set(&["320"]), &set(&["320"]), &strings(&["320"]));
    assert_eq!(waits, Way::Waits);
}

#[test]
fn nothing_kept_on_the_ring_waits_and_the_ring_ahead_takes_the_normal_path() {
    let offered = strings(&["300", "200"]);
    assert_eq!(ring_return("500", &offered, &set(&[]), &set(&[]), &strings(&["450"])), Way::Waits);
    assert_eq!(ring_return("500", &offered, &set(&[]), &set(&[]), &[]), Way::Waits);
    assert_eq!(ring_return("300", &offered, &set(&[]), &set(&[]), &strings(&["200"])), Way::None);
    assert_eq!(
        ring_return("500", &offered, &set(&["500"]), &set(&[]), &strings(&["300"])),
        Way::None
    );
    assert_eq!(ring_return("250", &offered, &set(&[]), &set(&[]), &strings(&["200"])), Way::None);
}

#[test]
fn the_pr_list_keeps_each_pr_once_in_order() {
    let items = vec![
        ChangeItem { pr: Some(7), title: "a".into() },
        ChangeItem { pr: None, title: "direct".into() },
        ChangeItem { pr: Some(3), title: "b".into() },
        ChangeItem { pr: Some(7), title: "again".into() },
    ];
    assert_eq!(
        pr_list(&items),
        vec![Pr { number: 7, title: "a".into() }, Pr { number: 3, title: "b".into() }]
    );
}

#[test]
fn format_fills_sequential_and_positional_arguments() {
    assert_eq!(format("PRs (%lld)", &strings(&["4"])), "PRs (4)");
    assert_eq!(format("Go Back to %@", &strings(&["Nightly"])), "Go Back to Nightly");
    assert_eq!(
        format(
            "This Mac stays on %1$@ until %2$@ reaches a newer build.",
            &strings(&["1.0", "Nightly"])
        ),
        "This Mac stays on 1.0 until Nightly reaches a newer build."
    );
    assert_eq!(format("%2$@ before %1$@", &strings(&["a", "b"])), "b before a");
    assert_eq!(format("100%% and %q", &[]), "100% and %q");
    assert_eq!(format("%@ missing", &[]), " missing");
}

#[test]
fn day_reads_utc_civil_dates() {
    assert_eq!(day(0.0), "1970-01-01");
    assert_eq!(day(1_793_558_519.0), "2026-11-01");
    assert_eq!(day(951_782_400.0), "2000-02-29");
}

fn text() -> BTreeMap<String, String> {
    [
        ("title", "Channels"),
        ("installed", "This Mac runs %@."),
        ("you_are_here", "You Are Here"),
        ("switch", "Switch"),
        ("empty", "No builds on this channel yet."),
        ("prs", "PRs (%lld)"),
        ("goBack", "Go Back to %@"),
        ("goBackDetail", "Restarts once into %@."),
        ("waits", "This Mac stays on %1$@ until %2$@ reaches a newer build."),
        ("ring.nightly", "Nightly"),
        ("ring.dev", "Dev"),
        ("health.promoted", "Promoted"),
        ("health.pulled", "Pulled"),
    ]
    .iter()
    .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
    .collect()
}

#[test]
fn the_card_carries_each_build_its_links_prs_and_switch() {
    let tracks = tracks(&input("200", Ring::Nightly, 10));
    let page = page(&PageInput {
        tracks,
        prs: BTreeMap::from([("300".to_owned(), vec![Pr { number: 9, title: "Fix".into() }])]),
        ring: Ring::Nightly,
        way: PageWay::default(),
        switches: true,
        installed_version: "1.0.0-nightly.200".into(),
        text: text(),
    });
    assert_eq!(page.get("title"), Some(&json!("Channels")));
    assert_eq!(page.get("installed"), Some(&json!("This Mac runs 1.0.0-nightly.200.")));
    assert_eq!(page.get("switch"), Some(&Value::Null));
    assert_eq!(page.pointer("/labels/you_are_here"), Some(&json!("You Are Here")));
    assert_eq!(page.pointer("/labels/kept"), Some(&json!("")));
    assert_eq!(page.pointer("/tracks/0/empty"), Some(&json!("No builds on this channel yet.")));
    assert_eq!(page.pointer("/tracks/1/title"), Some(&json!("Nightly")));
    assert_eq!(page.pointer("/tracks/1/empty"), Some(&Value::Null));
    let pulled = page.pointer("/tracks/1/builds/0").cloned().unwrap_or_default();
    assert_eq!(pulled.get("health_title"), Some(&json!("Pulled")));
    assert_eq!(pulled.get("switch"), Some(&json!(false)));
    assert_eq!(pulled.get("prs_label"), Some(&json!("PRs (1)")));
    assert_eq!(
        pulled.pointer("/prs/0/url"),
        Some(&json!("https://github.com/manaflow-ai/cmux/pull/9"))
    );
    assert_eq!(
        pulled.get("compare_url"),
        Some(&json!("https://github.com/manaflow-ai/cmux/compare/bbbbbbbb...cccccccc"))
    );
    let installed = page.pointer("/tracks/1/builds/1").cloned().unwrap_or_default();
    assert_eq!(installed.get("switch"), Some(&json!(false)));
    assert_eq!(installed.get("prs_label"), Some(&Value::Null));
    let oldest = page.pointer("/tracks/1/builds/2").cloned().unwrap_or_default();
    assert_eq!(oldest.get("switch"), Some(&json!(true)));
    assert_eq!(oldest.get("health_title"), Some(&Value::Null));
    assert_eq!(oldest.get("commit"), Some(&Value::Null));
}

#[test]
fn the_cards_switch_carries_the_go_back_button_or_the_wait_line() {
    let back = page(&PageInput {
        tracks: Vec::new(),
        prs: BTreeMap::new(),
        ring: Ring::Nightly,
        way: PageWay {
            way: "goBack".into(),
            build: Some("300".into()),
            short_version: Some("1.0.0-nightly.300".into()),
        },
        switches: false,
        installed_version: "1.0.0-dev.500".into(),
        text: text(),
    });
    assert_eq!(
        back.get("switch"),
        Some(&json!({
            "ring": "nightly", "build": "300", "action": "Go Back to Nightly",
            "detail": "Restarts once into 1.0.0-nightly.300.",
        }))
    );
    let waits = page(&PageInput {
        tracks: Vec::new(),
        prs: BTreeMap::new(),
        ring: Ring::Nightly,
        way: PageWay { way: "waits".into(), ..PageWay::default() },
        switches: false,
        installed_version: "1.0.0-dev.500".into(),
        text: text(),
    });
    assert_eq!(
        waits.pointer("/switch/detail"),
        Some(&json!("This Mac stays on 1.0.0-dev.500 until Nightly reaches a newer build."))
    );
}

#[test]
fn the_ops_answer_through_the_updater_call() {
    let reply = crate::updater::call(
        "channels.ring_return",
        &json!({"installedBuild": "500", "offered": ["300"], "kept": ["450", "300"]}),
    );
    assert_eq!(reply, Ok(json!({"way": "goBack", "index": 1})));
    let tracks = crate::updater::call(
        "channels.tracks",
        &json!({"index": [{"build": "2", "shortVersion": "v2", "date": "d"}], "installedBuild": "2", "followed": "nightly"}),
    );
    assert_eq!(
        tracks.as_ref().ok().and_then(|t| t.pointer("/1/builds/0/isInstalled")),
        Some(&json!(true))
    );
    assert_eq!(crate::updater::call("channels.nope", &json!({})), Err(OpError::Unknown));
}
