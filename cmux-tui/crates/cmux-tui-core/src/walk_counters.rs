//! Test-only counts of the in-memory walks one request runs on its own
//! thread, so a test can say that a request's work does not grow with the
//! session (`mux/tests/workspace_close_cost.rs`).

use std::cell::Cell;

thread_local! {
    static INDEX_REBUILD: Cell<u64> = const { Cell::new(0) };
    static DECORATION_WALK: Cell<u64> = const { Cell::new(0) };
    static TERMINAL_CLONES: Cell<u64> = const { Cell::new(0) };
    static WORKSPACE_ROWS: Cell<u64> = const { Cell::new(0) };
    static FRAME_ROWS: Cell<u64> = const { Cell::new(0) };
    static PATCH_CHANGES: Cell<u64> = const { Cell::new(0) };
    static PUBLIC_DELTAS: Cell<u64> = const { Cell::new(0) };
    static WORKSPACE_LIST_WALK: Cell<u64> = const { Cell::new(0) };
    static TERMINAL_ROWS_READ: Cell<u64> = const { Cell::new(0) };
    static PARK_SCAN_SURFACES: Cell<u64> = const { Cell::new(0) };
    static KEPT_TAB_SWEEP_ROWS: Cell<u64> = const { Cell::new(0) };
}

/// The walks this thread ran so far.
#[cfg(unix)]
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct WalkCounts {
    /// Workspaces visited by a rebuild of the split index or of the public
    /// resource indexes.
    pub(crate) index_rebuild: u64,
    /// Surfaces and tab slots visited to build tree decorations.
    pub(crate) decoration_walk: u64,
    /// Catalog terminals cloned to publish waiting directory reports.
    pub(crate) terminal_clones: u64,
    /// Workspaces whose row and public value a walk of the live tree stated.
    pub(crate) workspace_rows: u64,
    /// Stored workspace rows that the read of a scoped projection returned.
    pub(crate) frame_rows: u64,
    /// Durable changes in the patches that a projection commit prepared.
    pub(crate) patch_changes: u64,
    /// Public deltas (JSON values) in the projections that a projection commit prepared.
    pub(crate) public_deltas: u64,
    /// Workspaces visited (cloned, hashed, validated, read as a row or serialized) by a walk of the whole
    /// workspace list of a create or a focus: each such walk makes the request cost follow the session.
    pub(crate) workspace_list_walk: u64,
    /// Terminal records returned by a read of every terminal record of the session
    /// (`load_terminal_rows`): a request for a few terminals must read none this way.
    pub(crate) terminal_rows_read: u64,
    /// Surfaces a park's candidate scan visited to find the terminals it was asked about
    /// (`Mux::reclaim_candidates`). Recorded, not yet bounded.
    pub(crate) park_scan_surfaces: u64,
    /// Kept-tab rows in the table when a kept-tab write swept it for the rows of closed tabs
    /// (`write_kept_tabs`). Recorded, not yet bounded.
    pub(crate) kept_tab_sweep_rows: u64,
}

fn add(counter: &'static std::thread::LocalKey<Cell<u64>>, items: usize) {
    counter.with(|count| count.set(count.get() + items as u64));
}

pub(crate) fn index_rebuild_visited(workspaces: usize) {
    add(&INDEX_REBUILD, workspaces);
}

pub(crate) fn decoration_walk_visited(surfaces: usize) {
    add(&DECORATION_WALK, surfaces);
}

pub(crate) fn terminals_cloned(terminals: usize) {
    add(&TERMINAL_CLONES, terminals);
}

pub(crate) fn workspace_rows_stated(workspaces: usize) {
    add(&WORKSPACE_ROWS, workspaces);
}

pub(crate) fn frame_rows_read(workspaces: usize) {
    add(&FRAME_ROWS, workspaces);
}

pub(crate) fn projection_prepared(patch_changes: usize, public_deltas: usize) {
    add(&PATCH_CHANGES, patch_changes);
    add(&PUBLIC_DELTAS, public_deltas);
}

pub(crate) fn workspace_list_walked(workspaces: usize) {
    add(&WORKSPACE_LIST_WALK, workspaces);
}

pub(crate) fn terminal_rows_read(terminals: usize) {
    add(&TERMINAL_ROWS_READ, terminals);
}

pub(crate) fn park_scan_visited(surfaces: usize) {
    add(&PARK_SCAN_SURFACES, surfaces);
}

pub(crate) fn kept_tab_sweep_rows(rows: usize) {
    add(&KEPT_TAB_SWEEP_ROWS, rows);
}

#[cfg(unix)]
pub(crate) fn walk_counts_for_test() -> WalkCounts {
    WalkCounts {
        index_rebuild: INDEX_REBUILD.with(Cell::get),
        decoration_walk: DECORATION_WALK.with(Cell::get),
        terminal_clones: TERMINAL_CLONES.with(Cell::get),
        workspace_rows: WORKSPACE_ROWS.with(Cell::get),
        frame_rows: FRAME_ROWS.with(Cell::get),
        patch_changes: PATCH_CHANGES.with(Cell::get),
        public_deltas: PUBLIC_DELTAS.with(Cell::get),
        workspace_list_walk: WORKSPACE_LIST_WALK.with(Cell::get),
        terminal_rows_read: TERMINAL_ROWS_READ.with(Cell::get),
        park_scan_surfaces: PARK_SCAN_SURFACES.with(Cell::get),
        kept_tab_sweep_rows: KEPT_TAB_SWEEP_ROWS.with(Cell::get),
    }
}
