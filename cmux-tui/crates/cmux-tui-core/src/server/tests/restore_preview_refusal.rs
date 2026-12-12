//! A restore preview this daemon does not give answers with its reason
//! (`journal_checkpoint/boundary.rs`, `RestorePreviewRefused`).

use super::*;
use crate::journal_checkpoint::{RestorePreviewRefused, RestoreReducer};

fn row(reducer_version: u32) -> crate::JournalCheckpoint {
    crate::JournalCheckpoint {
        checkpoint_id: "checkpoint_refused".into(),
        source_sequence: 7,
        reducer_version,
        state: json!({"boundary":true}),
        content_refs: vec![],
        sha256: "00".repeat(32),
        created_at_ms: 1,
    }
}

/// A checkpoint a newer build wrote: the client reads which versions this build reads and the
/// two ways on, where the build from before boundary rows answered only "journal operation
/// failed" and kept "unsupported checkpoint reducer version N" in its own log.
#[test]
fn a_refused_restore_preview_answers_with_its_reason() {
    let refused = RestoreReducer::new(&row(3)).err().expect("version 3 is not read");
    assert!(refused.downcast_ref::<RestorePreviewRefused>().is_some());
    let answer = journal_extension_error("session.journal.restore.preview", refused);
    assert_eq!(answer.code, "operation.failed");
    assert!(!answer.retryable);
    assert_eq!(answer.details["operation"], "session.journal.restore.preview");
    let reason = answer.details["reason"].as_str().unwrap_or_default();
    for said in [
        "checkpoint checkpoint_refused has reducer version 3",
        "this cmux reads versions 1 and 2",
        "Preview it with that cmux",
        "session.journal.checkpoint.create",
    ] {
        assert!(reason.contains(said), "{said:?} is not in {reason:?}");
    }

    // The control: the older build's untyped text is answered without it.
    let older = anyhow::anyhow!("unsupported checkpoint reducer version 2");
    let answer = journal_extension_error("session.journal.restore.preview", older);
    assert_eq!(answer.code, "operation.failed");
    assert_eq!(answer.details["reason"], "journal operation failed");
}
