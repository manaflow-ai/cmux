use super::*;

fn at(x: f64, y: f64, time: f64) -> Sample {
    Sample { x, y, time }
}

#[test]
fn velocity_smooths_toward_the_instant_one() {
    let first = sample_velocity(Velocity::default(), None, at(0.0, 0.0, 1.0));
    assert_eq!(first, Velocity::default());
    let next = sample_velocity(first, Some(at(0.0, 0.0, 1.0)), at(10.0, -20.0, 1.1));
    assert!((next.dx - 60.0).abs() < 1e-9);
    assert!((next.dy + 120.0).abs() < 1e-9);
    let blended = sample_velocity(next, Some(at(10.0, -20.0, 1.1)), at(10.0, -20.0, 1.2));
    assert!((blended.dx - 24.0).abs() < 1e-9);
}

#[test]
fn velocity_ignores_a_sample_that_did_not_advance() {
    let held = Velocity { dx: 5.0, dy: 6.0 };
    assert_eq!(sample_velocity(held, Some(at(0.0, 0.0, 2.0)), at(9.0, 9.0, 2.0)), held);
    assert_eq!(sample_velocity(held, Some(at(0.0, 0.0, 2.0)), at(9.0, 9.0, 1.0)), held);
}

#[test]
fn release_velocity_is_zero_once_the_pointer_stopped() {
    let moving = Velocity { dx: 100.0, dy: 0.0 };
    let last = Some(at(0.0, 0.0, 1.0));
    assert_eq!(release_velocity(moving, last, 1.03125), moving);
    assert_eq!(release_velocity(moving, last, 1.0625), Velocity::default());
    assert_eq!(release_velocity(moving, None, 1.0), Velocity::default());
}

#[test]
fn commit_path_by_item_and_outcome() {
    use Outcome::*;
    for outcome in [Strip, NewSplit, NewColumn, NewDock, NewWorkspace, Workspace, TearOff] {
        assert_eq!(commit_path(Item::Tab, outcome), Commit::Run);
    }
    for outcome in [Strip, NewSplit, NewColumn, NewWorkspace, Workspace, TearOff] {
        assert_eq!(commit_path(Item::Group, outcome), Commit::Run);
    }
    assert_eq!(commit_path(Item::Group, NewDock), Commit::Springs);
    for item in [Item::Tab, Item::Group] {
        for outcome in [MoveWindow, MoveWorkspaceToNewWindow, MoveWorkspace, Cancel] {
            assert_eq!(commit_path(item, outcome), Commit::Springs);
        }
    }
    assert_eq!(commit_path(Item::Workspaces, Strip), Commit::Springs);
}

#[test]
fn gap_slot_follows_the_last_drop() {
    assert_eq!(gap_slot(Some(LastDrop::NewWorkspace { resolves: true })), Slot::Gap);
    assert_eq!(gap_slot(Some(LastDrop::NewWorkspace { resolves: false })), Slot::None);
    assert_eq!(gap_slot(Some(LastDrop::IntoGroup)), Slot::EndOfGroup);
    assert_eq!(gap_slot(Some(LastDrop::IntoWorkspace)), Slot::None);
    assert_eq!(gap_slot(None), Slot::None);
}

#[test]
fn generic_refusal_only_when_nothing_else_spoke() {
    assert!(refuses_generic(false, Outcome::Strip, 3, 3));
    assert!(!refuses_generic(false, Outcome::Strip, 3, 4));
    assert!(!refuses_generic(false, Outcome::Cancel, 3, 3));
    assert!(!refuses_generic(true, Outcome::Strip, 3, 3));
}

#[test]
fn early_reveal_restores_only_a_refused_shown_landing() {
    let all = EarlyReveal {
        ok: false,
        revealed_early: true,
        has_revealed_from: true,
        shows_landed: true,
        from_exists: true,
        ..Default::default()
    };
    assert!(restores_early_reveal(all));
    assert!(!restores_early_reveal(EarlyReveal { ok: true, ..all }));
    assert!(!restores_early_reveal(EarlyReveal { revealed_early: false, ..all }));
    assert!(!restores_early_reveal(EarlyReveal { has_revealed_from: false, ..all }));
    assert!(!restores_early_reveal(EarlyReveal { shows_landed: false, ..all }));
    assert!(!restores_early_reveal(EarlyReveal { from_exists: false, ..all }));
}

#[test]
fn reveal_skips_another_machine() {
    assert!(reveals_landed(false));
    assert!(!reveals_landed(true));
}
