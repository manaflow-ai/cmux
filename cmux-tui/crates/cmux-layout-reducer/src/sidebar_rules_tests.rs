//! Parity with the Swift tests of the rules in `sidebar_rules` (`GroupJoinHoldTests`,
//! `SidebarInsertMotionTests`, `SidebarNeedsYouTests`, `SidebarSeedTests`).

use super::*;

fn ws(id: &str) -> JoinNode {
    JoinNode::Workspace { id: id.to_owned() }
}

fn group(members: &[&str]) -> JoinNode {
    JoinNode::Group { members: members.iter().map(|id| (*id).to_owned()).collect() }
}

/// A pass as the sidebar runs it: the hidden ids and the joins it sends (claimed, as `takeDue`).
fn pass(held: &mut Held, nodes: &[JoinNode], catching_up: bool) -> (Vec<String>, Vec<String>) {
    let (hidden, due) = join_pass(held, nodes, catching_up);
    let sent = due.into_iter().filter(|due| join_claim(held, &due.id)).map(|due| due.id).collect();
    (hidden, sent)
}

fn hold(held: &mut Held, id: &str, group: &str) {
    held.insert(id.to_owned(), JoinEntry { group: group.to_owned(), joined: false });
}

#[test]
fn a_grouped_create_lists_once_in_its_group() {
    let mut held = Held::new();
    hold(&mut held, "n", "lanes");
    let created = [ws("a"), ws("n"), group(&["b"])];
    let (hidden, sent) = pass(&mut held, &created, false);
    assert_eq!(sent, ["n"], "the first pass that lists it sends its join");
    assert_eq!(hidden, ["n"], "and leaves it out");
    let (hidden, sent) = pass(&mut held, &created, true);
    assert!(sent.is_empty(), "the join goes out once");
    assert_eq!(hidden, ["n"], "catching up: still out");
    let joined = [ws("a"), group(&["b", "n"])];
    let (hidden, sent) = pass(&mut held, &joined, false);
    assert!(hidden.is_empty() && sent.is_empty());
    assert!(held.is_empty(), "listed in a group: released");
}

#[test]
fn a_refused_join_shows_where_it_lists() {
    let mut held = Held::new();
    hold(&mut held, "n", "lanes");
    let created = [ws("n")];
    pass(&mut held, &created, false);
    let (hidden, sent) = pass(&mut held, &created, false);
    assert!(
        hidden.is_empty() && sent.is_empty(),
        "caught up and still loose: the move did not take"
    );
    assert!(held.is_empty());
}

#[test]
fn a_placed_create_sends_no_second_join() {
    let mut held = Held::new();
    hold(&mut held, "n", "lanes");
    assert!(join_claim(&mut held, "n"), "the create's placement claims first");
    let (hidden, sent) = pass(&mut held, &[ws("n")], true);
    assert_eq!(hidden, ["n"]);
    assert!(sent.is_empty());
    assert!(join_claim(&mut Held::new(), "x"), "one not held joins as before");
}

#[test]
fn an_empty_hold_passes_nothing() {
    let mut held = Held::new();
    let (hidden, due) = join_pass(&mut held, &[ws("a"), JoinNode::Item], false);
    assert!(hidden.is_empty() && due.is_empty());
}

fn rect(x: f64, y: f64, width: f64, height: f64) -> Rect {
    Rect { x, y, width, height }
}

#[test]
fn insert_motion_travel() {
    assert_eq!(travel(InsertMotion::Nudge, 6.0), Some(6.0));
    assert_eq!(travel(InsertMotion::Nudge, -3.0), Some(0.0));
    assert_eq!(travel(InsertMotion::Snap, 6.0), Some(0.0));
    assert_eq!(travel(InsertMotion::Quick, 6.0), None);
    assert_eq!(travel(InsertMotion::Spring, 6.0), None);
    assert_eq!(travel_within(travel(InsertMotion::Nudge, 40.0), 28.0), Some(28.0));
    assert_eq!(travel_within(travel(InsertMotion::Nudge, 6.0), 28.0), Some(6.0));
    assert_eq!(travel_within(None, 28.0), None);
    assert_eq!(travel_within(Some(6.0), -1.0), Some(0.0));
}

#[test]
fn the_shortest_run_bounds_the_travel() {
    let rows = [
        RunRow { top: 8.0, bottom: Some(36.0) },
        RunRow { top: 8.0, bottom: Some(58.0) },
        RunRow { top: 100.0, bottom: Some(128.0) },
        RunRow { top: 200.0, bottom: None },
    ];
    assert_eq!(shortest_run(&rows), Some(28.0));
    assert_eq!(shortest_run(&[]), None, "no runs: infinite");
}

#[test]
fn a_nudge_opens_the_run_to_its_height_less_the_nudge() {
    let new_row = rect(8.0, 8.0, 220.0, 28.0);
    let opening = rect(8.0, 8.0, 220.0, 0.0);
    assert_eq!(open_frame(InsertMotion::Nudge, opening, new_row, 6.0), rect(8.0, 8.0, 220.0, 22.0));
    assert_eq!(open_frame(InsertMotion::Snap, opening, new_row, 6.0), new_row);
    assert_eq!(open_frame(InsertMotion::Quick, opening, new_row, 6.0), opening);
    assert_eq!(open_frame(InsertMotion::Spring, opening, new_row, 6.0), opening);
    // A second row of the run opens from the run's top.
    let second = rect(8.0, 36.0, 220.0, 28.0);
    assert_eq!(open_frame(InsertMotion::Nudge, opening, second, 6.0), rect(8.0, 30.0, 220.0, 28.0));
}

#[test]
fn a_row_unfolding_under_a_header_keeps_its_start() {
    let whole = rect(8.0, 40.0, 220.0, 28.0);
    let target = rect(8.0, 60.0, 220.0, 28.0);
    assert_eq!(open_frame(InsertMotion::Nudge, whole, target, 6.0), whole);
    let below = rect(8.0, 80.0, 220.0, 0.0);
    assert_eq!(
        open_frame(InsertMotion::Nudge, below, target, 6.0),
        below,
        "an opening below its slot is kept"
    );
}

#[test]
fn labels_hold_only_what_heals_on_its_own() {
    assert!(is_on_its_way("connecting") && is_on_its_way("reconnecting"));
    assert!(!is_on_its_way("unreachable"));
    for status in ["connecting", "reconnecting", "unreachable", "offline"] {
        assert!(heals_on_its_own(status, false), "{status}");
    }
    assert!(heals_on_its_own("resuming", true));
    assert!(!heals_on_its_own("resuming", false));
    assert!(!heals_on_its_own("connected", true));
    assert!(!heals_on_its_own("signInRequired", true));
    let statuses =
        [None, Some("connected".into()), Some("reconnecting".into()), Some("offline".into())];
    assert_eq!(
        label_plan(&statuses, false),
        [
            LabelVerdict::Keep,
            LabelVerdict::Reset,
            LabelVerdict::Hold,
            LabelVerdict::HoldUnlessAllowed
        ]
    );
}

fn local(id: &str, empty: bool) -> SeedSection {
    SeedSection {
        id: id.to_owned(),
        machine: Some(SeedMachine {
            id: "local".into(),
            local: true,
            status: "connected".into(),
            needs_attention: false,
        }),
        has_workspaces: !empty,
    }
}

fn remote(id: &str, status: &str, empty: bool) -> SeedSection {
    SeedSection {
        id: id.to_owned(),
        machine: Some(SeedMachine {
            id: id.to_owned(),
            local: false,
            status: status.to_owned(),
            needs_attention: false,
        }),
        has_workspaces: !empty,
    }
}

fn pinned(empty: bool) -> SeedSection {
    SeedSection { id: "pinned".into(), machine: None, has_workspaces: !empty }
}

fn saved(ids: &[&str]) -> SeedState {
    SeedState { saved: ids.iter().map(|id| (*id).to_owned()).collect(), ..SeedState::default() }
}

fn none() -> BTreeSet<String> {
    BTreeSet::new()
}

#[test]
fn a_launch_fills_empty_loading_sections_from_saved_rows() {
    let plan =
        seed_merge(saved(&["pinned", "local"]), &[local("local", true)], true, &none(), &none());
    assert_eq!(plan.steps, [SeedStep { reset_grace: false, fill: Fill::Saved }]);
    assert_eq!(
        plan.order,
        [SeedEntry::Saved("pinned".into()), SeedEntry::Live(0)],
        "unlisted saved keeps its place"
    );
    assert!(!plan.settle_now && !plan.keep_listed);
}

#[test]
fn live_rows_replace_saved_rows_for_good() {
    let plan = seed_merge(saved(&["local"]), &[local("local", false)], false, &none(), &none());
    assert!(plan.settle_now && plan.keep_listed && plan.state.settled);
    assert_eq!(plan.steps, [SeedStep { reset_grace: true, fill: Fill::Live }]);
    assert!(plan.state.saved.is_empty(), "spent: never back");
    let plan = seed_merge(plan.state, &[local("local", true)], false, &none(), &none());
    assert_eq!(plan.steps[0].fill, Fill::Live);
    assert!(!plan.settle_now);
}

#[test]
fn another_machine_gets_placeholders_only_at_launch() {
    let plan = seed_merge(
        SeedState::default(),
        &[remote("m", "connecting", true)],
        true,
        &none(),
        &none(),
    );
    assert_eq!(plan.steps[0], SeedStep { reset_grace: false, fill: Fill::PlaceholdersIfAllowed });
    let plan = seed_merge(plan.state, &[remote("m", "connecting", true)], false, &none(), &none());
    assert_eq!(plan.steps[0].fill, Fill::Live, "settled: a reconnect shows no bars");
    let plan = seed_merge(SeedState::default(), &[local("local", true)], true, &none(), &none());
    assert_eq!(plan.steps[0].fill, Fill::Live, "this Mac never shows bars");
}

#[test]
fn a_relaunch_shows_no_placeholder_bars() {
    // Saved with rows: a machine section saved with nothing stays as saved until its live rows come.
    let plan = seed_merge(
        saved(&["local"]),
        &[local("local", true), remote("m", "connecting", true)],
        true,
        &none(),
        &none(),
    );
    assert_eq!(plan.steps[1], SeedStep { reset_grace: false, fill: Fill::Live });
    let plan = seed_merge(plan.state, &[remote("m", "connecting", true)], true, &none(), &none());
    assert_eq!(plan.steps[0].fill, Fill::Live, "still none on a later merge of the same launch");
}

#[test]
fn an_unlisted_saved_section_keeps_its_band_when_the_one_above_goes_live() {
    // Saved: machine m, then pinned, then this Mac. m connects first; pinned is not listed yet.
    let state = saved(&["m", "pinned", "local"]);
    let plan = seed_merge(
        state,
        &[remote("m", "connected", false), local("local", true)],
        true,
        &none(),
        &none(),
    );
    assert_eq!(plan.state.saved, ["pinned", "local"], "m spent its saved rows");
    assert_eq!(
        plan.order,
        [SeedEntry::Live(0), SeedEntry::Saved("pinned".into()), SeedEntry::Live(1)],
        "pinned stays below m, not at its spent index 0"
    );
    let plan = seed_merge(plan.state, &[local("local", true)], true, &none(), &none());
    assert_eq!(
        plan.order,
        [SeedEntry::Saved("pinned".into()), SeedEntry::Live(0)],
        "m gone from the live list: pinned still above this Mac"
    );
}

#[test]
fn a_failed_machine_ends_its_placeholders() {
    let failed = BTreeSet::from(["m".to_owned()]);
    let plan = seed_merge(
        SeedState::default(),
        &[remote("m", "connecting", true)],
        true,
        &failed,
        &none(),
    );
    assert_eq!(plan.steps[0], SeedStep { reset_grace: true, fill: Fill::Live });
    assert!(plan.state.suppressed.contains("m"));
    let plan = seed_merge(plan.state, &[remote("m", "connecting", true)], true, &none(), &none());
    assert_eq!(
        plan.steps[0].fill,
        Fill::Live,
        "a later connecting callback does not re-arm the bars"
    );
    let mut attention = remote("n", "connecting", true);
    attention.machine.as_mut().unwrap().needs_attention = true;
    let plan = seed_merge(SeedState::default(), &[attention], true, &none(), &none());
    assert_eq!(plan.steps[0], SeedStep { reset_grace: true, fill: Fill::Live });
}

#[test]
fn an_unloaded_machine_keeps_its_saved_rows_past_the_launch() {
    let unloaded = BTreeSet::from(["m".to_owned()]);
    let plan =
        seed_merge(saved(&["m"]), &[remote("m", "connected", true)], false, &none(), &unloaded);
    assert_eq!(plan.steps[0], SeedStep { reset_grace: false, fill: Fill::Saved });
    let plan = seed_merge(plan.state, &[remote("m", "connected", true)], false, &none(), &none());
    assert_eq!(plan.steps[0].fill, Fill::Live);
    assert!(plan.state.saved.is_empty());
}

#[test]
fn after_the_launch_unlisted_saved_sections_go() {
    let plan = seed_merge(
        saved(&["pinned", "m"]),
        &[remote("m", "connecting", true)],
        false,
        &none(),
        &none(),
    );
    assert_eq!(plan.state.saved, ["m"]);
    assert_eq!(plan.order, [SeedEntry::Live(0)]);
    assert_eq!(plan.steps[0].fill, Fill::Saved, "still connecting: its saved rows stay");
    assert!(seed_is_loading(&pinned(true), true) && !seed_is_loading(&pinned(true), false));
}

#[test]
fn a_launch_reveals_once_real_rows_show() {
    assert!(seed_ready(false, true, false));
    assert!(seed_ready(true, false, false), "nothing saved: what is drawn is what was saved");
    assert!(!seed_ready(true, true, false));
    assert!(seed_ready(true, true, true));
}

fn row(id: &str, state: AgentState) -> TrayRow {
    TrayRow { id: id.to_owned(), state, placeholder: false }
}

fn map(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
    pairs.iter().map(|(a, b)| ((*a).to_owned(), (*b).to_owned())).collect()
}

#[test]
fn the_tray_lists_only_what_is_blocked_on_you() {
    let rows = [
        row("top", AgentState::Running),
        row("mid", AgentState::Idle),
        row("ask", AgentState::Blocked),
        row("done", AgentState::FinishedUnread),
        row("bad", AgentState::Failed),
        row("done2", AgentState::FinishedUnread),
        row("ask", AgentState::Blocked),
        TrayRow { id: "placeholder:m:0".into(), state: AgentState::Blocked, placeholder: true },
    ];
    let titles = map(&[("top", "Release week"), ("mid", "Settings pass"), ("ask", "Ask")]);
    let parents = map(&[("ask", "mid"), ("mid", "top"), ("top", "ask")]);
    let tray = needs_you(&rows, &titles, &parents);
    assert_eq!(
        tray.items,
        [
            TrayItem {
                row: 2,
                reason: Reason::Waiting,
                path: vec!["Release week".into(), "Settings pass".into()]
            },
            TrayItem { row: 4, reason: Reason::Failed, path: vec![] },
        ],
        "deduped, placeholders skipped, the path stops at a cycle"
    );
    assert_eq!(tray.unread, 2);
    assert_eq!(tray.first_unread, Some(3));
}

fn side(unread: bool, state: AgentState, title: &str, kind: Option<&str>) -> PatchSide {
    PatchSide { unread, state, title: title.to_owned(), kind: kind.map(str::to_owned) }
}

#[test]
fn the_tray_refreshes_only_for_changes_it_shows() {
    let change = |before, after| Patch { before, after };
    assert!(!needs_you_refresh(&[]));
    assert!(needs_you_refresh(&[change(
        side(false, AgentState::Running, "a", None),
        side(true, AgentState::Running, "a", None)
    )]));
    assert!(!needs_you_refresh(&[change(
        side(false, AgentState::Running, "a", None),
        side(false, AgentState::Idle, "a", None)
    )]));
    assert!(needs_you_refresh(&[change(
        side(false, AgentState::Running, "a", None),
        side(false, AgentState::Blocked, "a", None)
    )]));
    assert!(
        needs_you_refresh(&[change(
            side(false, AgentState::Idle, "a", None),
            side(false, AgentState::Idle, "b", None)
        )]),
        "an idle ancestor's title is in a child's path"
    );
    assert!(needs_you_refresh(&[change(
        side(false, AgentState::Blocked, "a", Some("permission")),
        side(false, AgentState::Blocked, "a", Some("question"))
    )]));
    assert!(!needs_you_refresh(&[change(
        side(false, AgentState::Blocked, "a", Some("permission")),
        side(false, AgentState::Blocked, "a", Some("permission"))
    )]));
}

#[test]
fn a_later_click_is_never_settled_by_an_earlier_one() {
    let mut folds = Folds::default();
    let first = folds.fold("g", true, false);
    assert!(folds.holds("g", true));
    let second = folds.fold("g", false, false);
    folds.settle("g", first);
    assert!(folds.holds("g", false), "the earlier settle leaves the later click");
    folds.settle("g", second);
    assert!(!folds.holds("g", false));
    assert!(!folds.drop_fold("g"));
}

#[test]
fn pending_folds_hold_over_the_live_rows() {
    let mut folds = Folds::default();
    folds.fold("click", true, false);
    folds.fold("doc", true, true);
    let shown = BTreeMap::from([("click".to_owned(), false), ("doc".to_owned(), false)]);
    assert_eq!(folds.apply(&shown), [("click".to_owned(), true), ("doc".to_owned(), true)]);
    let shown = BTreeMap::from([("click".to_owned(), true), ("doc".to_owned(), true)]);
    assert!(folds.apply(&shown).is_empty());
    assert!(folds.holds("click", true), "a click waits for its save");
    assert!(!folds.folds.contains_key("doc"), "a document fold leaves once shown");
    assert!(folds.apply(&BTreeMap::new()).is_empty(), "a group not listed is left alone");
}

#[test]
fn an_echo_never_replaces_a_held_click() {
    let mut folds = Folds::default();
    folds.fold("click", true, false);
    folds.fold("doc", false, true);
    let writes =
        folds.echo(&[("click".into(), false), ("doc".into(), false), ("other".into(), true)]);
    assert_eq!(
        writes,
        [
            FoldWrite { group: "doc".into(), collapsed: false, set_model: false, confirmed: true },
            FoldWrite { group: "other".into(), collapsed: true, set_model: true, confirmed: true },
        ]
    );
    assert!(folds.holds("click", true));
    assert!(!folds.folds.contains_key("doc"));
}

#[test]
fn the_json_channel_answers_each_rule() {
    let answer = |request: Value| respond(serde_json::from_value(request).expect("request"));
    let pass = answer(json!({
        "rule": "join_pass",
        "held": { "n": { "group": "lanes" } },
        "nodes": [{ "kind": "workspace", "id": "n" }, { "kind": "item" }],
    }));
    assert_eq!(pass["hidden"], json!(["n"]));
    assert_eq!(pass["due"], json!([{ "id": "n", "group": "lanes" }]));
    let travel = answer(json!({
        "rule": "insert_travel", "motion": "nudge", "nudge": 40.0,
        "runs": [{ "top": 8.0, "bottom": 36.0 }],
    }));
    assert_eq!(travel["travel"], json!(28.0));
    let open = answer(json!({ "rule": "insert_travel", "motion": "quick", "nudge": 6.0 }));
    assert_eq!(open["travel"], Value::Null);
    let seed = answer(json!({
        "rule": "seed_merge", "launching": true, "state": { "saved": ["pinned"] },
        "live": [{ "id": "m", "machine": { "id": "m", "status": "connecting" } }],
    }));
    assert_eq!(seed["order"], json!([{ "saved": "pinned" }, { "live": 0 }]));
    assert_eq!(
        seed["steps"],
        json!([{ "reset_grace": false, "fill": "live" }]),
        "a relaunch: no bars"
    );
    assert_eq!(seed["state"]["launch_order"], json!(["pinned"]));
    let fresh = answer(json!({
        "rule": "seed_merge", "launching": true,
        "live": [{ "id": "m", "machine": { "id": "m", "status": "connecting" } }],
    }));
    assert_eq!(
        fresh["steps"],
        json!([{ "reset_grace": false, "fill": "placeholders_if_allowed" }])
    );
    let fold = answer(json!({ "rule": "fold_add", "group": "g", "collapsed": true }));
    assert_eq!(fold["serial"], json!(1));
    let echo =
        answer(json!({ "rule": "fold_echo", "folds": fold["folds"], "last": [["g", false]] }));
    assert_eq!(echo["writes"], json!([]));
    let verdicts = answer(
        json!({ "rule": "label_plan", "statuses": [null, "resuming"], "quiet_resume": true }),
    );
    assert_eq!(verdicts["verdicts"], json!(["keep", "hold_unless_allowed"]));
    let within = answer(json!({ "rule": "travel_within", "travel": 40.0, "run_height": 28.0 }));
    assert_eq!(within["travel"], json!(28.0));
    let unbounded = answer(json!({ "rule": "travel_within", "travel": 40.0 }));
    assert_eq!(unbounded["travel"], json!(40.0), "an infinite run bounds nothing");
    let none = answer(json!({ "rule": "shortest_run", "rows": [] }));
    assert_eq!(none["height"], Value::Null);
    let link = answer(json!({ "rule": "link_status", "status": "reconnecting" }));
    assert_eq!(link, json!({ "on_its_way": true, "heals": true }));
    let loading =
        answer(json!({ "rule": "seed_loading", "launching": true, "section": { "id": "pinned" } }));
    assert_eq!(loading["loading"], json!(true));
    let holds = answer(
        json!({ "rule": "fold_holds", "folds": fold["folds"], "group": "g", "collapsed": true }),
    );
    assert_eq!(holds["holds"], json!(true));
}

fn lead_row(kind: &str, id: &str, y: f64, height: f64) -> LeadRow {
    LeadRow { kind: kind.to_owned(), id: id.to_owned(), y, height }
}

/// The relaunch bench's list at the quit: Home's `sec_top` block on top, the workspace rows under it.
fn quit_rows() -> Vec<LeadRow> {
    vec![
        lead_row("block", "sec_top", 0.0, 32.0),
        lead_row("workspace", "a", 36.0, 28.0),
        lead_row("workspace", "b", 68.0, 28.0),
        lead_row("workspace", "c", 100.0, 28.0),
    ]
}

#[test]
fn seeded_first_layout_holds_sec_top() {
    // The relaunch bench (ab2-head-fix): `insert block("sec_top")` after the first layout, then every row 32 pt
    // lower (4 -> 36, 36 -> 68, ...). The seeded first layout draws sec_top's place and the rows where they end.
    let lead = lead_capture(&quit_rows()).expect("a list that starts with a block has a lead");
    assert_eq!(lead.blocks, vec![LeadBlock { id: "sec_top".into(), y: 0.0, height: 32.0 }]);
    assert_eq!(
        lead.rows_start, 36.0,
        "the first row starts where it ends, not at the list's top padding"
    );
    // Launching: the saved sidebar drew the document, which is not back yet.
    let first = lead_shown(Some(lead.clone()), true, false, false);
    assert!(!first.spent);
    let shown = first.shown.expect("the first layout holds the document's blocks");
    assert_eq!(shown.blocks[0].id, "sec_top");
    assert_eq!(shown.blocks[0].height, 32.0);
    // The document is back but its blocks are not in the list yet: still held (no frame without sec_top).
    assert_eq!(lead_shown(Some(lead.clone()), false, true, false).shown, Some(lead.clone()));
    // The blocks drew: they took the lead's place, which is spent.
    assert_eq!(
        lead_shown(Some(lead.clone()), false, true, true),
        LeadVerdict { shown: None, spent: true }
    );
    // The launch ended without the document: nothing to hold for.
    assert_eq!(
        lead_shown(Some(lead), false, false, false),
        LeadVerdict { shown: None, spent: true }
    );
}

#[test]
fn lead_capture_takes_only_the_blocks_above_the_first_row() {
    let mut rows =
        vec![lead_row("block", "sec_top", 0.0, 32.0), lead_row("block", "sec_pinned", 36.0, 40.0)];
    rows.extend(quit_rows().into_iter().skip(1).map(|mut r| {
        r.y += 44.0;
        r
    }));
    rows.push(lead_row("block", "sec_apps", 400.0, 60.0));
    let lead = lead_capture(&rows).unwrap();
    assert_eq!(
        lead.blocks.iter().map(|b| b.id.as_str()).collect::<Vec<_>>(),
        ["sec_top", "sec_pinned"]
    );
    assert_eq!(lead.rows_start, 80.0);
    // A list that starts with a row, an empty list, or a block with no height: no lead.
    assert_eq!(lead_capture(&quit_rows()[1..]), None);
    assert_eq!(lead_capture(&[]), None);
    assert_eq!(lead_capture(&[lead_row("block", "sec_top", 0.0, 0.0)]), None);
    assert_eq!(lead_capture(&[lead_row("block", "sec_top", 0.0, f64::NAN)]), None);
    // Blocks alone: the rows (none yet) start under the last one.
    assert_eq!(lead_capture(&[lead_row("block", "sec_top", 0.0, 32.0)]).unwrap().rows_start, 32.0);
}

#[test]
fn lead_rules_over_the_wire() {
    let answer = |request: Value| respond(serde_json::from_value(request).unwrap());
    let captured = answer(json!({ "rule": "lead_capture", "rows": [
        { "kind": "block", "id": "sec_top", "y": 0.0, "height": 32.0 },
        { "kind": "workspace", "id": "a", "y": 36.0, "height": 28.0 },
    ] }));
    assert_eq!(
        captured["lead"],
        json!({ "blocks": [{ "id": "sec_top", "y": 0.0, "height": 32.0 }], "rows_start": 36.0 })
    );
    let shown =
        answer(json!({ "rule": "lead_shown", "lead": captured["lead"], "awaits_document": true }));
    assert_eq!(shown["shown"], captured["lead"]);
    assert_eq!(shown["spent"], json!(false));
    let spent =
        answer(json!({ "rule": "lead_shown", "lead": captured["lead"], "has_blocks": true }));
    assert_eq!(spent, json!({ "shown": null, "spent": true }));
}
