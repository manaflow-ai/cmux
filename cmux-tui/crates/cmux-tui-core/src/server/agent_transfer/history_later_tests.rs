use serde_json::{Value, json};

use super::*;
use crate::server::agent_transfer::{
    AGENT_TRANSFER_HISTORY_LATER_CAPABILITY, AGENT_TRANSFER_PREFLIGHT_CAPABILITY,
};
use crate::server::native_owner;

#[test]
fn auto_enable_skips_small_non_forked_chats() {
    let policy = HistoryLaterPolicy::resolve(None, None);
    assert_eq!(policy, HistoryLaterPolicy::Auto);
    assert_eq!(policy.keep_turns(Some(&json!({"historyBytes": 0, "forkSeq": 0}))), None);
    assert_eq!(policy.keep_turns(Some(&json!({"historyBytes": 4096}))), None);
    assert_eq!(
        policy.keep_turns(Some(
            &json!({"historyBytes": AUTO_HISTORY_LATER_BYTES - 1, "forkSeq": null})
        )),
        None
    );
    assert_eq!(policy.keep_turns(None), None);
}

#[test]
fn auto_enable_triggers_for_large_chats_at_or_above_4_mib() {
    let policy = HistoryLaterPolicy::resolve(None, None);
    assert_eq!(
        policy.keep_turns(Some(&json!({"historyBytes": AUTO_HISTORY_LATER_BYTES, "forkSeq": 0}))),
        Some(AUTO_HISTORY_LATER_KEEP_TURNS)
    );
    assert_eq!(
        policy.keep_turns(Some(&json!({"historyBytes": 1_900_000_000u64}))),
        Some(AUTO_HISTORY_LATER_KEEP_TURNS)
    );
}

#[test]
fn auto_enable_triggers_for_forked_chats_even_with_small_local_events() {
    let policy = HistoryLaterPolicy::resolve(None, None);
    assert_eq!(
        policy.keep_turns(Some(&json!({"historyBytes": 1024, "forkSeq": 1}))),
        Some(AUTO_HISTORY_LATER_KEEP_TURNS)
    );
    assert_eq!(
        policy.keep_turns(Some(&json!({"historyBytes": 0, "forkSeq": 42}))),
        Some(AUTO_HISTORY_LATER_KEEP_TURNS)
    );
}

#[test]
fn env_override_disables_or_overrides_keep_turns_and_flag_wins() {
    let large_fork = json!({"historyBytes": 100u64 << 20, "forkSeq": 42});
    let small_chat = json!({"historyBytes": 512, "forkSeq": 0});

    for off in ["0", " 0\n", "false", "FALSE", "False", "off", "OFF", "Off", "yes"] {
        let policy = HistoryLaterPolicy::resolve(None, Some(off));
        assert_eq!(policy, HistoryLaterPolicy::Disabled, "env={off:?}");
        assert_eq!(policy.keep_turns(Some(&large_fork)), None, "env={off:?}");
    }

    // Empty/whitespace env falls back to Auto.
    for empty in ["", "   "] {
        let policy = HistoryLaterPolicy::resolve(None, Some(empty));
        assert_eq!(policy, HistoryLaterPolicy::Auto, "env={empty:?}");
        assert_eq!(policy.keep_turns(Some(&large_fork)), Some(AUTO_HISTORY_LATER_KEEP_TURNS));
        assert_eq!(policy.keep_turns(Some(&small_chat)), None);
    }

    // Positive numeric env overrides keep_turns even for small chats.
    assert_eq!(HistoryLaterPolicy::resolve(None, Some("8")).keep_turns(Some(&small_chat)), Some(8));
    assert_eq!(
        HistoryLaterPolicy::resolve(None, Some(" 3\n")).keep_turns(Some(&small_chat)),
        Some(3)
    );

    // Explicit CLI flag beats env in both directions.
    assert_eq!(
        HistoryLaterPolicy::resolve(Some(2), Some("9")).keep_turns(Some(&small_chat)),
        Some(2)
    );
    assert_eq!(HistoryLaterPolicy::resolve(Some(0), Some("9")).keep_turns(Some(&large_fork)), None);
    assert_eq!(
        HistoryLaterPolicy::resolve(Some(6), Some("0")).keep_turns(Some(&small_chat)),
        Some(6)
    );
}

#[test]
fn info_keys_forward_history_bytes_and_fork_seq_alongside_preflight_fields() {
    for key in ["harness", "family", "ownershipEpoch", "manifestEnv", "historyBytes", "forkSeq"] {
        assert!(INFO_KEYS.contains(&key), "missing info key {key}");
    }
}

#[test]
fn stage_finish_failure_removes_stage_entry_without_leaking() {
    let mux = Mux::new_for_test("hl-stage-cleanup", crate::SurfaceOptions::default());
    let later = &mux.agent_transfers.history_later;
    lock(&later.stages).insert("stg_fail".into(), Stage { touched: Instant::now() });
    assert!(later.holds_stage("stg_fail"));

    let fail_call = |_method: &str, _params: Value, _timeout: Duration| -> Result<Value, Failure> {
        Err(Failure::Acpmux("transfer.stage: unsupported".into()))
    };
    let result = run(&mux, &fail_call, Prepared::StageFinish { stage_id: "stg_fail".into() });
    assert!(result.is_err());
    assert!(
        !later.holds_stage("stg_fail"),
        "a failed stage_finish must remove stage_id from daemon state"
    );
}

#[test]
fn history_ready_returns_false_when_acpmux_lacks_capability_or_errors() {
    let mux = Mux::new_for_test("hl-ready", crate::SurfaceOptions::default());
    let old_acpmux = |_m: &str, _p: Value, _t: Duration| -> Result<Value, Failure> {
        Ok(json!({"capabilities": ["transfer-precopy-v1"]}))
    };
    let Ok(ans) = run(&mux, &old_acpmux, Prepared::Ready) else {
        panic!("expected ready reply");
    };
    assert_eq!(ans, json!({"history_later": false}));

    let failing_acpmux = |_m: &str, _p: Value, _t: Duration| -> Result<Value, Failure> {
        Err(Failure::Acpmux("method not found".into()))
    };
    let Ok(ans) = run(&mux, &failing_acpmux, Prepared::Ready) else {
        panic!("expected ready fallback reply");
    };
    assert_eq!(ans, json!({"history_later": false}));
}

#[test]
fn native_owner_link_carries_history_later_and_preflight_capabilities_and_verbs() {
    assert!(native_owner::carries(AGENT_TRANSFER_HISTORY_LATER_CAPABILITY));
    assert!(native_owner::carries(AGENT_TRANSFER_PREFLIGHT_CAPABILITY));
    for verb in [
        "agent-transfer-history-ready",
        "agent-transfer-prepare",
        "agent-transfer-stage",
        "agent-transfer-stage-finish",
        "agent-transfer-history-have",
        "agent-transfer-history-export",
        "agent-transfer-history",
    ] {
        assert!(native_owner::commands().contains(&verb), "native_owner missing {verb}");
    }
}
