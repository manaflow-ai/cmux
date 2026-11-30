use super::*;

const NOW: u64 = 1_800_000_000_000;

fn reading(remaining: u64) -> Reading {
    Reading { limit: 5000, remaining, reset_ms: NOW + HOUR_MS, read_ms: NOW }
}

#[test]
fn a_caller_over_its_cap_is_refused_only_while_the_pool_is_low() {
    let mut b = Budget::default();
    // 170 a minute pace: spread the reads over the hour.
    for i in 0..CALLER_READS_PER_HOUR as u64 + 10 {
        let mut fresh = reading(4000);
        fresh.read_ms = NOW + i * 5000;
        b.set_pool_reading(Pool::Core, fresh);
        assert!(
            b.admit_read("lane/a", Pool::Core, Class::Reader, true, NOW + i * 5000).is_ok(),
            "pool high: no cap"
        );
    }
    let t = NOW + 3_100_000;
    // Over the reserve but under the floor (15% of the limit with the hour still ahead): a
    // merge-critical read runs on to its cap and `MERGE_CRITICAL_EXTRA_PER_HOUR` past it.
    b.set_pool_reading(
        Pool::Core,
        Reading { limit: 5000, remaining: 700, reset_ms: t + HOUR_MS, read_ms: t },
    );
    let room = CALLER_READS_PER_HOUR + MERGE_CRITICAL_EXTRA_PER_HOUR - (CALLER_READS_PER_HOUR + 10);
    for _ in 0..room {
        assert!(b.admit_read("lane/a", Pool::Core, Class::MergeCritical, true, t).is_ok());
    }
    let e = b.admit_read("lane/a", Pool::Core, Class::MergeCritical, true, t).unwrap_err();
    assert_eq!(e.code, -32044);
    let data = e.data.unwrap();
    assert_eq!(data["reason"], "github.budget.caller");
    assert_eq!(data["caller"], "lane/a");
    assert!(data["retryAfterMs"].as_u64().unwrap() > 0);
    assert!(
        b.admit_read("lane/b", Pool::Core, Class::MergeCritical, true, t).is_ok(),
        "another caller still reads"
    );
}

#[test]
fn under_the_floor_only_merge_critical_reads_run() {
    let mut b = Budget::default();
    b.set_pool_reading(Pool::Core, reading(4000));
    for _ in 0..30 {
        assert!(b.admit_read("lane/loop", Pool::Core, Class::Reader, true, NOW).is_ok());
    }
    assert!(b.admit_read("lane/other", Pool::Core, Class::Reader, true, NOW).is_ok());
    // 600 left: over the 500 reserve, under the 750 floor.
    b.set_pool_reading(Pool::Core, reading(600));
    let e = b.admit_read("lane/new", Pool::Core, Class::Reader, true, NOW).unwrap_err();
    let data = e.data.clone().unwrap();
    assert_eq!(data["reason"], "github.budget.floor");
    assert_eq!(data["pool"], "core");
    assert_eq!(data["topSpender"], json!({"caller": "lane/loop", "calls": 30, "of": 31}));
    assert!(e.message.contains("kept for merges"), "{}", e.message);
    assert!(e.message.contains("lane/loop, 30 of 31 calls (96%)"), "{}", e.message);
    assert!(b.admit_read("lane/new", Pool::Core, Class::MergeCritical, true, NOW).is_ok());
    assert_eq!(b.reading(Pool::Core).unwrap().remaining, 599);
    // The floor is the keyring's: an App token's read is not held to it.
    assert!(b.admit_read("lane/new", Pool::Core, Class::Reader, false, NOW).is_ok());
    // And the hard reserve holds merge-critical reads too.
    b.set_pool_reading(Pool::Core, reading(HARD_RESERVE));
    let e = b.admit_read("lane/new", Pool::Core, Class::MergeCritical, true, NOW).unwrap_err();
    assert_eq!(e.data.unwrap()["reason"], "github.budget.pool");
    assert!(e.message.contains("biggest spender of it on this Mac"), "{}", e.message);
}

#[test]
fn the_ledger_counts_each_pool_by_caller_for_the_hour() {
    let mut b = Budget::default();
    b.set_readings(Readings { core: reading(5000), graphql: Some(reading(5000)) });
    for _ in 0..3 {
        b.admit_read("lane/a", Pool::Graphql, Class::Reader, true, NOW).unwrap();
    }
    b.admit_read("lane/b", Pool::Graphql, Class::Reader, true, NOW).unwrap();
    b.admit_read("lane/b", Pool::Core, Class::Reader, true, NOW).unwrap();
    b.admit_read("lane/c", Pool::Graphql, Class::Reader, true, NOW).unwrap();
    let rows = b.ledger(NOW + 1);
    let graphql = rows.iter().find(|r| r.pool == Pool::Graphql).unwrap();
    assert_eq!(graphql.spent, 5);
    assert_eq!(graphql.limit, Some(5000));
    assert_eq!(
        graphql.consumers,
        vec![("lane/a".into(), 3), ("lane/b".into(), 1), ("lane/c".into(), 1)]
    );
    let core = rows.iter().find(|r| r.pool == Pool::Core).unwrap();
    assert_eq!(core.consumers, vec![("lane/b".into(), 1)]);
    let actions = rows.iter().find(|r| r.pool == Pool::Actions).unwrap();
    assert_eq!((actions.spent, actions.limit, actions.top()), (0, None, None));
    assert_eq!(core.to_json()["consumers"][0], json!({"caller": "lane/b", "calls": 1}));
    // An hour on, it is empty again.
    assert!(b.ledger(NOW + HOUR_MS).iter().all(|r| r.spent == 0));
}

#[test]
fn writes_are_held_to_githubs_secondary_limits_with_a_merge_reserve() {
    let mut b = Budget::default();
    let plain_minute = WRITES_PER_MINUTE - MERGE_WRITE_RESERVE_MINUTE;
    for _ in 0..plain_minute {
        b.admit_write("lane/a", Class::Reader, NOW).unwrap();
    }
    let e = b.admit_write("lane/b", Class::Reader, NOW).unwrap_err();
    assert_eq!(e.code, -32044);
    assert_eq!(e.data.as_ref().unwrap()["reason"], "github.budget.write_pace");
    // A merge still runs, up to the full minute.
    for _ in 0..MERGE_WRITE_RESERVE_MINUTE {
        b.admit_write("lane/land", Class::MergeCritical, NOW).unwrap();
    }
    let e = b.admit_write("lane/land", Class::MergeCritical, NOW).unwrap_err();
    assert_eq!(e.data.as_ref().unwrap()["reason"], "github.budget.write_pace");
    let retry = e.data.as_ref().unwrap()["retryAfterMs"].as_u64().unwrap();
    assert!(retry >= MINUTE_MS && retry < MINUTE_MS + RETRY_SPREAD_MS);
    // A minute on, the minute's slots are back.
    b.admit_write("lane/b", Class::Reader, NOW + MINUTE_MS).unwrap();

    // The hour: spread writes so the minute never binds.
    let mut b = Budget::default();
    let plain_hour = WRITES_PER_HOUR - MERGE_WRITE_RESERVE_HOUR;
    for i in 0..plain_hour as u64 {
        b.admit_write("lane/loop", Class::Reader, NOW + i * 1000).unwrap();
    }
    let t = NOW + plain_hour as u64 * 1000;
    let e = b.admit_write("lane/other", Class::Reader, t).unwrap_err();
    let data = e.data.as_ref().unwrap();
    assert_eq!(data["reason"], "github.budget.write_hour");
    assert_eq!(data["topSpender"]["caller"], "lane/loop");
    b.admit_write("lane/land", Class::MergeCritical, t).unwrap();
    // Writes never count toward a caller's reads.
    b.set_pool_reading(Pool::Core, reading(4000));
    assert!(b.callers.get("lane/loop").is_none());
    let rows = b.ledger(t);
    let write = rows.iter().find(|r| r.pool == Pool::Write).unwrap();
    assert_eq!(write.spent, plain_hour + 1);
    assert_eq!(write.limit, Some(WRITES_PER_HOUR as u64));
    assert_eq!(write.top(), Some(("lane/loop", plain_hour)));
    assert_eq!(write.to_json()["pool"], "write");
    // An hour after the first, the window holds the plain hour less one and the merge's write:
    // a plain write is still over its share (the merge's write counts, as a merge read counts
    // toward the read floor). An hour after the second, it frees again.
    let e = b.admit_write("lane/other", Class::Reader, NOW + HOUR_MS).unwrap_err();
    assert_eq!(e.data.as_ref().unwrap()["reason"], "github.budget.write_hour");
    b.admit_write("lane/other", Class::Reader, NOW + HOUR_MS + 1000).unwrap();
}

#[test]
fn merges_are_the_merge_critical_writes() {
    let cases: &[(&[&str], Class)] = &[
        (&["pr", "merge", "12", "--squash"], Class::MergeCritical),
        (&["api", "-X", "PUT", "repos/o/r/pulls/12/merge"], Class::MergeCritical),
        (
            &["api", "--method=put", "/repos/o/r/pulls/12/merge", "-f", "merge_method=squash"],
            Class::MergeCritical,
        ),
        (&["api", "repos/o/r/pulls/12/merge"], Class::Reader),
        (&["api", "-X", "POST", "repos/o/r/issues/12/comments", "-f", "body=x"], Class::Reader),
        (&["pr", "comment", "12", "--body", "x"], Class::Reader),
        (&["pr", "create", "--title", "t"], Class::Reader),
    ];
    for (args, want) in cases {
        assert_eq!(write_class_of(args), *want, "{args:?}");
    }
}

#[test]
fn a_single_pr_view_is_merge_critical() {
    let cases: &[(&[&str], Class)] = &[
        (&["pr", "view", "12", "--json=number,title", "--repo=o/r"], Class::MergeCritical),
        (&["pr", "view", "12"], Class::MergeCritical),
        (&["pr", "view", "--json=number"], Class::Reader),
        (&["pr", "view", "lane/x"], Class::Reader),
        (&["pr", "list", "--json", "number"], Class::Reader),
        (&["repo", "view", "o/r", "--json=url"], Class::Reader),
        (&["api", "repos/o/r/pulls/1"], Class::Reader),
    ];
    for (args, class) in cases {
        assert_eq!(class_of(args), *class, "{args:?}");
    }
}

#[test]
fn the_hard_reserve_refuses_every_read() {
    let mut b = Budget::default();
    b.set_pool_reading(Pool::Core, reading(HARD_RESERVE));
    let e = b.admit_read("lane/a", Pool::Core, Class::Reader, true, NOW).unwrap_err();
    assert_eq!(e.data.unwrap()["reason"], "github.budget.pool");
    // An App token's read draws from another pool.
    assert!(b.admit_read("lane/a", Pool::Core, Class::Reader, false, NOW).is_ok());
}

#[test]
fn reads_are_paced_across_callers() {
    let mut b = Budget::default();
    b.set_pool_reading(Pool::Core, reading(5000));
    for i in 0..PACE_PER_MINUTE {
        assert!(b.admit_read(&format!("lane/{i}"), Pool::Core, Class::Reader, true, NOW).is_ok());
    }
    let e = b.admit_read("lane/x", Pool::Core, Class::Reader, true, NOW + 1).unwrap_err();
    assert_eq!(e.data.unwrap()["reason"], "github.budget.pace");
    assert!(b.admit_read("lane/x", Pool::Core, Class::Reader, true, NOW + MINUTE_MS).is_ok());
}

#[test]
fn no_reading_holds_every_caller_to_its_cap() {
    let mut b = Budget::default();
    for i in 0..CALLER_READS_PER_HOUR as u64 {
        assert!(b.admit_read("lane/a", Pool::Core, Class::Reader, true, NOW + i * 1000).is_ok());
    }
    let e = b.admit_read("lane/a", Pool::Core, Class::Reader, true, NOW + 700_000).unwrap_err();
    assert_eq!(e.data.unwrap()["reason"], "github.budget.caller");
}

#[test]
fn the_floor_shrinks_toward_the_reset() {
    let r = reading(1000);
    assert_eq!(r.floor(NOW), 750);
    assert_eq!(r.floor(NOW + HOUR_MS - 60_000), 100, "never under 2% of the limit");
}

#[test]
fn rate_limit_answer_parses() {
    let body = br#"{"resources":{"core":{"limit":5000,"remaining":4321,"reset":1800003600},"graphql":{"limit":5000,"remaining":120,"reset":1800001800}}}"#;
    let r = parse_reading(body, NOW).unwrap();
    assert_eq!((r.core.limit, r.core.remaining, r.core.reset_ms), (5000, 4321, 1_800_003_600_000));
    let g = r.graphql.unwrap();
    assert_eq!((g.remaining, g.reset_ms), (120, 1_800_001_800_000));
    let core_only = br#"{"resources":{"core":{"limit":5000,"remaining":1,"reset":1800003600}}}"#;
    assert!(parse_reading(core_only, NOW).unwrap().graphql.is_none());
    assert!(parse_reading(b"{}", NOW).is_none());
}

#[test]
fn each_read_is_judged_against_the_pool_it_spends() {
    let mut b = Budget::default();
    b.set_readings(Readings { core: reading(4000), graphql: Some(reading(HARD_RESERVE - 1)) });
    // GraphQL spent: a `--json` view is refused, naming the pool; a REST read still runs.
    let e = b.admit_read("lane/a", Pool::Graphql, Class::Reader, true, NOW).unwrap_err();
    let data = e.data.unwrap();
    assert_eq!(data["reason"], "github.budget.pool");
    assert_eq!(data["pool"], "graphql");
    assert!(e.message.contains("graphql pool"), "{}", e.message);
    assert!(b.admit_read("lane/a", Pool::Core, Class::Reader, true, NOW).is_ok());
    // Only the pool a read spends is counted down.
    assert_eq!(b.reading(Pool::Core).unwrap().remaining, 3999);
    assert_eq!(b.reading(Pool::Graphql).unwrap().remaining, HARD_RESERVE - 1);
}

#[test]
fn the_actions_counter_is_held_to_core_until_its_own_reading() {
    let mut b = Budget::default();
    b.set_readings(Readings { core: reading(HARD_RESERVE), graphql: Some(reading(5000)) });
    let e = b.admit_read("lane/a", Pool::Actions, Class::Reader, true, NOW).unwrap_err();
    assert_eq!(e.data.unwrap()["pool"], "core", "no Actions reading yet: core's");
    b.set_pool_reading(Pool::Actions, reading(3000));
    assert!(b.admit_read("lane/a", Pool::Actions, Class::Reader, true, NOW).is_ok());
    assert_eq!(b.reading(Pool::Actions).unwrap().remaining, 2999);
    assert_eq!(b.reading(Pool::Core).unwrap().remaining, HARD_RESERVE);
}

#[test]
fn a_stale_graphql_reading_holds_callers_to_their_cap_not_core() {
    let mut b = Budget::default();
    let mut old = reading(5000);
    old.read_ms = NOW - READING_TTL_MS - 1;
    b.set_readings(Readings { core: reading(5000), graphql: Some(old) });
    for i in 0..CALLER_READS_PER_HOUR as u64 {
        assert!(b.admit_read("lane/a", Pool::Graphql, Class::Reader, true, NOW + i * 400).is_ok());
    }
    let e = b.admit_read("lane/a", Pool::Graphql, Class::Reader, true, NOW + 300_000).unwrap_err();
    assert_eq!(e.data.unwrap()["reason"], "github.budget.caller");
}

#[test]
fn gh_commands_map_to_the_pool_they_spend() {
    let cases: &[(&[&str], Pool)] = &[
        (&["pr", "view", "1", "--json=number,title", "--repo=o/r"], Pool::Graphql),
        (&["repo", "view", "o/r", "--json=url"], Pool::Graphql),
        (&["pr", "list", "--json", "number"], Pool::Graphql),
        (&["api", "graphql", "-f", "query=x"], Pool::Graphql),
        (&["api", "/graphql"], Pool::Graphql),
        (&["api", "repos/o/r/actions/runs/1/jobs"], Pool::Actions),
        (&["api", "-X", "GET", "repos/o/r/actions/runs?per_page=5"], Pool::Actions),
        (&["run", "view", "1", "--log-failed"], Pool::Actions),
        (&["workflow", "list"], Pool::Actions),
        (&["api", "repos/o/r/pulls/1"], Pool::Core),
        (&["api", "repos/o/actions-tools/pulls"], Pool::Core),
        (&["pr", "diff", "1"], Pool::Core),
    ];
    for (args, pool) in cases {
        assert_eq!(pool_of(args), *pool, "{args:?}");
    }
}
