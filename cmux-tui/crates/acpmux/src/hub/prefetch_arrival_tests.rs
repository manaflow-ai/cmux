use super::*;
use crate::hub::prefetch::{PrefetchTurn, plan_refs};

/// The carried set is fetched with the prompt's files, from the chat's folder, and the files
/// a turn does not read again are the re-reads it saved.
#[test]
fn a_carried_set_is_attached_with_the_prompts_files_and_counts_what_was_not_read_again() {
    let d = tempfile::tempdir().unwrap();
    let folder = d.path().canonicalize().unwrap();
    std::fs::write(folder.join("notes.md"), "alpha\n").unwrap();
    std::fs::write(folder.join("plan.md"), "one\n").unwrap();
    std::fs::write(folder.join("asked.md"), "asked\n").unwrap();
    let carried = vec!["notes.md".to_owned(), "plan.md".to_owned(), "gone.md".to_owned()];
    let mut all = crate::hub::prefetch::extract("read asked.md");
    all.extend(refs(&carried));
    // A later prompt (not the first): the carried files still go, as cued ones do.
    let plan = plan_refs(all, &folder, None, false, 100_000, 10_000).unwrap();
    assert_eq!(plan.files.len(), 3, "the prompt's file and the two carried that exist");
    let arrived = attached(&plan, Some(&folder), &carried);
    assert_eq!(arrived.len(), 2, "only the carried files count: {arrived:?}");
    let mut turn = PrefetchTurn::new("t1", &plan).arrived(arrived);
    assert_eq!(turn.arrival_saved(), 2);
    let read = serde_json::json!({
        "toolCallId": "c1", "kind": "read",
        "rawInput": {"file_path": folder.join("notes.md")},
    });
    turn.observe(&read);
    assert_eq!(turn.arrival_saved(), 1, "a carried file read again saved nothing");
    // Nothing carried: nothing counted.
    assert!(attached(&plan, Some(&folder), &[]).is_empty());
}
