//! A new agent tab, a new browser tab and a park of a few tabs must not read the presentation or
//! the terminal records of the whole session.
//!
//! A session of 15,000 workspaces was built through a headless daemon (2026-12-07): 75 workspaces
//! a second at 1,500 workspaces, 6.4 a second near 15,000. `create-workspace` itself was constant
//! (create_commit_cost.rs). The cost that grew was in the tabs put in each workspace:
//!
//! - `new-conversation-tab` and `new-frontend-browser-tab` wrote one or two rows and then read
//!   the whole presentation again (`Mux::reload_presentation`) with the registry lock held: every
//!   row of the workspace presentation, the frontend browsers, the conversation tabs, the tab
//!   groups, the screens, the kept tabs, the tab attention, the remote terminals and the app
//!   tabs. A person who opens a browser tab or an agent chat in a large session pays the same.
//! - `park-tabs` recorded its kept tabs and read the whole presentation the same way, and read
//!   the record of every terminal of the session (a parked terminal keeps its record) to find
//!   the few it was asked about.
//!
//! COUNT form (no clock): each request in a small session and in a large one. The whole reads of
//! the presentation and the terminal records returned by a read of all of them must be equal at
//! both sizes, and here they must be zero. After each request the cache must equal what a whole
//! read of the registry returns, so a row-wise update that leaves out a field fails here.
//!
//! The pair that runs by default is 60 and 826 workspaces (the sizes of create_commit_cost.rs).
//! The pair of the report, 1,500 and 15,000, runs by name:
//!
//! cargo test -p cmux-tui-core --lib -- new_tab_presentation_cost --ignored --nocapture

use super::workspace_close_cost::session;
use super::*;
use crate::mux::resource_content::without_crosscheck;
use crate::state::conversation_tabs::ConversationTabTarget;
use crate::state::conversation_tabs_store::ConversationTabRecord;
use crate::state::kept_tab_store::KeptTab;
use crate::walk_counters::walk_counts_for_test;
use crate::workspace_registry::{FrontendBrowserRecord, WorkspaceRegistry};

/// What one request read of the whole session, on this thread.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Read {
    /// Reads of every presentation row (`WorkspaceRegistry::presentation_snapshot`).
    presentation_reads: u64,
    /// Terminal records returned by reads of every terminal record (`load_terminal_rows`).
    terminal_rows: u64,
}

impl Read {
    fn now() -> Self {
        Self {
            presentation_reads: WorkspaceRegistry::presentation_reads_for_test(),
            terminal_rows: walk_counts_for_test().terminal_rows_read,
        }
    }

    fn of(request: impl FnOnce()) -> Self {
        let before = Self::now();
        request();
        let after = Self::now();
        Self {
            presentation_reads: after.presentation_reads - before.presentation_reads,
            terminal_rows: after.terminal_rows - before.terminal_rows,
        }
    }
}

/// The requests of this file in one session, in the order they ran.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Arms {
    conversation_tab: Read,
    agent_session_tab: Read,
    browser_tab: Read,
    kept_tabs: Read,
    park: Read,
}

/// The cache must be what a whole read returns now (the read is not counted for a request).
fn assert_cache_is_whole(mux: &Arc<Mux>, after: &str) {
    let whole = mux.workspace_registry.lock().unwrap().presentation_snapshot().unwrap();
    let cached = mux.presentation_snapshot();
    assert_eq!(
        cached.frontend_browsers, whole.frontend_browsers,
        "after {after}: the cached frontend browsers are not the registry's"
    );
    assert_eq!(
        cached.conversation_tabs, whole.conversation_tabs,
        "after {after}: the cached conversation tabs are not the registry's"
    );
    assert_eq!(
        cached.kept_tabs, whole.kept_tabs,
        "after {after}: the cached kept tabs are not the registry's"
    );
    assert!(*cached == whole, "after {after}: the cache is not what a whole read returns");
}

fn browser(page: usize) -> FrontendBrowserRecord {
    FrontendBrowserRecord {
        engine: "webkit".into(),
        url: format!("http://127.0.0.1:9/page/{page}"),
        title: Some(format!("Page {page}")),
        favicon_url: None,
        profile_id: None,
        owner: None,
    }
}

fn arms(workspaces: usize) -> Arms {
    let mux = without_crosscheck(|| session(workspaces));
    let (target, terminal_tab, terminal_tab_id) = mux.with_state(|state| {
        let workspace = state.workspaces.last().expect("the session has workspaces");
        // The tab of the last workspace's terminal, as `park-tabs` names it.
        let (surface, tab_id) = state
            .resource_indexes
            .content_ids
            .iter()
            .filter(|(_, content)| matches!(content, ContentPublicId::Terminal(_)))
            .filter_map(|(surface, _)| {
                let tab = state.resource_indexes.tab_ids.get(surface)?;
                Some((*surface, tab.to_string()))
            })
            .max_by_key(|(surface, _)| *surface)
            .expect("the session has a terminal tab");
        (workspace.id, surface, tab_id)
    });
    assert_cache_is_whole(&mux, "the session's build");

    let conversation_tab = Read::of(|| {
        without_crosscheck(|| {
            mux.new_conversation_tab(
                ConversationTabTarget::Workspace(target),
                ConversationTabRecord::Conversation {
                    conversation: "conv_cost_test".into(),
                    owner: "local".into(),
                },
                None,
                None,
            )
        })
        .unwrap_or_else(|error| panic!("new-conversation-tab failed: {error:?}"));
    });
    assert_cache_is_whole(&mux, "a new conversation tab");

    let agent_session_tab = Read::of(|| {
        without_crosscheck(|| {
            mux.new_conversation_tab(
                ConversationTabTarget::Workspace(target),
                ConversationTabRecord::AgentSession {
                    host: "install:cost-test".into(),
                    session: Some("session-cost-test".into()),
                    harness: Some("codex".into()),
                    host_name: None,
                },
                None,
                None,
            )
        })
        .unwrap_or_else(|error| panic!("new-conversation-tab (agent) failed: {error:?}"));
    });
    assert_cache_is_whole(&mux, "a new agent session tab");

    let browser_tab = Read::of(|| {
        without_crosscheck(|| {
            mux.new_frontend_browser_tab_in_workspace_as(
                &Actor::Daemon,
                target,
                browser(workspaces),
                Default::default(),
            )
        })
        .unwrap_or_else(|error| panic!("new-frontend-browser-tab failed: {error:?}"));
    });
    assert_cache_is_whole(&mux, "a new frontend browser tab");

    let kept_tabs = Read::of(|| {
        without_crosscheck(|| {
            mux.commit_kept_tabs(&[KeptTab {
                tab_id: terminal_tab_id.clone(),
                cwd: Some("/tmp/cost-test".into()),
                title: Some("kept".into()),
                on_show: true,
                last_command: None,
            }])
        })
        .unwrap_or_else(|error| panic!("the kept tab commit failed: {error:?}"));
    });
    assert!(
        mux.presentation_snapshot()
            .kept_tabs
            .get(&terminal_tab_id)
            .is_some_and(|kept| { kept.on_show && kept.cwd.as_deref() == Some("/tmp/cost-test") }),
        "the cache has the kept tab's record"
    );
    assert_cache_is_whole(&mux, "a kept tab commit");

    // The terminal of a seeded session has no process to end, so only the reads up to the
    // record of its tabs are this request's; what its end does is not asserted here.
    let park = Read::of(|| {
        let _ = without_crosscheck(|| mux.park_terminal_tabs(&[terminal_tab]));
    });

    // Recorded, not asserted (2026-12-07): two walks of `park-tabs` that still follow the
    // session. Its candidate scan visits every surface to find the terminals of the tabs it
    // was asked about, and each kept-tab write sweeps the kept-tab table for the rows of
    // closed tabs. The second number is the table's rows at that write; a session whose
    // terminals are parked holds one row for each.
    let before = walk_counts_for_test();
    let wanted = std::collections::HashSet::from([terminal_tab]);
    let candidates = mux.reclaim_candidates(Some(&wanted)).len();
    let after = walk_counts_for_test();
    eprintln!(
        "NEW-TAB-PRESENTATION-COST recorded at {workspaces} workspaces: park-tabs candidate \
         scan visited {} surfaces for 1 tab ({candidates} candidates); the kept-tab writes of \
         this session swept {} rows in all",
        after.park_scan_surfaces - before.park_scan_surfaces,
        after.kept_tab_sweep_rows,
    );

    Arms { conversation_tab, agent_session_tab, browser_tab, kept_tabs, park }
}

fn assert_constant(small: (usize, &Arms), large: (usize, &Arms)) {
    eprintln!("NEW-TAB-PRESENTATION-COST {} workspaces: {:?}", small.0, small.1);
    eprintln!("NEW-TAB-PRESENTATION-COST {} workspaces: {:?}", large.0, large.1);
    let none = Read { presentation_reads: 0, terminal_rows: 0 };
    let mut failures = Vec::new();
    for (size, arms) in [small, large] {
        for (name, read) in [
            ("new-conversation-tab", arms.conversation_tab),
            ("new-conversation-tab (agent session)", arms.agent_session_tab),
            ("new-frontend-browser-tab", arms.browser_tab),
            ("the kept tab commit of park-tabs", arms.kept_tabs),
        ] {
            if read != none {
                failures.push(format!("at {size} workspaces, {name} read {read:?}"));
            }
        }
        if arms.park.terminal_rows != 0 {
            failures.push(format!(
                "at {size} workspaces, park-tabs of one tab read {} terminal records",
                arms.park.terminal_rows
            ));
        }
    }
    assert!(
        failures.is_empty(),
        "a request for one tab read the whole session:\n{}",
        failures.join("\n")
    );
    assert_eq!(small.1, large.1, "the reads of one request differ between the two sessions");
}

#[test]
fn a_new_tab_reads_no_whole_presentation_at_60_and_826_workspaces() {
    assert_constant((60, &arms(60)), (826, &arms(826)));
}

#[test]
#[ignore = "slow: builds sessions of 1,500 and 15,000 workspaces; run by name with --ignored"]
fn a_new_tab_reads_no_whole_presentation_at_1500_and_15000_workspaces() {
    assert_constant((1_500, &arms(1_500)), (15_000, &arms(15_000)));
}

/// MEASURE form (a clock, nothing asserted): what a person waits for one new agent tab and one
/// new browser tab in a session of `workspaces` workspaces that each hold a terminal, an agent
/// tab and a browser tab, as a session in use does (the seeded session of the count form holds
/// no such tabs, so its presentation is nearly empty). Prints NEW-TAB-MS lines: the median and
/// the slowest of 21 requests of each kind, on this thread, with an in-memory registry.
fn new_tab_ms(workspaces: usize) {
    // The daemon never runs the whole-tree check of an entity; with it this would time a test's cost.
    crate::tree_wire::tree_json::skip_entity_check_on_this_thread_for_bench();
    let mux = without_crosscheck(|| session(workspaces));
    let ids = mux.with_state(|state| state.workspaces.iter().map(|w| w.id).collect::<Vec<_>>());
    let agent = |index: usize| ConversationTabRecord::AgentSession {
        host: "install:cost-test".into(),
        session: Some(format!("session-{index}")),
        harness: Some("codex".into()),
        host_name: None,
    };
    let filled = Instant::now();
    without_crosscheck(|| {
        for (index, workspace) in ids.iter().enumerate() {
            mux.new_conversation_tab(
                ConversationTabTarget::Workspace(*workspace),
                agent(index),
                None,
                None,
            )
            .unwrap_or_else(|error| panic!("fill: new-conversation-tab failed: {error:?}"));
            mux.new_frontend_browser_tab_in_workspace_as(
                &Actor::Daemon,
                *workspace,
                browser(index),
                Default::default(),
            )
            .unwrap_or_else(|error| panic!("fill: new-frontend-browser-tab failed: {error:?}"));
        }
    });
    let fill_ms = filled.elapsed().as_secs_f64() * 1000.0;
    let target = *ids.last().expect("the session has workspaces");
    let mut agent_ms = Vec::new();
    let mut browser_ms = Vec::new();
    let reads_before = WorkspaceRegistry::presentation_reads_for_test();
    without_crosscheck(|| {
        for round in 0..21 {
            let started = Instant::now();
            mux.new_conversation_tab(
                ConversationTabTarget::Workspace(target),
                agent(workspaces + round),
                None,
                None,
            )
            .unwrap_or_else(|error| panic!("new-conversation-tab failed: {error:?}"));
            agent_ms.push(started.elapsed().as_secs_f64() * 1000.0);
            let started = Instant::now();
            mux.new_frontend_browser_tab_in_workspace_as(
                &Actor::Daemon,
                target,
                browser(workspaces + round),
                Default::default(),
            )
            .unwrap_or_else(|error| panic!("new-frontend-browser-tab failed: {error:?}"));
            browser_ms.push(started.elapsed().as_secs_f64() * 1000.0);
        }
    });
    let reads = WorkspaceRegistry::presentation_reads_for_test() - reads_before;
    let report = |name: &str, times: &mut Vec<f64>| {
        times.sort_by(f64::total_cmp);
        eprintln!(
            "NEW-TAB-MS {workspaces} workspaces, {name}: median {:.2} ms, slowest {:.2} ms",
            times[times.len() / 2],
            times[times.len() - 1]
        );
    };
    report("new agent tab", &mut agent_ms);
    report("new browser tab", &mut browser_ms);
    eprintln!(
        "NEW-TAB-MS {workspaces} workspaces: 42 new tabs read the whole presentation {reads} \
         times; filling the session with {} tabs took {fill_ms:.0} ms",
        ids.len() * 2
    );
}

#[test]
#[ignore = "measurement: run by name with --ignored --nocapture, in --release"]
fn new_tab_ms_at_1500_workspaces_with_tabs() {
    new_tab_ms(1_500);
}

#[test]
#[ignore = "measurement, slow: run by name with --ignored --nocapture, in --release"]
fn new_tab_ms_at_15000_workspaces_with_tabs() {
    new_tab_ms(15_000);
}
