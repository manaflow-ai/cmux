//! Which pane takes the focus of a closed one when the layout gains columns in the same change.

use cmux_focus_core::reducer::successor;
use cmux_focus_core::state::CloseFocusPolicy;
use cmux_focus_core::topology::{Column, Pane, Topology};

fn pane(id: &str) -> Pane {
    Pane { id: id.into(), tabs: Vec::new(), selected: None }
}

fn column(id: &str, panes: &[&str]) -> Column {
    Column {
        id: id.into(),
        panes: panes.iter().map(|p| (*p).into()).collect(),
        ..Column::default()
    }
}

/// The old layout names no columns, so its one column is looked up in the new screens by its panes. It read as
/// gone after #89064, and the focus went to the layout's first pane.
#[test]
fn a_layout_without_columns_finds_its_panes_in_the_new_ones() {
    let old = Topology::new(None, vec![pane("p5"), pane("p3")], Vec::new());
    let new = Topology::new(
        None,
        vec![pane("p2"), pane("p1"), pane("p3")],
        vec![vec![column("c1", &["p2", "p1"]), column("c4", &["p3"])]],
    );
    for policy in [CloseFocusPolicy::MostRecent, CloseFocusPolicy::PreviousNeighbor] {
        assert_eq!(successor("p5", &[], &old, &new, policy).as_deref(), Some("p3"));
    }
}
