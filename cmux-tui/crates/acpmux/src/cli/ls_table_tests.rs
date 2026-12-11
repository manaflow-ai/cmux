use super::*;
use serde_json::json;

const NOW: u64 = 1_800_000_000_000;

fn lane(name: &str) -> Value {
    json!({"name": name, "titleSource": "named", "harness": "claude", "status": "running",
           "state": "running", "turnCount": 3, "updatedAt": NOW - 5_000, "parentId": null,
           "pendingPermissions": 0, "stuckReason": null, "lane": {"state": "working"},
           "lastPrompt": "a long brief", "tags": {}})
}

fn with(mut row: Value, patch: Value) -> Value {
    for (k, v) in patch.as_object().unwrap() {
        row[k] = v.clone();
    }
    row
}

fn compact(rows: &[Value]) -> String {
    render(rows, Some(&[]), View::default(), false, NOW)
}

#[test]
fn the_default_lists_only_live_named_lanes_and_counts_the_rest() {
    let rows = vec![
        lane("ao-cli-ls"),
        with(lane("old"), json!({"status": "closed", "state": "closed"})),
        with(lane("review-27899"), json!({"harness": "codex-review-box"})),
        with(lane("rev-tagged"), json!({"harness": "codex", "tags": {"review.verdict": "SHIP"}})),
        with(lane("child"), json!({"parentId": "01a1"})),
        with(lane("codex-2"), json!({"harness": "codex", "titleSource": "harness"})),
        with(lane(""), json!({})),
    ];
    let out = compact(&rows);
    let lines: Vec<&str> = out.lines().collect();
    assert_eq!(lines[0], "NAME       STATE    TURNS  AGE", "{out}");
    assert_eq!(lines[1], "ao-cli-ls  working  3      5s", "{out}");
    assert_eq!(
        lines[2],
        "6 more hidden (1 closed, 2 reviewers, 1 sub-sessions, 2 unnamed): acpmux ls --all"
    );
    assert_eq!(lines.len(), 3, "{out}");
}

#[test]
fn all_lists_the_hidden_rows_and_a_filter_hides_none() {
    let rows = vec![lane("a"), with(lane("old"), json!({"status": "closed", "state": "closed"}))];
    let all = render(&rows, Some(&[]), View { all: true, wide: false }, false, NOW);
    let old_row = |out: &str| out.lines().any(|l| l.starts_with("old ") && l.contains(" done "));
    assert!(old_row(&all), "{all}");
    assert!(!all.contains("hidden"), "{all}");
    let filtered = render(&rows, Some(&[]), View::default(), true, NOW);
    assert!(old_row(&filtered), "{filtered}");
}

#[test]
fn a_named_session_whose_name_looks_generated_is_kept() {
    // Someone ran `acpmux new -n codex-2`: the daemon marks it launched, or named once renamed.
    for source in ["launched", "named"] {
        let named = with(lane("codex-2"), json!({"harness": "codex", "titleSource": source}));
        assert!(compact(&[named]).contains("codex-2"), "{source}");
    }
    // A lane named after its harness and more is someone's name too.
    let lane_name =
        with(lane("codex-review"), json!({"harness": "codex", "titleSource": "harness"}));
    assert!(compact(&[lane_name]).contains("codex-review"));
}

#[test]
fn stuck_says_why_in_a_few_words() {
    let cases = [
        (json!({"pendingPermissions": 1}), "waiting", "permission"),
        (json!({"pendingPermissions": 2}), "waiting", "2 permissions"),
        (json!({"state": "stuck", "stuckReason": "capacity"}), "working", "capacity"),
        (
            json!({"state": "stuck", "stuckReason": "harness_unavailable"}),
            "working",
            "harness down",
        ),
        (json!({"state": "idle", "lane": {"state": "failed"}}), "working", "failed turn"),
        // Paused: acpmux continues it by itself, and says when (`hub/pause_state.rs`).
        (
            json!({"state": "idle", "lane": {"state": "failed"},
                   "lastTurn": {"status": "failed", "errorText": "API Error: Repeated 529 Overloaded errors"},
                   "retry": {"attempt": 2, "of": 4, "reason": "capacity", "nextAt": 1_795_560_060_000_u64,
                             "promptId": "p", "turnId": "t"}}),
            "working",
            "paused: capacity, resumes 22:41Z",
        ),
        (
            json!({"rateLimitedUntil": 1_795_560_060_000_u64}),
            "working",
            "paused: rate limit, resumes 22:41Z",
        ),
        // Stranded: failed, and nothing will continue it.
        (
            json!({"state": "idle", "status": "idle", "lane": {"state": "failed"},
                   "lastTurn": {"status": "failed", "errorText": "No space left on device (os error 28)"}}),
            "errored",
            "stranded: disk",
        ),
        (
            json!({"harnessSandboxFailed": NOW - 60_000, "harnessSandboxFailing": true}),
            "errored",
            "harness sandbox",
        ),
        // A stalled turn or a question still shows while it fails.
        (
            json!({"harnessSandboxFailing": true,
                   "lane": {"state": "working", "stalledSince": NOW - 12 * 60_000}}),
            "errored",
            "stalled 12m",
        ),
        (json!({"harnessSandboxFailing": true, "lane": {"state": "input"}}), "errored", "question"),
        (
            json!({"lane": {"state": "working", "stalledSince": NOW - 12 * 60_000}}),
            "working",
            "stalled 12m",
        ),
    ];
    for (patch, state, why) in cases {
        let out = compact(&[with(lane("x"), patch.clone())]);
        let row = out.lines().nth(1).unwrap();
        let cells: Vec<&str> = row.split("  ").filter(|c| !c.is_empty()).map(str::trim).collect();
        assert_eq!(cells[1], state, "{patch}: {out}");
        assert_eq!(cells.last().copied(), Some(why), "{patch}: {out}");
        assert!(out.starts_with("NAME  STATE"), "{out}");
        assert!(out.lines().next().unwrap().ends_with("STUCK"), "{out}");
    }
}

/// A refusal its harness recovered from (`harnessSandboxFailed` without `harnessSandboxFailing`)
/// is history: the row needs no one.
#[test]
fn a_recovered_harness_sandbox_says_nothing() {
    let past = json!({"harnessSandboxFailed": NOW - 60_000, "harnessSandboxFailing": false});
    let out = compact(&[with(lane("x"), past)]);
    assert!(!out.contains("harness sandbox"), "{out}");
    assert!(!out.lines().next().unwrap().ends_with("STUCK"), "{out}");
}

/// An older daemon or a peer sends only `harnessSandboxFailed`, which then meant it fails: the
/// row still warns. An explicit `harnessSandboxFailing: false` is a recovery and says nothing.
#[test]
fn an_older_row_with_only_the_first_refusal_still_warns() {
    let old = json!({"harnessSandboxFailed": NOW - 60_000});
    let out = compact(&[with(lane("x"), old)]);
    assert!(out.lines().nth(1).unwrap().ends_with("harness sandbox"), "{out}");
    let recovered = json!({"harnessSandboxFailed": NOW - 60_000, "harnessSandboxFailing": false});
    let out = compact(&[with(lane("x"), recovered)]);
    assert!(!out.contains("harness sandbox"), "{out}");
}

/// The STUCK cell of a lane whose harness refuses every command, compact and wide (printed for
/// review with `--nocapture`), beside a recovered one and a healthy one.
#[test]
fn a_failing_harness_sandbox_shows_in_compact_and_wide() {
    let rows = [
        with(
            lane("model-picker"),
            json!({"harnessSandboxFailed": NOW - 60_000, "harnessSandboxFailing": true}),
        ),
        with(
            lane("recovered"),
            json!({"harnessSandboxFailed": NOW - 60_000, "harnessSandboxFailing": false}),
        ),
        lane("healthy"),
    ];
    for wide in [false, true] {
        let out = render(&rows, Some(&[]), View { all: false, wide }, false, NOW);
        println!("{out}");
        let line = |name: &str| out.lines().find(|l| l.starts_with(name)).unwrap().to_owned();
        assert!(out.lines().next().unwrap().contains("STUCK"), "{out}");
        assert!(line("model-picker").contains("harness sandbox"), "{out}");
        assert!(!line("recovered").contains("harness sandbox"), "{out}");
    }
}

#[test]
fn host_shows_only_when_a_row_is_on_a_peer() {
    assert!(!compact(&[lane("a")]).contains("HOST"));
    let peer = with(lane("b"), json!({"peer": "huge-blue", "peerState": "connected"}));
    let out = compact(&[lane("a"), peer]);
    assert!(out.lines().next().unwrap().starts_with("NAME  HOST"), "{out}");
    assert!(out.contains("b     huge-blue"), "{out}");
    assert!(out.contains("a     -"), "{out}");
}

/// A row from the send relay's kept listing (`ls_far.rs`) has a peer, its `asOfMs` and no link
/// state: it shows its own state, never `peer down` (cmuxterm-hq
/// `docs/findings/2026-11-23-acpmux-ls-peer-down-rows.md`: 2,000 of 2,000 such rows read so).
#[test]
fn a_relay_row_from_the_kept_listing_shows_its_state_not_peer_down() {
    let kept = |state: &str| {
        with(
            lane(&format!("gcp-agent-lane-2/{state}")),
            json!({"peer": "gcp-agent-lane-2", "asOfMs": NOW - 30_000, "state": state, "status": state}),
        )
    };
    let out = compact(&[kept("running"), kept("ready")]);
    assert!(!out.contains("peer down") && !out.contains("unknown"), "{out}");
    let line = |n: &str| out.lines().find(|l| l.starts_with(n)).unwrap().to_owned();
    assert!(line("gcp-agent-lane-2/running").contains(" working"), "{out}");
    assert!(line("gcp-agent-lane-2/ready").contains(" waiting"), "{out}");
}

#[test]
fn an_unreachable_peer_reads_one_of_four_and_is_never_dropped() {
    let stale = with(
        lane("far"),
        json!({"peer": "cmux16", "peerState": "offline", "stale": true, "state": "running"}),
    );
    let peers = [
        json!({"name": "cmux16", "state": "offline", "downSince": NOW - 3 * 60_000}),
        json!({"name": "air-blue", "state": "reconnecting", "downSince": null}),
        json!({"name": "huge-blue", "state": "connected"}),
    ];
    let out = render(&[stale], Some(&peers), View::default(), false, NOW);
    let row = out.lines().nth(1).unwrap();
    // Leo: "they're waiting or they're working or they're done or they're errored".
    assert!(row.contains(" waiting ") && row.ends_with("cmux16 answering"), "{out}");
    assert!(!out.contains("unknown") && !out.contains("reconnecting"), "{out}");
    assert!(
        out.contains(
            "DOWN cmux16: not answering for 3m; its sessions are last known: waiting 15m, then \
             unfinished ones errored"
        ),
        "{out}"
    );
    // A down peer with no rows at all still gets its line.
    assert!(out.contains("DOWN air-blue: not answering;"), "{out}");
    assert!(!out.contains("huge-blue"), "{out}");
    // Peer states that could not be read are said, not taken as none down.
    let unread = render(&[lane("a")], None, View::default(), false, NOW);
    assert!(unread.contains("PEERS UNREAD: their link states could not be read"), "{unread}");
}

#[test]
fn warn_is_one_word_and_shows_only_while_a_row_has_one() {
    assert!(!compact(&[lane("a")]).contains("WARN"));
    // Warnings as the daemon decides them (`hub/usage_warnings.rs`), for a row named `big`.
    let stats = json!({"autocompact": "none", "contextTokens": 955_000, "subagents1h": 90});
    let summary = json!({"name": "big", "status": "idle", "family": "claude", "usageStats": stats});
    // The no-cap rule is opt-in (`usageWarnings.autocompactCap`); turned on here to draw all three.
    let limits = crate::config::UsageLimits { autocompact_cap: true, ..Default::default() };
    let warnings = crate::hub::usage_warnings::usage_warnings(&summary, &limits);
    let warned = with(lane("big"), json!({"usageWarnings": warnings}));
    let out = compact(&[lane("a"), warned.clone()]);
    assert!(out.lines().next().unwrap().ends_with("WARN"), "{out}");
    assert!(out.lines().any(|l| l.starts_with("big") && l.ends_with("warn")), "{out}");
    let wide = render(&[warned], Some(&[]), View { all: false, wide: true }, false, NOW);
    // Wide names each rule with its number and the command that answers it.
    assert!(
        wide.contains(
            "no-cap: sessions rotate big --harness claude-sr2; \
             ctx 955k: acpmux send big /compact | sessions rotate big; \
             90 sub/h: acpmux session cancel big"
        ),
        "{wide}"
    );
}

/// A live agent host on another build than the daemon's (`hostBuildDiffers`) shows in WARN: `other
/// build` in the compact view, with the host's build in wide; a host on the daemon's build or no
/// host shows nothing.
#[test]
fn warn_names_a_live_host_on_another_build() {
    let current = with(lane("new"), json!({"hostBuild": "def", "hostBuildDiffers": false}));
    assert!(!compact(&[lane("a"), current.clone()]).contains("WARN"));
    let old = with(lane("old"), json!({"hostBuild": "abc", "hostBuildDiffers": true}));
    let out = compact(&[current, old.clone()]);
    assert!(out.lines().next().unwrap().ends_with("WARN"), "{out}");
    assert!(out.lines().any(|l| l.starts_with("old") && l.ends_with("other build")), "{out}");
    assert!(out.lines().any(|l| l.starts_with("new") && !l.contains("other build")), "{out}");
    let wide = render(&[old], Some(&[]), View { all: false, wide: true }, false, NOW);
    assert!(wide.contains("other build: abc"), "{wide}");
}

#[test]
fn wide_prints_every_column() {
    let out = render(&[lane("a")], Some(&[]), View { all: false, wide: true }, false, NOW);
    let header = "NAME  AGENT   STATUS   TURNS  AGE  STUCK  LAUNCHER  CAP  CTX  CMP  SUBS  TOK24H  $24H  LAST";
    assert_eq!(out.lines().next(), Some(header), "{out}");
    assert!(out.lines().nth(1).unwrap().ends_with("a long brief"), "{out}");
}

#[test]
fn an_empty_daemon_and_an_all_hidden_list_say_so() {
    assert!(compact(&[]).starts_with("no sessions (create one:"));
    let closed = with(lane("old"), json!({"status": "closed", "state": "closed"}));
    let out = compact(&[closed]);
    assert!(out.starts_with("no live named sessions\n"), "{out}");
    assert!(out.ends_with("1 more hidden (1 closed): acpmux ls --all\n"), "{out}");
}

#[test]
fn a_filter_that_matches_nothing_still_names_the_down_peers() {
    // `acpmux ls --host a fleet host` with a fleet host down and no rows cached from it.
    let peers = [json!({"name": "air-blue", "state": "offline"})];
    let out = render(&[], Some(&peers), View::default(), true, NOW);
    assert!(out.starts_with("no sessions match these filters\n"), "{out}");
    assert!(out.contains("DOWN air-blue: not answering;"), "{out}");
}

#[test]
fn every_view_keeps_the_daemons_order() {
    let closed = with(lane("old"), json!({"status": "closed", "state": "closed"}));
    let rows = [lane("newest"), closed, lane("oldest")];
    let order = |out: &str| -> Vec<String> {
        out.lines().skip(1).map(|l| l.split_whitespace().next().unwrap().to_owned()).collect()
    };
    let all = render(&rows, Some(&[]), View { all: true, wide: false }, false, NOW);
    assert_eq!(order(&all), ["newest", "old", "oldest"], "{all}");
    let filtered = render(&rows, Some(&[]), View::default(), true, NOW);
    assert_eq!(order(&filtered), ["newest", "old", "oldest"], "{filtered}");
}

#[test]
fn wide_usage_cells_say_unknown_as_a_question_mark() {
    let row = json!({"usageStats": {"launcher": "claude-sr2", "autocompact": "none",
        "autocompactCap": null, "contextTokens": 312_400, "compactions24h": 3,
        "subagentsLive": 4, "subagents24h": 90, "tokens24h": 1_234_567_890u64,
        "costUsd24h": 1234.5}});
    assert_eq!(usage(&row), ["claude-sr2", "none", "312k", "3", "4/90", "1234.6M", "$1234"]);
    let capped = json!({"usageStats": {"autocompact": "capped", "autocompactCap": 200_000,
        "contextTokens": 0, "compactions24h": 0, "subagentsLive": 0, "subagents24h": 0,
        "tokens24h": 0, "costUsd24h": null, "launcher": "claude"}});
    assert_eq!(usage(&capped), ["claude", "200k", "0", "0", "0/0", "0", "?"]);
    // Read but not known (a cut first read, an adopted chat's flags): `?`, never 0.
    let unread = json!({"usageStats": {"autocompact": "unknown", "autocompactCap": null,
        "contextTokens": 9_000, "compactions24h": null, "subagentsLive": null,
        "subagents24h": null, "tokens24h": null, "costUsd24h": null, "launcher": null}});
    assert_eq!(usage(&unread), ["?", "?", "9k", "?", "?/?", "?", "?"]);
    // A cap is known to be set but not its value: what is known, the rest `?`.
    let set = json!({"usageStats": {"autocompact": "capped", "autocompactCap": null}});
    assert_eq!(usage(&set)[1], "capped");
    assert_eq!(usage(&json!({})), ["?", "?", "?", "?", "?/?", "?", "?"]);
    // The wide table puts them before LAST; the compact one has none.
    let out =
        render(&[with(lane("a"), row)], Some(&[]), View { all: false, wide: true }, false, NOW);
    assert!(out.lines().nth(1).unwrap().contains("claude-sr2  none  312k"), "{out}");
    assert!(!compact(&[lane("a")]).contains("LAUNCHER"));
}

#[test]
fn a_short_or_empty_row_pads_without_panicking() {
    let s = |cells: &[&str]| cells.iter().map(|c| (*c).to_owned()).collect::<Vec<_>>();
    assert_eq!(table(vec![]), "");
    assert_eq!(
        table(vec![s(&["NAME", "STATUS", "AGE"]), s(&["a"]), s(&[])]),
        "NAME  STATUS  AGE\na\n\n"
    );
    // A row longer than the header: its extra cells are padded to no width.
    assert_eq!(table(vec![s(&["A", "B"]), s(&["x", "y", "z"])]), "A  B\nx  yz\n");
}

#[test]
fn a_lane_keeps_its_row_once_its_chat_is_titled() {
    // A lane started under a name gets a generated title after its first prompt (`titles.rs`);
    // ls lists it by its name, as before, also one named like the daemon's `HARNESS-N` default.
    for name in ["p0m-as-p2", "codex-2"] {
        for source in ["launched", "prompt", "asked", "generated", "harness"] {
            let row = with(
                lane(name),
                json!({"harness": "codex", "nameGiven": true, "titleSource": source,
                       "title": "Fix the rail"}),
            );
            let out = compact(&[row]);
            let listed = out.lines().nth(1).is_some_and(|l| l.starts_with(&format!("{name} ")));
            assert!(listed, "{name} {source}: {out}");
            assert!(!out.contains("hidden"), "{name} {source}: {out}");
        }
    }
    // The daemon's own name stays hidden once the chat is titled.
    let unnamed = with(lane("codex-2"), json!({"harness": "codex", "titleSource": "generated"}));
    assert!(compact(&[unnamed]).contains("1 unnamed"));
}

#[test]
fn a_down_peer_the_fleet_registry_pauses_reads_paused_not_unknown() {
    // 2026-11-04: 69 sessions on idle-stopped and on-demand GCP lane VMs read unknown.
    let reg = json!({"machines": {
        "gcp-codex-lane-12": {"status": "idle-stopped (2026-11-03: its last whole lane-VM sweep ...)"},
        "gcp-agent-lane-3": {"on_demand": true, "aliases": ["agent-lane-3"]},
        "fs-lane-1": {"retired": true},
        "gcp-agent-lane-2": {"status": "up"},
    }});
    let pauses = pauses_of(&reg);
    assert_eq!(pauses.get("gcp-codex-lane-12").map(String::as_str), Some("idle-stopped"));
    assert_eq!(pauses.get("agent-lane-3").map(String::as_str), Some("on demand"));
    assert_eq!(pauses.get("fs-lane-1").map(String::as_str), Some("retired"));
    assert!(!pauses.contains_key("gcp-agent-lane-2"), "{pauses:?}");
    let down = |peer: &str| {
        with(
            lane(&format!("{peer}/l")),
            json!({"peer": peer, "peerState": "reconnecting", "stale": true}),
        )
    };
    let peers = [
        json!({"name": "gcp-codex-lane-12", "state": "reconnecting", "downSince": NOW - 60_000}),
        json!({"name": "gcp-agent-lane-2", "state": "offline", "downSince": null}),
    ];
    let rows = [down("gcp-codex-lane-12"), down("gcp-agent-lane-2")];
    let out = render_paused(&rows, Some(&peers), View::default(), false, NOW, &pauses);
    let line = |p: &str| out.lines().find(|l| l.starts_with(&format!("{p}/l"))).unwrap().to_owned();
    assert!(line("gcp-codex-lane-12").contains(" waiting "), "{out}");
    assert!(line("gcp-codex-lane-12").ends_with("gcp-codex-lane-12 idle-stopped"), "{out}");
    // A peer the registry means to be up waits on it, never unknown.
    assert!(line("gcp-agent-lane-2").contains(" waiting "), "{out}");
    assert!(line("gcp-agent-lane-2").ends_with("gcp-agent-lane-2 answering"), "{out}");
    assert!(
        out.contains(
            "PAUSED gcp-codex-lane-12: idle-stopped in the fleet registry for 1m; \
             its sessions are last known and wait on it"
        ),
        "{out}"
    );
    assert!(out.contains("DOWN gcp-agent-lane-2: not answering;"), "{out}");
    // Without the registry (render), every down peer is DOWN.
    assert!(!render(&rows, Some(&peers), View::default(), false, NOW).contains("PAUSED"));
}

/// A registered desktop chat its daemon cannot reach says why in STUCK (`bridge.unreachable`,
/// `hub/bridge.rs`): the short state before the command that ends it.
#[test]
fn an_unreachable_registered_chat_says_why_in_stuck() {
    let why = "registration stale: Claude Code restarted (now process 42); run `acpmux register d` in that chat";
    let row = with(lane("d"), json!({"tags": {"bridge.unreachable": why}}));
    assert_eq!(stuck(&row, NOW, &BTreeMap::new()), "registration stale");
    assert_eq!(stuck(&lane("d"), NOW, &BTreeMap::new()), "");
}

#[test]
fn spoken_handles_show_alongside_the_task_host_and_harness() {
    let row =
        with(lane("hb/ci-fleet"), json!({"handle": "Mango", "sessionId": "one", "peer": "hb"}));
    let output = compact(&[row]);
    let columns: Vec<_> = output.lines().nth(1).unwrap().split_whitespace().collect();
    assert_eq!(&columns[..5], &["Mango", "·", "ci-fleet", "hb", "claude"], "{output}");
}

/// Leo, 2026-11-21: "ruby dot startup-speedups" -- the alias is the name `cmux agent ls` shows.
#[test]
fn an_alias_is_the_name_ls_shows() {
    let tagged = |alias: &str| {
        with(
            lane("hb/startup-speedups"),
            json!({"handle": "Mango", "sessionId": "one", "peer": "hb", "tags": {"session.alias": alias}}),
        )
    };
    let first = |row| compact(&[row]).lines().nth(1).unwrap().to_owned();
    // an alias that says the task stands alone
    assert!(first(tagged("Ruby dot startup-speedups")).starts_with("Ruby dot startup-speedups "));
    // the broker's `+` spelling reads with spaces
    assert!(first(tagged("Ruby+dot+startup-speedups")).starts_with("Ruby dot startup-speedups "));
    // a bare call name keeps the task beside it
    assert!(
        first(tagged("Mochi")).starts_with("Mochi · startup-speedups "),
        "{}",
        first(tagged("Mochi"))
    );
}

#[test]
fn archived_chats_leave_the_default_list_and_are_counted() {
    let rows = vec![
        lane("live"),
        with(lane("shelved"), json!({"tags": {"archived": "true", "archivedBy": "lifecycle"}})),
    ];
    let out = compact(&rows);
    assert!(!out.lines().any(|l| l.starts_with("shelved")), "{out}");
    assert!(out.contains("1 more hidden (1 archived)"), "{out}");
    let all = render(&rows, Some(&[]), View { all: true, wide: false }, false, NOW);
    assert!(all.lines().any(|l| l.starts_with("shelved")), "{all}");
}

/// Leo: "chiefs need to be aliased/aliasable and messageable and visible to all other agent
/// sessions". A session that names its answering session (`session.reply_to`, `reply_to.rs`) shows
/// it beside its own name, so a reader of `ls` sees who answers for a short-lived turn session.
#[test]
fn a_session_that_names_its_answerer_shows_it() {
    let tagged =
        with(lane("optchat-6b68ac4a-1128"), json!({"tags": {"session.reply_to": "chief"}}));
    let line = compact(&[tagged]).lines().nth(1).unwrap().to_owned();
    assert!(line.starts_with("optchat-6b68ac4a-1128 → chief "), "{line}");
    let plain = compact(&[lane("optchat-6b68ac4a-1128")]).lines().nth(1).unwrap().to_owned();
    assert!(!plain.contains('→'), "{plain}");
}
