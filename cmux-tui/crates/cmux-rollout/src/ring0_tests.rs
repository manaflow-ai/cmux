use crate::{RING0_MAX, Ring0, Rollout, ring0_id};

const BUILD: &str = "0123456789abcdef0123456789abcdef01234567";
const OURS: &str = "team_ours0000000000000000";
const THEIRS: &str = "team_theirs00000000000000";

fn ours() -> Ring0 {
    Ring0(vec![ring0_id(OURS)])
}

fn hosts(n: usize) -> Vec<String> {
    (0..n).map(|i| format!("{i:032x}")).collect()
}

#[test]
fn ids_are_short_hashes_never_the_team() {
    let id = ring0_id(OURS);
    assert_eq!(id.len(), 16);
    assert!(!id.contains("team"));
    assert_eq!(id, ring0_id(OURS), "stable");
    assert_ne!(id, ring0_id(THEIRS));
    // Fixed vector: a change here moves ring 0 off every published channel file.
    assert_eq!(ring0_id("team_a"), PINNED);
}

const PINNED: &str = "ee3ea283e7d70fce";

#[test]
fn ring0_takes_at_any_pct_and_others_wait() {
    let ring = ours();
    for h in hosts(300) {
        assert!(ring.takes(Rollout { pct: 0 }, Some(OURS), Some(&h), BUILD), "ring 0 at 0%");
        assert!(ring.held_back(Rollout { pct: 0 }, Some(OURS), Some(&h), BUILD).is_none());
        assert!(!ring.takes(Rollout { pct: 0 }, Some(THEIRS), Some(&h), BUILD), "customer at 0%");
        assert!(!ring.takes(Rollout { pct: 0 }, None, Some(&h), BUILD), "no team at 0%");
        let why = ring.held_back(Rollout { pct: 0 }, Some(THEIRS), Some(&h), BUILD).unwrap();
        assert!(why.contains("ring 0 only"), "{why}");
        assert!(ring.takes(Rollout::FULL, Some(THEIRS), Some(&h), BUILD), "everyone at 100%");
        // Above 0 a customer follows its bucket exactly as without a ring 0.
        let r = Rollout { pct: 10 };
        assert_eq!(ring.takes(r, Some(THEIRS), Some(&h), BUILD), r.takes(Some(&h), BUILD));
    }
}

#[test]
fn absent_ring0_is_the_pct_gate_alone() {
    #[derive(serde::Deserialize)]
    struct Channel {
        #[serde(default)]
        ring0: Ring0,
    }
    let c: Channel = serde_json::from_str(r#"{"commit":"x"}"#).unwrap();
    assert_eq!(c.ring0, Ring0::default());
    assert!(!c.ring0.includes(Some(OURS)));
    for h in hosts(100) {
        let r = Rollout { pct: 50 };
        assert_eq!(c.ring0.takes(r, Some(OURS), Some(&h), BUILD), r.takes(Some(&h), BUILD));
        assert_eq!(c.ring0.held_back(r, Some(OURS), Some(&h), BUILD), r.held_back(Some(&h), BUILD));
    }
    let c: Channel =
        serde_json::from_str(&format!(r#"{{"ring0":["{}"]}}"#, ring0_id(OURS))).unwrap();
    assert!(c.ring0.includes(Some(OURS)));
}

#[test]
fn checked_refuses_bad_entries_and_too_many() {
    assert!(ours().checked().is_ok());
    assert!(Ring0::default().checked().is_ok());
    assert!(Ring0(vec![OURS.to_owned()]).checked().is_err(), "a raw team id");
    assert!(Ring0(vec!["ABCDEF0123456789".to_owned()]).checked().is_err(), "upper case");
    assert!(Ring0(vec!["abc".to_owned()]).checked().is_err(), "short");
    let many: Vec<String> = (0..=RING0_MAX).map(|i| ring0_id(&format!("team_{i}"))).collect();
    assert!(Ring0(many).checked().is_err());
    assert!(!Ring0::default().includes(Some("")));
}
