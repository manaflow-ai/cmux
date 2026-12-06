//! Shared `Mux` test fixtures used by both `cmux-tui-core` unit tests and
//! `cmux-tui-core-server` tests (compiled only under `test` or `feature = "test-support"`).

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use crate::diagnostics::journal_bytes_by_kind;
use crate::mux::{Mux, ProviderWorkspaceState};
use crate::mux::resource_content::without_crosscheck;
use crate::resource::{
    BrowserPublicId, ContentPublicId, PanePublicId, ScreenPublicId, SessionPublicId, SplitPublicId,
    TabPublicId, TerminalPublicId, WorkspacePublicId,
};
use crate::surface::{Surface, SurfaceOptions};
use crate::workspace_registry::{
    RegistryBrowser, RegistryBrowserReconnect, RegistryLayoutNode, RegistryPane, RegistryScreen,
    RegistrySnapshot, RegistryTab, RegistryViewport, RegistryViewportColumn, RegistryWorkspace,
    ResourceChange, ResourcePatch, ResourceTopologySnapshot, WorkspaceMutation, WorkspaceRegistry,
};

pub fn open_persistent_test_mux(session: &str, state_root: &Path) -> Arc<Mux> {
    let registry = WorkspaceRegistry::open(state_root, session).unwrap();
    Mux::from_workspace_registry(
        session.to_owned(),
        SurfaceOptions::default(),
        registry,
        ProviderWorkspaceState::default(),
        true,
    )
    .unwrap()
}

pub fn restore_workspace_id(value: u128) -> WorkspacePublicId {
    WorkspacePublicId::parse(format!("ws_{value:032x}")).unwrap()
}

pub fn restore_screen_id(value: u128) -> ScreenPublicId {
    ScreenPublicId::parse(format!("screen_{value:032x}")).unwrap()
}

pub fn restore_pane_id(value: u128) -> PanePublicId {
    PanePublicId::parse(format!("pane_{value:032x}")).unwrap()
}

pub fn restore_tab_id(value: u128) -> TabPublicId {
    TabPublicId::parse(format!("tab_{value:032x}")).unwrap()
}

pub fn restore_browser_id(value: u128) -> BrowserPublicId {
    BrowserPublicId::parse(format!("browser_{value:032x}")).unwrap()
}

pub fn restore_terminal_id(value: u128) -> TerminalPublicId {
    TerminalPublicId::parse(format!("term_{value:032x}")).unwrap()
}

pub fn restore_split_id(value: u128) -> SplitPublicId {
    SplitPublicId::parse(format!("split_{value:032x}")).unwrap()
}

pub fn resource_restore_fixture() -> (RegistrySnapshot, ResourceTopologySnapshot) {
    let first_workspace = RegistryWorkspace {
        id: 10,
        public_id: restore_workspace_id(1),
        key: "first".into(),
        name: "Duplicate".into(),
        name_source: Default::default(),
        name_revision: 0,
        group_key: "test".into(),
    };
    let empty_workspace = RegistryWorkspace {
        id: 20,
        public_id: restore_workspace_id(2),
        key: "empty".into(),
        name: "Duplicate".into(),
        name_source: Default::default(),
        name_revision: 0,
        group_key: "test".into(),
    };
    let first_screen = restore_screen_id(1);
    let second_screen = restore_screen_id(2);
    let panes = (1..=5).map(restore_pane_id).collect::<Vec<_>>();
    let tabs = (1..=6).map(restore_tab_id).collect::<Vec<_>>();
    let internal_split = restore_split_id(1);
    let boundary_split = restore_split_id(2);
    let base_column = restore_split_id(3);
    let first_column_layout = RegistryLayoutNode::Split {
        divider_hidden: false,
        split: internal_split,
        direction: "down".into(),
        ratio: 0.6,
        first: Box::new(RegistryLayoutNode::Stack {
            panes: vec![panes[0].clone(), panes[1].clone()],
            expanded: panes[1].clone(),
        }),
        second: Box::new(RegistryLayoutNode::Leaf { pane: panes[2].clone() }),
    };
    let first_layout = RegistryLayoutNode::Split {
        divider_hidden: false,
        split: boundary_split.clone(),
        direction: "right".into(),
        ratio: 0.8 / (0.8 + 0.4),
        first: Box::new(first_column_layout.clone()),
        second: Box::new(RegistryLayoutNode::Leaf { pane: panes[3].clone() }),
    };
    let screens = vec![
        RegistryScreen {
            public_id: first_screen.clone(),
            workspace_id: first_workspace.public_id.clone(),
            position: 0,
            name: Some("Columns".into()),
            layout: first_layout,
            active_pane: panes[2].clone(),
            zoomed_pane: Some(panes[2].clone()),
            auto_layout: None,
            viewport: RegistryViewport {
                base_width: Some(0.8),
                columns: vec![
                    RegistryViewportColumn {
                        id: base_column,
                        width: 0.8,
                        layout: first_column_layout,
                        auto_layout: None,
                        dock: None,
                        rows: Vec::new(),
                    },
                    RegistryViewportColumn {
                        id: boundary_split,
                        width: 0.4,
                        layout: RegistryLayoutNode::Leaf { pane: panes[3].clone() },
                        auto_layout: Some(vec![panes[3].clone()]),
                        dock: None,
                        rows: Vec::new(),
                    },
                ],
            },
            floating: Vec::new(),
        },
        RegistryScreen {
            public_id: second_screen.clone(),
            workspace_id: first_workspace.public_id.clone(),
            position: 1,
            name: Some("Selected".into()),
            layout: RegistryLayoutNode::Leaf { pane: panes[4].clone() },
            active_pane: panes[4].clone(),
            zoomed_pane: Some(panes[4].clone()),
            auto_layout: Some(vec![panes[4].clone()]),
            viewport: RegistryViewport::default(),
            floating: Vec::new(),
        },
    ];
    let registry_panes = vec![
        RegistryPane {
            public_id: panes[0].clone(),
            screen_id: first_screen.clone(),
            name: Some("one".into()),
            active_tab: Some(tabs[0].clone()),
            creation_ordinal: 1,
        },
        RegistryPane {
            public_id: panes[1].clone(),
            screen_id: first_screen.clone(),
            name: Some("two".into()),
            active_tab: Some(tabs[1].clone()),
            creation_ordinal: 2,
        },
        RegistryPane {
            public_id: panes[2].clone(),
            screen_id: first_screen.clone(),
            name: Some("three".into()),
            active_tab: Some(tabs[2].clone()),
            creation_ordinal: 3,
        },
        RegistryPane {
            public_id: panes[3].clone(),
            screen_id: first_screen,
            name: Some("four".into()),
            active_tab: Some(tabs[3].clone()),
            creation_ordinal: 4,
        },
        RegistryPane {
            public_id: panes[4].clone(),
            screen_id: second_screen.clone(),
            name: Some("five".into()),
            active_tab: Some(tabs[5].clone()),
            creation_ordinal: 5,
        },
    ];
    let registry_tabs = tabs
        .iter()
        .enumerate()
        .map(|(index, tab)| {
            let pane_index = index.min(4);
            RegistryTab {
                name_source: Default::default(),
                name_revision: 0,
                public_id: tab.clone(),
                pane_id: panes[pane_index].clone(),
                position: usize::from(index == 5),
                content_id: ContentPublicId::Browser(restore_browser_id(index as u128 + 1)),
                name: Some(format!("tab-{index}")),
                browser_url: Some(format!("about:blank#{index}")),
                terminal_id: None,
            }
        })
        .collect::<Vec<_>>();
    let browsers = registry_tabs
        .iter()
        .enumerate()
        .map(|(index, tab)| {
            let ContentPublicId::Browser(public_id) = &tab.content_id else {
                unreachable!("restart fixture uses browser tabs");
            };
            RegistryBrowser {
                public_id: public_id.clone(),
                url: tab.browser_url.clone().unwrap(),
                source: if index % 2 == 0 {
                    crate::workspace_registry::RegistryBrowserSource::Launched
                } else {
                    crate::workspace_registry::RegistryBrowserSource::External
                },
                launch: if index % 2 == 0 {
                    crate::workspace_registry::RegistryBrowserLaunch::Create
                } else {
                    crate::workspace_registry::RegistryBrowserLaunch::Adopted
                },
                reconnect: RegistryBrowserReconnect::Recreate,
                status: if index % 2 == 0 {
                    crate::workspace_registry::RegistryBrowserStatus::Live
                } else {
                    crate::workspace_registry::RegistryBrowserStatus::Failed
                },
                cols: 90 + index as u16,
                rows: 30 + index as u16,
            }
        })
        .collect();
    let session_id = SessionPublicId::parse("session_00000000000000000000000000000001").unwrap();
    (
        RegistrySnapshot {
            registry_id: "registry".into(),
            generation: "generation".into(),
            revision: 1,
            resource_revision: 1,
            session_id: session_id.clone(),
            next_numeric_id: 100,
            workspaces: vec![first_workspace.clone(), empty_workspace.clone()],
        },
        ResourceTopologySnapshot {
            session_id,
            generation: "generation".into(),
            revision: 1,
            active_workspace: Some(empty_workspace.public_id.clone()),
            active_screens: vec![
                (first_workspace.public_id, Some(second_screen)),
                (empty_workspace.public_id, None),
            ],
            screens,
            panes: registry_panes,
            tabs: registry_tabs,
            browsers,
        },
    )
}

pub fn resource_restore_patch(
    snapshot: &RegistrySnapshot,
    topology: &ResourceTopologySnapshot,
) -> ResourcePatch {
    let active_screens = topology.active_screens.iter().cloned().collect::<HashMap<_, _>>();
    let mut changes = Vec::new();
    for (position, workspace) in snapshot.workspaces.iter().enumerate() {
        changes.push(ResourceChange::UpsertWorkspace {
            workspace: workspace.clone(),
            position,
            active_screen: active_screens.get(&workspace.public_id).cloned().flatten(),
        });
    }
    changes.extend(topology.screens.iter().cloned().map(ResourceChange::UpsertScreen));
    changes.extend(topology.panes.iter().cloned().map(ResourceChange::UpsertPane));
    changes.extend(topology.browsers.iter().cloned().map(ResourceChange::UpsertBrowser));
    for tab in &topology.tabs {
        let ContentPublicId::Browser(_) = &tab.content_id else {
            panic!("restart fixture uses browser tabs");
        };
        changes.push(ResourceChange::UpsertTab(tab.clone()));
    }
    changes.push(ResourceChange::SetWorkspaceOrder {
        workspace_ids: snapshot
            .workspaces
            .iter()
            .map(|workspace| workspace.public_id.clone())
            .collect(),
    });
    for workspace in &snapshot.workspaces {
        changes.push(ResourceChange::SetScreenOrder {
            workspace_id: workspace.public_id.clone(),
            screen_ids: topology
                .screens
                .iter()
                .filter(|screen| screen.workspace_id == workspace.public_id)
                .map(|screen| screen.public_id.clone())
                .collect(),
        });
    }
    for pane in &topology.panes {
        changes.push(ResourceChange::SetTabOrder {
            pane_id: pane.public_id.clone(),
            tab_ids: topology
                .tabs
                .iter()
                .filter(|tab| tab.pane_id == pane.public_id)
                .map(|tab| tab.public_id.clone())
                .collect(),
        });
    }
    changes.push(ResourceChange::SetActiveWorkspace {
        workspace_id: topology.active_workspace.clone(),
    });
    ResourcePatch { changes }
}

pub mod floating_panes {
    use super::*;

    pub fn open_restart_mux(root: &Path, session: &str) -> Arc<Mux> {
        Mux::from_workspace_registry(
            session.into(),
            SurfaceOptions::default(),
            WorkspaceRegistry::open(root, session).unwrap(),
            ProviderWorkspaceState::default(),
            true,
        )
        .unwrap()
    }

    /// Seeds the restore fixture with its first screen changed by `edit`.
    pub fn seed(name: &str, edit: impl FnOnce(&mut RegistryScreen)) -> (PathBuf, String) {
        seed_screens(name, |screens| {
            let first = restore_screen_id(1);
            edit(screens.iter_mut().find(|screen| screen.public_id == first).unwrap());
        })
    }

    /// Seeds the restore fixture with its screens changed by `edit`.
    pub fn seed_screens(name: &str, edit: impl FnOnce(&mut [RegistryScreen])) -> (PathBuf, String) {
        let root = std::env::temp_dir()
            .join(format!("cmux-floating-{name}-{}", WorkspacePublicId::random().unwrap()));
        let session = format!("floating-{name}");
        let (fixture_snapshot, mut fixture_topology) = resource_restore_fixture();
        edit(fixture_topology.screens.as_mut_slice());
        let mut registry = WorkspaceRegistry::open(&root, &session).unwrap();
        registry
            .commit_resource_patch(
                &WorkspaceMutation::daemon(format!("seed-floating-{name}"), "test").unwrap(),
                "session.restore_fixture",
                &serde_json::json!({"fixture":"floating"}),
                None,
                Some(0),
                &resource_restore_patch(&fixture_snapshot, &fixture_topology),
                &serde_json::json!({"restored":true}),
                &serde_json::json!([{"event":"session.restored"}]),
            )
            .unwrap();
        (root, session)
    }
}

pub mod at_rest_writers {
    use super::*;

    /// Terminals that print (Lawrence's session: about 30 of 798 at a time).
    pub const PRINTING_TERMINALS: usize = 30;
    /// The simulated span at rest.
    pub const SIMULATED_MINUTES: u64 = 5;
    /// One step of the simulated clock: the interval at which a printing
    /// terminal pushed its "last output" time (`terminal_activity.rs`).
    pub const TICK_MS: u64 = 5_000;
    const SPINNER: [&str; 4] = ["⠋", "⠙", "⠹", "⠸"];

    /// What the registry holds and wrote so far.
    #[derive(Clone, Debug, PartialEq, Eq)]
    pub struct Written {
        pub journal_head: u64,
        pub revision: u64,
        pub wal_commits: u64,
        pub wal_frame_bytes: u64,
        pub database_bytes: u64,
        pub wal_file_bytes: u64,
    }

    fn database_path(mux: &Mux) -> PathBuf {
        mux.journal_kernel.database_path().expect("an on-disk registry").to_path_buf()
    }

    fn file_bytes(path: &Path) -> u64 {
        std::fs::metadata(path).map_or(0, |metadata| metadata.len())
    }

    pub fn written(mux: &Mux) -> Written {
        let stats = mux.write_path_stats();
        let database = database_path(mux);
        let mut wal = database.clone().into_os_string();
        wal.push("-wal");
        Written {
            journal_head: mux.session_journal_head().unwrap(),
            revision: mux.with_state(|state| state.resource_revision),
            wal_commits: stats.wal_commits,
            wal_frame_bytes: stats.registry_wal_frame_bytes,
            database_bytes: file_bytes(&database),
            wal_file_bytes: file_bytes(Path::new(&wal)),
        }
    }

    pub fn journal_rows(mux: &Mux) -> BTreeMap<String, u64> {
        let connection =
            crate::workspace_registry::open_registry_database_read_only(&database_path(mux))
                .unwrap();
        journal_bytes_by_kind(&connection)
            .unwrap()
            .into_iter()
            .map(|(kind, (rows, _))| (kind, rows))
            .collect()
    }

    /// The journal rows added since `before`, by kind.
    pub fn rows_added(mux: &Mux, before: &BTreeMap<String, u64>) -> BTreeMap<String, u64> {
        journal_rows(mux)
            .into_iter()
            .filter_map(|(kind, rows)| {
                let added = rows - before.get(&kind).copied().unwrap_or(0);
                (added > 0).then_some((kind, added))
            })
            .collect()
    }

    fn read_last_outputs(mux: &Mux) -> BTreeMap<String, String> {
        let snapshot = crate::resource_api::public_session_snapshot(mux)
            .unwrap_or_else(|error| panic!("session snapshot failed: {error:?}"));
        snapshot["terminals"]
            .as_array()
            .expect("the snapshot lists terminals")
            .iter()
            .filter_map(|terminal| {
                Some((
                    terminal["id"].as_str()?.to_owned(),
                    terminal["extra"]["last_output"]["at_ms"].as_str()?.to_owned(),
                ))
            })
            .collect()
    }

    fn working_frame(tick: u64) -> Vec<u8> {
        let glyph = SPINNER[usize::try_from(tick).unwrap() % SPINNER.len()];
        format!("\x1b]2;{glyph} build\x07\x1b]9;4;1;{}\x07line {tick}\r\n", tick % 100).into_bytes()
    }

    fn print_frame(surface: &Surface, tick: u64, at_ms: u64) {
        surface.apply_stream_output_for_test(&working_frame(tick)).unwrap();
        surface.report_program_status_for_test(ghostty_vt::ProgramStatusState::Working, at_ms);
        surface.note_output_at_for_test(at_ms);
    }

    /// What a caller of [`printing_terminals_at_rest_with`] checks after the
    /// span at rest; it returns its failures.
    pub type AfterSpan = Box<dyn FnOnce(&Arc<Mux>) -> Vec<String>>;

    /// `PRINTING_TERMINALS` terminals on a session of `workspaces` workspaces
    /// print for `SIMULATED_MINUTES` with a client of the session attached.
    pub fn printing_terminals_at_rest_with(
        workspaces: usize,
        attach: impl FnOnce(&Arc<Mux>, &[Arc<Surface>]) -> AfterSpan,
    ) {
        let root = std::env::temp_dir()
            .join(format!("cmux-at-rest-writers-{}", crate::workspace_registry::new_uuid_v4()));
        let mux = open_persistent_test_mux("at-rest-writers", &root);
        mux.stop_journal_maintenance();

        let mut terminals = Vec::with_capacity(PRINTING_TERMINALS);
        if workspaces == 1 {
            terminals.push(mux.new_workspace(None, Some((80, 24))).unwrap());
            for _ in 1..PRINTING_TERMINALS {
                terminals.push(mux.new_tab(None, None, Some((80, 24))).unwrap());
            }
        } else {
            for _ in 0..PRINTING_TERMINALS {
                terminals.push(mux.new_workspace(None, Some((80, 24))).unwrap());
            }
            for index in PRINTING_TERMINALS..workspaces {
                mux.create_empty_workspace(Some(format!("idle {index}")), None, None).unwrap();
            }
        }

        let start_ms = crate::workspace_registry::unix_epoch_ms().unwrap();
        for surface in &terminals {
            surface.publish_pending_directory();
            surface.publish_pending_progress();
            print_frame(surface, 0, start_ms);
            surface.publish_pending_state();
        }
        assert!(
            mux.wait_for_terminal_publisher_for_test(Duration::from_secs(30)),
            "the terminal publisher did not drain"
        );
        let after_span = attach(&mux, &terminals);

        let rows_before = journal_rows(&mux);
        let before = written(&mux);
        let ticks = SIMULATED_MINUTES * 60_000 / TICK_MS;
        for tick in 1..=ticks {
            for surface in &terminals {
                print_frame(surface, tick, start_ms + tick * TICK_MS);
                surface.publish_pending_state();
            }
        }
        assert!(
            mux.wait_for_terminal_publisher_for_test(Duration::from_secs(30)),
            "the terminal publisher did not drain"
        );
        let after = written(&mux);
        let added = rows_added(&mux, &rows_before);
        println!(
            "at_rest_writers: workspaces={workspaces} terminals={PRINTING_TERMINALS} \
             simulated_minutes={SIMULATED_MINUTES} journal_rows_added={added:?} \
             revisions={} wal_commits={} wal_frame_bytes={} database_bytes={}->{} wal_file_bytes={}->{}",
            after.revision - before.revision,
            after.wal_commits - before.wal_commits,
            after.wal_frame_bytes - before.wal_frame_bytes,
            before.database_bytes,
            after.database_bytes,
            before.wal_file_bytes,
            after.wal_file_bytes,
        );
        let mut failures = Vec::new();
        if after != before || !added.is_empty() {
            failures.push(format!(
                "{PRINTING_TERMINALS} printing terminals at rest for {SIMULATED_MINUTES} simulated \
                 minutes on {workspaces} workspaces wrote to the registry: journal rows {added:?}, \
                 {} revisions, {} WAL commits, {} WAL frame bytes (before {before:?}, after {after:?})",
                after.revision - before.revision,
                after.wal_commits - before.wal_commits,
                after.wal_frame_bytes - before.wal_frame_bytes,
            ));
        }

        let last_tick_ms = (start_ms + ticks * TICK_MS).to_string();
        let read = read_last_outputs(&mux);
        for surface in &terminals {
            let id = surface.terminal_public_id().expect("a public terminal").as_str();
            if read.get(id) != Some(&last_tick_ms) {
                failures.push(format!(
                    "a client read last_output {:?} of {id}, the terminal printed at {last_tick_ms}",
                    read.get(id)
                ));
                break;
            }
        }
        if written(&mux) != after {
            failures.push("a client read wrote to the registry".to_owned());
        }

        let before_edge = written(&mux);
        let rows_before_edge = journal_rows(&mux);
        let edge = &terminals[0];
        edge.report_program_status_for_test(
            ghostty_vt::ProgramStatusState::Idle,
            start_ms + ticks * TICK_MS,
        );
        edge.publish_pending_state();
        edge.publish_pending_state();
        let after_edge = written(&mux);
        let edge_rows = rows_added(&mux, &rows_before_edge);
        println!(
            "at_rest_writers: workspaces={workspaces} status_edge journal_rows_added={edge_rows:?} \
             revisions={} wal_commits={} wal_frame_bytes={}",
            after_edge.revision - before_edge.revision,
            after_edge.wal_commits - before_edge.wal_commits,
            after_edge.wal_frame_bytes - before_edge.wal_frame_bytes,
        );
        if after_edge.revision - before_edge.revision != 1
            || after_edge.journal_head - before_edge.journal_head != 1
            || edge_rows.values().sum::<u64>() != 1
            || after_edge.wal_commits == before_edge.wal_commits
            || after_edge.wal_frame_bytes == before_edge.wal_frame_bytes
        {
            failures.push(format!(
                "a program status edge (working -> idle) must commit exactly once: journal rows \
                 {edge_rows:?} (before {before_edge:?}, after {after_edge:?})"
            ));
        }

        failures.extend(after_span(&mux));
        mux.shutdown();
        let _ = std::fs::remove_dir_all(&root);
        assert!(failures.is_empty(), "{failures:#?}");
    }
}

pub mod workspace_close_cost {
    use super::*;

    pub fn workspace_key(index: usize) -> String {
        format!("018f6e21-7b70-7e70-8000-{index:012}")
    }

    pub fn session_in_impl(mux: Arc<Mux>, workspaces: usize) -> Arc<Mux> {
        let mut terminals = Vec::with_capacity(workspaces);
        for index in 0..workspaces {
            mux.create_empty_workspace(
                Some(format!("ws {index}")),
                Some(workspace_key(index)),
                None,
            )
            .unwrap();
            let number = index + 1;
            terminals.push((
                format!("00000000000040008000{number:012x}"),
                format!("10000000000040008000{number:012x}"),
                workspace_key(index),
            ));
        }
        mux.seed_running_terminals_for_test(&terminals).unwrap();
        mux.select_workspace(Some(1), None);
        assert_eq!(
            mux.with_state(|state| state.active_workspace),
            1,
            "the second workspace is active"
        );
        let (key, operation) = ("seed-public-fold", "test.seed_public_fold");
        let fingerprint = serde_json::json!({"operation": operation, "fixture": key});
        let expected_revision = mux.with_state(|state| state.resource_revision);
        mux.prepare_resource_effect(
            &WorkspaceMutation::daemon(key, "test").unwrap(),
            operation,
            &fingerprint,
            &serde_json::json!({}),
            None,
            Some(expected_revision),
        )
        .unwrap();
        mux.mark_resource_effect_executing(key, operation, &fingerprint).unwrap();
        mux.commit_full_resource_effect_projection(
            key,
            operation,
            &fingerprint,
            serde_json::json!({}),
        )
        .unwrap();
        assert!(
            mux.workspace_registry.lock().unwrap().public_fold_complete_for_test(),
            "the full projection did not make the fold complete"
        );
        mux
    }

    /// `workspaces` workspaces in a new session whose registry is a file under `root`, built with
    /// the debug cross-check off, for the launch read bench (`server/launch_read_bench_tests.rs`).
    pub fn file_session_for_bench(root: &Path, workspaces: usize) -> Arc<Mux> {
        let mux = open_persistent_test_mux("launch-read-bench", root);
        assert!(mux.disk_usage_stats(false).is_some(), "the registry of this session is not a file");
        without_crosscheck(|| session_in_impl(mux, workspaces))
    }
}
