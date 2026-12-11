use std::collections::HashSet;
use std::path::{Path, PathBuf};

use super::*;

#[test]
fn a_candidate_needs_the_machines_note_and_this_macs_missing_path() {
    assert_eq!(candidate(true, false, Some(SOURCE_MISSING)), Candidate::Yes);
    assert_eq!(candidate(true, false, None), Candidate::Whole, "a whole copy comes back as is");
    assert_eq!(candidate(true, true, Some(SOURCE_MISSING)), Candidate::SourcePresent);
    assert_eq!(candidate(false, false, Some(SOURCE_MISSING)), Candidate::NoRecord);
    assert_eq!(candidate(true, false, Some("disk_full")), Candidate::OtherReason);
}

fn facts(promoted: bool, local_exists: bool, partial_file: bool) -> Facts {
    Facts {
        record: true,
        local_exists,
        partial_reason: Some(SOURCE_MISSING.into()),
        promoted,
        partial_file,
        missing: Some(7),
    }
}

#[test]
fn the_row_says_each_state_once() {
    assert_eq!(row(&facts(false, false, false)), Row::Candidate);
    assert_eq!(row(&facts(false, true, false)), Row::None, "a resume is due, not a promotion");
    assert_eq!(row(&facts(true, false, false)), Row::Promoted { missing: Some(7) });
    assert_eq!(row(&facts(true, true, false)), Row::PromotedSourceBack);
    assert_eq!(row(&facts(true, true, true)), Row::Rehydrated);
    assert_eq!(row(&Facts::default()), Row::None);
}

#[test]
fn a_promoted_folder_stays_promoted_even_when_the_note_is_gone() {
    let mut promoted = facts(true, false, false);
    promoted.partial_reason = None;
    assert_eq!(row(&promoted), Row::Promoted { missing: Some(7) });
}

#[test]
fn the_row_reads_in_the_apps_shape() {
    let body = serde_json::to_value(Row::Promoted { missing: Some(3) }).unwrap();
    assert_eq!(body, serde_json::json!({"state": "promoted", "missing": 3}));
    let body = serde_json::to_value(Row::PromotedSourceBack).unwrap();
    assert_eq!(body, serde_json::json!({"state": "promoted_source_back"}));
}

#[test]
fn each_row_has_its_line_and_actions() {
    let local = Path::new("/Users/me/work/app");
    let says = |row| {
        (line(row, local), actions(row).iter().map(|action| action.title()).collect::<Vec<_>>())
    };
    assert_eq!(says(Row::None), (None, vec![]));
    assert_eq!(says(Row::Rehydrated), (None, vec![]), "a brought-back folder reads as normal");
    assert_eq!(
        says(Row::Candidate),
        (
            Some("Folder deleted on this Mac. The Cloud copy is the only one.".into()),
            vec!["Keep Cloud Copy"]
        )
    );
    assert_eq!(
        says(Row::Promoted { missing: Some(7) }),
        (
            Some("Cloud copy is the source (partial, 7 files missing)".into()),
            vec!["Bring Back to New Folder"]
        )
    );
    assert_eq!(
        line(Row::Promoted { missing: Some(1) }, local).as_deref(),
        Some("Cloud copy is the source (partial, 1 file missing)")
    );
    assert_eq!(
        line(Row::Promoted { missing: None }, local).as_deref(),
        Some("Cloud copy is the source (partial)")
    );
    assert_eq!(
        says(Row::PromotedSourceBack),
        (
            Some(
                "A folder is back at /Users/me/work/app. The Cloud copy is still the source."
                    .into()
            ),
            vec!["Resume From This Mac", "Keep Apart"]
        )
    );
    assert_eq!(serde_json::to_value(Action::KeepApart).unwrap(), "keep_apart");
}

fn taken(paths: &[&str]) -> impl Fn(&Path) -> bool {
    let set: HashSet<PathBuf> = paths.iter().map(PathBuf::from).collect();
    move |path| set.contains(path)
}

#[test]
fn the_old_path_comes_back_while_it_is_free() {
    let old = Path::new("/Users/me/work/app");
    assert_eq!(target(old, taken(&[])), old);
}

#[test]
fn a_taken_path_gets_from_cloud_then_a_number() {
    let old = Path::new("/Users/me/work/app");
    assert_eq!(
        target(old, taken(&["/Users/me/work/app"])),
        Path::new("/Users/me/work/app (from Cloud)")
    );
    assert_eq!(
        target(
            old,
            taken(&[
                "/Users/me/work/app",
                "/Users/me/work/app (from Cloud)",
                "/Users/me/work/app (from Cloud) 2"
            ])
        ),
        Path::new("/Users/me/work/app (from Cloud) 3")
    );
}
