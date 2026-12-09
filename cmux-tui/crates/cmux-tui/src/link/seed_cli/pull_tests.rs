use super::{
    Base, Kept, PARTIAL_FOLDER, Record, Route, SeedBase, SeedError, base_of, deferred,
    partial_next_step, partial_refusal, route,
};

#[test]
fn only_a_folder_with_no_seed_falls_back_to_the_copy() {
    let base = || {
        Ok(SeedBase {
            head: "h".into(),
            index: "i".into(),
            work: "w".into(),
            stash: None,
            stash_known: false,
        })
    };
    let none = || Err(SeedError::new("seed.no_previous", "no record"));
    assert!(matches!(route(base(), true, true), Route::Seed(_)));
    assert!(matches!(route(base(), true, false), Route::Seed(_)));
    // A seeded folder on a machine without the export: update it, never the copy.
    assert!(matches!(route(base(), false, true), Route::Outdated));
    assert!(matches!(route(base(), false, false), Route::Outdated));
    // No seed: the copy with --or-copy, whatever the machine serves.
    assert!(matches!(route(none(), false, true), Route::Copy));
    assert!(matches!(route(none(), true, true), Route::Copy));
    assert!(
        matches!(route(none(), true, false), Route::Fail(error) if error.code == "seed.no_previous")
    );
    let other = Err(SeedError::new("sync_failed", "x"));
    assert!(matches!(route(other, true, true), Route::Fail(error) if error.code == "sync_failed"));
}

fn seed(machine: Option<&str>) -> Record {
    Record {
        mode: Kept::Seed,
        machine: machine.map(str::to_owned),
        url: None,
        head: Some("h".into()),
        index: Some("i".into()),
        work: Some("w".into()),
        stash: None,
        stash_known: true,
        filling: None,
        hop: None,
        snapshot: None,
        promoted: None,
    }
}

#[test]
fn the_record_is_the_base_only_for_a_seed_to_the_same_machine() {
    let base = base_of(Some(&seed(Some("m"))), Some("m")).unwrap();
    assert_eq!((base.head.as_str(), base.index.as_str(), base.work.as_str()), ("h", "i", "w"));
    assert!(base_of(Some(&seed(None)), Some("m")).is_ok(), "an unknown machine");
    for (kept, why) in [
        (None, "no record"),
        (Some(seed(Some("other"))), "another machine"),
        (Some(Record { mode: Kept::Copy, ..seed(Some("m")) }), "a copy"),
        (Some(Record { work: None, ..seed(Some("m")) }), "incomplete"),
    ] {
        let error = base_of(kept.as_ref(), Some("m")).unwrap_err();
        assert_eq!(error.code, "seed.no_previous", "{why}");
    }
}

/// Bring Back's first pass leaves a projected folder to the frozen pass, which frees the
/// projection only once its edits landed here: a Retry finds it again.
#[test]
fn the_first_pass_leaves_a_projected_folder_to_the_frozen_pass() {
    let line = deferred(&Base::RecordOrCopy, || true).expect("a projected folder waits");
    assert_eq!(line["ok"], true);
    assert_eq!(line["deferred"], true);
    assert_eq!(line["mode"], "projection");
    assert!(
        deferred(&Base::RecordOrCopy, || false).is_none(),
        "a seeded or copied folder pulls now"
    );
    assert!(deferred(&Base::Record, || panic!("only --or-copy asks")).is_none());
}

/// RFD 0206: Bring Back Local refuses a partial folder, naming the next step and why: a chat
/// there resumes the copy while its source is here, or with no record to say it was ever here.
#[test]
fn a_partial_folder_is_refused_with_its_next_step() {
    let dir = tempfile::tempdir().unwrap();
    let error = partial_refusal(dir.path(), "/m/widget", "source_missing");
    assert_eq!(error.code, PARTIAL_FOLDER);
    assert!(error.message.contains("source_missing"), "{}", error.message);
    assert!(error.message.contains("Start a chat there again"), "{}", error.message);
    let gone = dir.path().join("gone");
    let untracked = partial_next_step(false, &gone, "/m/widget", "source_missing");
    assert!(untracked.contains("Start a chat there again"), "{untracked}");
}

/// RFD 0206 option 3: a partial folder whose source on this Mac is gone for good comes back into a
/// new folder, so the refusal names that fetch and its target instead of a resume that cannot run.
#[test]
fn a_partial_folder_whose_source_is_gone_comes_back_into_a_new_folder() {
    let dir = tempfile::tempdir().unwrap();
    let gone = dir.path().join("widget");
    let words = partial_next_step(true, &gone, "/m/widget", "source_missing");
    assert!(words.contains("cmux link seed fetch --adopt"), "{words}");
    assert!(words.contains(&format!("'{}' '/m/widget'", gone.display())), "{words}");
    assert!(!words.contains("Start a chat there again"), "{words}");
    // Another reason is no promotion: the copy resumes.
    let other = partial_next_step(true, &gone, "/m/widget", "something_else");
    assert!(other.contains("Start a chat there again"), "{other}");
}
