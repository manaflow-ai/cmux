//! When each part of what a tab lists for a terminal on its way stops being listed.

use super::Shown;
use crate::SurfaceOptions;
use crate::mux::Mux;

/// A started parked shell set a title and its row lost the kept directory with the kept title:
/// the tab's folder line went from "~" to nothing (3 of 69 started parked shells, 2 for good;
/// pair, 2026-12-15). The title event can come before the new runtime is in its pane, when the
/// kept row is all the tab has to list, so the directory must outlive the kept title.
///
/// `lazy_start.rs`'s `a_started_parked_shell_that_reports_no_directory_keeps_its_listed_one`
/// reads the same from a real daemon and passed without the fix on the fleet: a started
/// shell's runtime lists its launch directory once it is in its pane, which hides the loss
/// whenever that happens before the shell's title arrives. This one calls the title event
/// with the kept row in place, so it does not depend on that order.
#[test]
fn a_title_the_terminal_sets_ends_the_kept_title_and_not_the_kept_directory() {
    let mux = Mux::new_for_test("shown-title-keeps-directory", SurfaceOptions::default());
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal = surface.terminal_public_id().expect("a terminal tab").to_string();
    let directory = std::env::temp_dir().to_string_lossy().into_owned();
    mux.terminal_respawns.shown.rows().insert(
        terminal.clone(),
        Shown { cwd: Some(directory.clone()), title: Some("kept".into()) },
    );
    let listed = || mux.pending_shown_snapshot(None, false).remove(&terminal);
    let before = listed().expect("the kept row is listed");
    assert_eq!(before.directory.cwd.as_deref(), Some(directory.as_str()));
    assert_eq!(before.title.as_deref(), Some("kept"));

    mux.emit_terminal_title(surface.id, "its own".into());

    let after = listed().expect("the row lost its kept directory with the kept title");
    assert_eq!(after.directory.cwd.as_deref(), Some(directory.as_str()));
    assert_eq!(after.title, None, "the kept title is still listed over the terminal's own");
}

/// A kept row with a title and no directory has nothing left to list once the terminal sets a
/// title: it is forgotten whole, as before.
#[test]
fn a_kept_row_with_no_directory_is_forgotten_at_the_terminals_own_title() {
    let mux = Mux::new_for_test("shown-title-only", SurfaceOptions::default());
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal = surface.terminal_public_id().expect("a terminal tab").to_string();
    mux.terminal_respawns
        .shown
        .rows()
        .insert(terminal.clone(), Shown { cwd: None, title: Some("kept".into()) });

    mux.emit_terminal_title(surface.id, "its own".into());

    assert!(mux.pending_shown_snapshot(None, false).is_empty());
    assert!(mux.terminal_respawns.shown.rows().is_empty());
}
