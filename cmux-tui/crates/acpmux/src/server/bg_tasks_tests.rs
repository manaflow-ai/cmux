use super::{Caller, caller_of, scope_for};
use crate::hub::BgScope;
use serde_json::json;

/// A Codex chat's subagents run in threads of their own with no hook that marks them, so a call
/// that names neither a subagent nor a proven lead thread cannot be told from a subagent's: it is
/// no one's, never the lead's (a1435's review, 2026-12-03: a Codex subagent whose CLI could not
/// read the lead's thread id, and every Codex subagent's `bg_stop` tool call, stopped the lead's
/// tasks).
#[test]
fn a_codex_call_that_names_no_caller_is_no_ones() {
    let sub = json!({"callerSubagent": {"id": "019a7c", "type": "codex"}});
    assert_eq!(caller_of(&json!({}), "codex"), Caller::Unknown);
    assert_eq!(caller_of(&json!({"callerLead": false}), "codex"), Caller::Unknown);
    assert_eq!(caller_of(&json!({"callerLead": true}), "codex"), Caller::Lead);
    assert_eq!(
        caller_of(&sub, "codex"),
        Caller::Subagent(json!({"id": "019a7c", "type": "codex"}))
    );
    // A Claude Code subagent is marked by the hook, so no mark is the lead; a client that says it
    // cannot tell is believed in any chat.
    assert_eq!(caller_of(&json!({}), "claude"), Caller::Lead);
    assert_eq!(caller_of(&json!({"callerUnknown": true}), "claude"), Caller::Unknown);
    assert_eq!(
        caller_of(&json!({"callerUnknown": true, "callerLead": true}), "codex"),
        Caller::Unknown
    );
}

#[test]
fn an_unknown_caller_lists_and_stops_no_ones_tasks_and_reads_without_claiming_an_end() {
    let lead = Caller::Lead;
    let sub = Caller::Subagent(json!({"id": "a7", "type": "general-purpose"}));
    assert_eq!(scope_for(&lead, true, false).unwrap(), BgScope::Caller(None));
    assert_eq!(
        scope_for(&sub, true, false).unwrap(),
        BgScope::Caller(Some(json!({"id": "a7", "type": "general-purpose"})))
    );
    let refused = scope_for(&Caller::Unknown, true, false).unwrap_err();
    assert!(refused.message.contains("acpmux bg stop"), "{}", refused.message);
    // Asked wide (`all`, `force_other_owner`) on purpose, and the person: every task.
    assert_eq!(scope_for(&Caller::Unknown, true, true).unwrap(), BgScope::Every);
    assert_eq!(scope_for(&Caller::Unknown, false, false).unwrap(), BgScope::Every);
    assert_eq!(super::output_scope(&Caller::Unknown, true), BgScope::Every);
    assert_eq!(super::output_scope(&lead, true), BgScope::Caller(None));
}
