//! Parity with the Swift tests of the rules moved here: `SidebarRowTitleTests`,
//! `SidebarStatusSimpleTests` and `SidebarRowCornerBadgeTests` (`settles`),
//! `ProfileBarStepTests`, `ProfileBarDotReorderTests` (`moveInsertion`),
//! `ProfileBarPlusPlacementTests` (the strip's "+"), `SidebarRowNoDoneTests` (`rowChip`) and
//! `SidebarWorkspaceSubtitleTests` (`nonRedundantDetail`), plus the row's line rules.

use super::badges::{BlockedKind, State, Unread};
use super::profile_bar::{Phase, Rect, StripRequest, Swipe};
use super::title::{Mode, Tab, TitleRequest};
use super::*;

fn tab(id: &str, title: &str, chat: bool) -> Tab {
    Tab { id: id.into(), title: title.into(), chat }
}

/// The "mixed" fixture: an agent chat, a terminal (focused) and a browser.
fn mixed(mode: Mode) -> TitleRequest {
    TitleRequest {
        mode,
        title: "Sidebar breadcrumb".into(),
        tabs: vec![
            tab("a", "Draft the row", true),
            tab("b", "zsh", false),
            tab("c", "Pull request", false),
        ],
        focused: Some("b".into()),
        inherits_single_chat: false,
    }
}

#[test]
fn every_mode_names_the_mixed_workspace() {
    assert_eq!(title::row_title(&mixed(Mode::Workspace)), "Sidebar breadcrumb");
    assert_eq!(title::row_title(&mixed(Mode::Breadcrumb)), "Sidebar breadcrumb › zsh");
    assert_eq!(title::row_title(&mixed(Mode::FocusedTab)), "zsh");
    assert_eq!(
        title::row_title(&mixed(Mode::AllTabs)),
        "Sidebar breadcrumb › zsh · Draft the row · Pull request"
    );
}

#[test]
fn a_tab_named_like_the_workspace_is_not_repeated() {
    let request = |mode| TitleRequest {
        mode,
        title: "Fix login".into(),
        tabs: vec![tab("a", "fix login ", true), tab("b", "zsh", false)],
        focused: Some("a".into()),
        inherits_single_chat: false,
    };
    assert_eq!(title::row_title(&request(Mode::Breadcrumb)), "Fix login");
    assert_eq!(title::row_title(&request(Mode::AllTabs)), "Fix login › zsh");
    let accented = TitleRequest { title: "Fíx Login".into(), ..request(Mode::Breadcrumb) };
    assert_eq!(title::row_title(&accented), "Fíx Login", "diacritics are ignored");
}

#[test]
fn spoken_titles_name_the_workspace_first() {
    let shown = title::row_title(&mixed(Mode::FocusedTab));
    assert_eq!(title::spoken_row_title("Sidebar breadcrumb", &shown), "Sidebar breadcrumb › zsh");
    assert!(!title::names_workspace("Project", "Project setup"));
    assert!(title::names_workspace("Project", "Project › zsh"));
    let reply = respond(Request::RowTitle(mixed(Mode::Breadcrumb)));
    assert_eq!(reply["spoken"], "Sidebar breadcrumb › zsh");
}

#[test]
fn blank_tabs_and_empty_titles() {
    let blank = TitleRequest {
        tabs: vec![tab("a", "  ", false)],
        focused: Some("a".into()),
        ..mixed(Mode::FocusedTab)
    };
    assert_eq!(title::row_title(&blank), "Sidebar breadcrumb");
    let empty = TitleRequest { title: String::new(), ..mixed(Mode::AllTabs) };
    assert_eq!(title::row_title(&empty), "");
}

#[test]
fn a_single_chat_lends_its_name() {
    let single = TitleRequest {
        tabs: vec![tab("a", " Draft the row ", true)],
        focused: Some("a".into()),
        inherits_single_chat: true,
        ..mixed(Mode::Workspace)
    };
    assert_eq!(title::row_title(&single), "Draft the row");
    let terminal = TitleRequest { tabs: vec![tab("a", "zsh", false)], ..single };
    assert_eq!(title::row_title(&terminal), "Sidebar breadcrumb");
}

const WORKING: State = State::Working { progress: None };
const WAITING: State = State::Waiting { kind: None };

fn waiting(kind: BlockedKind) -> State {
    State::Waiting { kind: Some(kind) }
}

#[test]
fn by_default_a_row_is_working_ready_or_needs_you() {
    let cases: Vec<(State, Unread, Vec<State>)> = vec![
        (State::Idle, Unread::None, vec![]),
        (WORKING, Unread::None, vec![WORKING]),
        (
            State::Working { progress: Some(0.4) },
            Unread::None,
            vec![State::Working { progress: Some(0.4) }],
        ),
        (State::Busy { progress: None }, Unread::None, vec![State::Busy { progress: None }]),
        (WAITING, Unread::None, vec![WAITING]),
        (waiting(BlockedKind::Question), Unread::None, vec![WAITING]),
        (waiting(BlockedKind::Permission), Unread::None, vec![WAITING]),
        (waiting(BlockedKind::Auth), Unread::None, vec![WAITING]),
        (waiting(BlockedKind::Question), Unread::Count { count: 2 }, vec![WAITING]),
        (State::Error, Unread::None, vec![State::Error]),
        (State::Error, Unread::Dot, vec![State::Error]),
        (WAITING, Unread::Dot, vec![WAITING]),
        (State::Success, Unread::None, vec![State::Success]),
        (State::Idle, Unread::Count { count: 3 }, vec![State::Success]),
        (WORKING, Unread::Dot, vec![State::Success]),
    ];
    for (activity, unread, simple) in cases {
        assert_eq!(
            badges::badges(unread, activity, false).items,
            simple,
            "{activity:?} {unread:?}"
        );
    }
}

#[test]
fn detailed_icons_keep_each_state_most_urgent_first() {
    let question = waiting(BlockedKind::Question);
    let b = badges::badges(Unread::Count { count: 2 }, question, true);
    assert_eq!(b.items, vec![question, State::Success, State::Success]);
    assert_eq!(b.unread_count, 2);
    assert_eq!(badges::badges(Unread::None, State::Error, true).items, vec![State::Error]);
    assert_eq!(badges::badges(Unread::None, WORKING, true).items, vec![WORKING]);
    assert_eq!(
        badges::badges(Unread::Count { count: 3 }, State::Error, true).items,
        vec![State::Error, State::Success, State::Success, State::Success]
    );
    assert_eq!(badges::badges(Unread::Count { count: -4 }, State::Idle, true).unread_count, 0);
}

#[test]
fn badges_cross_the_wire() {
    let request: Request = serde_json::from_value(json!({
        "op": "badges", "unread": "count", "count": 1,
        "activity": { "state": "waiting", "kind": "permission" }, "detailed": true,
    }))
    .unwrap();
    let reply = respond(request);
    assert_eq!(
        reply["items"],
        json!([{ "state": "waiting", "kind": "permission" }, { "state": "success" }])
    );
}

#[test]
fn done_glyphs_settle_only_when_work_finishes() {
    let busy = State::Busy { progress: None };
    assert!(badges::settles(&[WORKING], &[State::Success]));
    assert!(badges::settles(&[busy], &[State::Success]));
    assert!(!badges::settles(&[], &[State::Success]));
    assert!(!badges::settles(&[State::Success], &[State::Success]));
    assert!(!badges::settles(&[WORKING], &[State::Error]));
    assert!(!badges::settles(&[WORKING], &[]));
    assert!(!badges::settles(&[WORKING], &[WORKING, State::Success]));
}

#[test]
fn stepping_clamps_and_enters_from_the_ends() {
    use profile_bar::step;
    assert_eq!(step(None, 1, 3), Some(0));
    assert_eq!(step(None, -1, 3), Some(2));
    assert_eq!(step(None, 2, 3), Some(1));
    assert_eq!(step(None, 9, 3), Some(2));
    assert_eq!(step(None, -9, 3), Some(0));
    assert_eq!(step(Some(0), 1, 3), Some(1));
    assert_eq!(step(Some(0), -1, 3), None);
    assert_eq!(step(Some(2), 1, 3), None);
    assert_eq!(step(Some(0), 0, 3), None);
    assert_eq!(step(None, 1, 0), None);
}

#[test]
fn move_insertion_is_one_past_the_target_moving_right() {
    use profile_bar::move_insertion;
    assert_eq!(move_insertion(2, 0, 4, false), Some(0));
    assert_eq!(move_insertion(1, 3, 4, false), Some(4));
    assert_eq!(move_insertion(2, 1, 4, false), Some(1));
    assert_eq!(move_insertion(1, 2, 4, false), Some(3));
    assert_eq!(move_insertion(0, 0, 4, false), None);
    assert_eq!(move_insertion(0, 0, 4, true), Some(0));
    assert_eq!(move_insertion(3, 4, 4, false), None);
    assert_eq!(move_insertion(0, -1, 4, false), None);
}

#[test]
fn drops_pass_a_dot_at_its_center_and_land_where_they_end() {
    use profile_bar::{drop_position, final_index};
    let centers = [10.0, 30.0, 50.0];
    assert_eq!(drop_position(2, 10.0, &centers), 0, "the first center puts a space first");
    assert_eq!(drop_position(0, 50.0, &centers), 2);
    assert_eq!(drop_position(1, 31.0, &centers), 1);
    assert_eq!(drop_position(5, 0.0, &centers), 5);
    assert_eq!(final_index(0, 3, 3), Some(2));
    assert_eq!(final_index(2, 1, 3), Some(1));
    assert_eq!(final_index(1, 2, 3), None);
}

fn strip_request(count: usize, active: Option<usize>, width: f64) -> StripRequest {
    StripRequest {
        count,
        active,
        width,
        center: width / 2.0,
        min_leading: 0.0,
        slot: 24.0,
        plus: 24.0,
        full_minimum: 16.0,
        compact_minimum: 6.0,
        plus_rides_content: false,
    }
}

#[test]
fn the_plus_sits_right_after_the_last_dot_inside_the_bar() {
    for count in 1..=6 {
        let strip = profile_bar::strip(&strip_request(count, Some(0), 240.0));
        let last = strip.slots.last().unwrap();
        assert!((strip.plus.x - (last.x + last.width)).abs() <= 0.5, "{count}: {strip:?}");
        assert!(strip.plus.x + strip.plus.width <= 240.5);
        assert!(!strip.compact && !strip.scrolled);
    }
    let empty = profile_bar::strip(&strip_request(0, None, 240.0));
    assert!(empty.slots.is_empty() && (empty.plus.x - 216.0).abs() < 1e-9);
}

#[test]
fn a_full_strip_narrows_then_compacts_then_scrolls_keeping_the_active_dot() {
    let narrowed = profile_bar::strip(&strip_request(10, Some(3), 224.0));
    assert!(narrowed.slots.iter().all(|s| (s.width - 20.0).abs() < 1e-9), "{narrowed:?}");
    let compact = profile_bar::strip(&strip_request(20, Some(3), 224.0));
    assert!(compact.compact && !compact.scrolled);
    assert!((compact.slots[3].width - 24.0).abs() < 1e-9);
    for active in [0, 20, 39] {
        let strip = profile_bar::strip(&strip_request(40, Some(active), 224.0));
        assert!(strip.scrolled, "the fixture does not overflow");
        let slot = strip.slots[active];
        assert!(slot.x >= -0.5 && slot.x + slot.width <= strip.plus.x + 0.5, "{active}");
        assert!(strip.plus.x + strip.plus.width <= 224.5);
    }
    let riding = StripRequest { plus_rides_content: true, ..strip_request(40, Some(0), 224.0) };
    let strip = profile_bar::strip(&riding);
    let last = strip.slots[39];
    assert!((strip.plus.x - (last.x + last.width)).abs() <= 0.5, "the riding + follows the dots");
}

#[test]
fn the_hover_chip_is_square_and_centred() {
    let slot = Rect { x: 10.0, y: 0.0, width: 24.0, height: 30.0 };
    let chip = profile_bar::chip_rect(slot, 4.0);
    assert_eq!(chip, Rect { x: 14.0, y: 7.0, width: 16.0, height: 16.0 });
}

#[test]
fn a_swipe_fires_once_when_mostly_sideways() {
    let mut swipe = Swipe::default();
    assert_eq!(swipe.feed(30.0, 2.0, Phase::Began, 60.0), None);
    assert!(swipe.is_horizontal() && !swipe.is_vertical());
    assert_eq!(swipe.feed(35.0, 2.0, Phase::Changed, 60.0), Some(-1));
    assert_eq!(swipe.feed(100.0, 0.0, Phase::Changed, 60.0), None, "once per gesture");
    assert_eq!(swipe.feed(0.0, 0.0, Phase::Ended, 60.0), None);
    assert_eq!(swipe.feed(-70.0, 0.0, Phase::Changed, 60.0), None, "ended: inactive");
    assert_eq!(swipe.feed(-70.0, 10.0, Phase::Began, 60.0), Some(1));
    let mut vertical = Swipe::default();
    assert_eq!(vertical.feed(40.0, 70.0, Phase::Began, 60.0), None);
    assert!(vertical.is_vertical() && !vertical.is_horizontal());
}

/// A sideways swipe that starts a little diagonal pages the spaces (Lucas 2026-12-05: "a sensitivity issue with
/// horizontal scrolling"): under the old 2:1 rule over 4 points it was a vertical scroll for the whole gesture.
#[test]
fn a_diagonal_start_that_goes_mostly_sideways_is_horizontal() {
    let mut swipe = Swipe::default();
    swipe.feed(2.0, 2.0, Phase::Began, 60.0);
    assert!(!swipe.is_horizontal() && !swipe.is_vertical(), "undecided over the first points");
    swipe.feed(5.0, 2.0, Phase::Changed, 60.0);
    assert!(swipe.is_horizontal() && !swipe.is_vertical());
    let mut up = Swipe::default();
    up.feed(3.0, 7.0, Phase::Began, 60.0);
    assert!(up.is_vertical() && !up.is_horizontal());
}

#[test]
fn rows_carry_only_chips_that_ask_for_the_person() {
    for chip in ["needsYou", "failed", "lost", "ciFailing"] {
        assert_eq!(row::row_chip(Some(chip)).as_deref(), Some(chip));
    }
    for chip in ["done", "working", "idle"] {
        assert_eq!(row::row_chip(Some(chip)), None);
    }
    assert_eq!(row::row_chip(None), None);
}

#[test]
fn a_local_session_label_repeating_the_title_is_dropped() {
    use row::non_redundant_detail as detail;
    assert_eq!(detail(Some("local · demo-session"), "demo-session"), None);
    assert_eq!(
        detail(Some("build-mac · demo-session"), "demo-session").as_deref(),
        Some("build-mac · demo-session")
    );
    assert_eq!(
        detail(Some("local · ~/work/demo"), "demo-session").as_deref(),
        Some("local · ~/work/demo")
    );
    assert_eq!(detail(Some("local · Waiting"), "demo-session").as_deref(), Some("local · Waiting"));
    assert_eq!(detail(Some(""), "x"), None);
    assert!(row::same_title(" Café ", "cafe"));
    assert!(!row::same_title(" ", " "));
}

fn facts() -> row::Facts {
    row::Facts {
        title: "api".into(),
        directory: Some("~/api".into()),
        branch: Some("main".into()),
        status: Some("Running tests".into()),
        ..row::Facts::default()
    }
}

fn strings(list: &[&str]) -> Vec<String> {
    list.iter().map(|s| (*s).to_owned()).collect()
}

#[test]
fn the_second_line_joins_the_shown_elements_in_order() {
    let request = row::RowRequest {
        facts: facts(),
        shown: strings(&["branch", "directory"]),
        second_line: strings(&["branch", "process", "directory"]),
    };
    let r = row::row(&request);
    assert_eq!(r.detail.as_deref(), Some("main · ~/api"));
    assert!(r.badge_time && r.trailing_status.is_none() && r.status.is_none());
}

#[test]
fn a_one_line_status_moves_to_the_names_line() {
    let request = row::RowRequest {
        facts: facts(),
        shown: strings(&["agentStatus"]),
        second_line: strings(&["agentStatus"]),
    };
    let r = row::row(&request);
    assert_eq!((r.detail, r.trailing_status.as_deref()), (None, Some("Running tests")));
    let one = row::RowRequest {
        facts: row::Facts { entries: Some(strings(&["Lint ok"])), ..facts() },
        ..request.clone()
    };
    let r = row::row(&one);
    assert_eq!((r.trailing_status.as_deref(), r.status), (Some("Lint ok"), None));
    let two = row::RowRequest {
        facts: row::Facts { entries: Some(strings(&["Lint ok", "Tests ok"])), ..facts() },
        ..request
    };
    let r = row::row(&two);
    assert_eq!(r.trailing_status, None);
    assert_eq!(
        r.status,
        Some(row::StatusBlock { entries: true, log: false, progress_label: false })
    );
}

#[test]
fn work_and_loading_show_only_with_their_elements() {
    let busy = State::Busy { progress: None };
    assert_eq!(row::activity(busy, false, false), State::Idle);
    assert_eq!(row::activity(busy, false, true), busy);
    assert_eq!(row::activity(WORKING, false, true), State::Idle);
    assert_eq!(row::activity(WORKING, true, false), WORKING);
    assert_eq!(row::activity(State::Error, false, false), State::Error);
    let request = row::RowRequest {
        facts: row::Facts { agent_working: true, activity: Some(WORKING), ..facts() },
        shown: strings(&["working"]),
        second_line: strings(&["lastActivity"]),
    };
    let r = row::row(&request);
    assert!(r.shows_working && r.activity == WORKING && !r.badge_time);
}

#[test]
fn an_expanded_row_falls_back_through_its_facts() {
    let request = row::ExpandedRequest {
        facts: row::Facts {
            description: Some("\n  First line  \nsecond".into()),
            pull_request: Some("#12".into()),
            stage: Some("staging".into()),
            ..facts()
        },
        machine: Some("gpu-box".into()),
        shows_notification: true,
        shows_pull_request: true,
    };
    let e = row::expanded(&request);
    assert_eq!(e.detail.as_deref(), Some("First line"));
    assert_eq!(e.meta.as_deref(), Some("gpu-box · staging · #12"));
    let place = row::ExpandedRequest {
        facts: row::Facts { status: None, ..facts() },
        shows_pull_request: false,
        machine: None,
        ..request
    };
    assert_eq!(row::expanded(&place).detail.as_deref(), Some("~/api · main"));
}

#[test]
fn a_template_row_words_its_tokens() {
    let request = row::LayoutRequest {
        facts: row::Facts {
            tab_count: 3,
            entries: Some(strings(&["a", "b", "c", "d"])),
            ..facts()
        },
        lines: vec![
            strings(&["name", "branch"]),
            strings(&["agentStatus", "tabCount"]),
            strings(&["nope"]),
        ],
        entry_limit: 3,
        ..row::LayoutRequest::default()
    };
    let l = row::layout(&request);
    assert_eq!(l.title_parts.len(), 2);
    assert_eq!(l.title_parts[1].text.as_deref(), Some("main"));
    assert_eq!(l.detail.as_deref(), Some("a · b · c · 3"));
    assert_eq!(l.meta, None);
}
