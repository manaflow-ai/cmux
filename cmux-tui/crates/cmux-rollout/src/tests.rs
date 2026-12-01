use super::*;

const BUILD: &str = "0123456789abcdef0123456789abcdef01234567";

fn hosts(n: usize) -> Vec<String> {
    (0..n).map(|i| format!("{i:032x}")).collect()
}

#[test]
fn absent_field_is_every_host() {
    let r: Rollout = serde_json::from_str("{}").unwrap();
    assert_eq!(r, Rollout::FULL);
    #[derive(serde::Deserialize)]
    struct Channel {
        #[serde(default)]
        rollout: Rollout,
    }
    let c: Channel = serde_json::from_str(r#"{"commit":"x"}"#).unwrap();
    assert_eq!(c.rollout.pct, 100);
    assert!(c.rollout.takes(None, BUILD));
    assert!(c.rollout.takes(Some("h"), BUILD));
}

#[test]
fn pct_boundaries() {
    for h in hosts(500) {
        assert!(!Rollout::at(0).takes(Some(&h), BUILD), "0% takes no host");
        assert!(Rollout::at(100).takes(Some(&h), BUILD), "100% takes every host");
        let b = bucket(&h, BUILD);
        assert!(b < 100);
        assert!(Rollout::at(b + 1).takes(Some(&h), BUILD), "pct one above the bucket takes it");
        assert!(!Rollout::at(b).takes(Some(&h), BUILD), "pct equal to the bucket does not");
    }
}

#[test]
fn out_of_range_pct_is_refused() {
    assert!(Rollout::at(101).checked().is_err());
    assert!(Rollout::at(100).checked().is_ok());
    assert!(Rollout::at(0).checked().is_ok());
    assert!(serde_json::from_str::<Rollout>(r#"{"pct":300}"#).is_err());
}

#[test]
fn stable_across_runs_and_known_values() {
    // Fixed vectors: a change to the hash moves every host's bucket, which re-stages a live
    // rollout. Change these only together with DOMAIN's version.
    assert_eq!(bucket("host-a", BUILD), bucket("host-a", BUILD));
    let pinned: Vec<u8> = ["host-a", "host-b", "host-c"].iter().map(|h| bucket(h, BUILD)).collect();
    assert_eq!(pinned, PINNED);
}

/// `bucket` of host-a, host-b, host-c for BUILD: a change here moves every host's ring.
const PINNED: [u8; 3] = [20, 12, 52];

#[test]
fn shares_are_roughly_the_pct() {
    let all = hosts(10_000);
    for pct in [1u8, 10, 50] {
        let took = all.iter().filter(|h| Rollout::at(pct).takes(Some(h), BUILD)).count();
        let want = 10_000 * pct as usize / 100;
        let slack = want / 5 + 20;
        assert!(took.abs_diff(want) <= slack, "{pct}%: {took} of 10000 took it");
    }
}

#[test]
fn another_build_reshuffles() {
    let all = hosts(1000);
    let other = "fedcba9876543210fedcba9876543210fedcba98";
    let a: Vec<bool> = all.iter().map(|h| Rollout::at(10).takes(Some(h), BUILD)).collect();
    let b: Vec<bool> = all.iter().map(|h| Rollout::at(10).takes(Some(h), other)).collect();
    assert_ne!(a, b, "the same hosts are not the canaries for every build");
}

#[test]
fn a_host_with_no_id_waits_for_full() {
    assert!(!Rollout::at(99).takes(None, BUILD));
    assert!(!Rollout::at(99).takes(Some(""), BUILD));
    assert!(Rollout::at(99).held_back(None, BUILD).unwrap().contains("no id"));
    assert!(Rollout::FULL.held_back(None, BUILD).is_none());
}

#[test]
fn ring_file_text_names_internal_or_else_customer() {
    assert_eq!(Ring::parse(Some("internal\n")), Ring::Internal);
    assert_eq!(Ring::parse(Some("customer")), Ring::Customer);
    assert_eq!(Ring::parse(Some("")), Ring::Customer);
    assert_eq!(Ring::parse(Some("Internal")), Ring::Customer, "unknown text is customer");
    assert_eq!(Ring::parse(None), Ring::Customer, "no file is customer");
    assert_eq!(Ring::read(std::path::Path::new("/nonexistent/cmux/rollout-ring")), Ring::Customer);
}

#[test]
fn an_internal_host_reads_the_internal_share_when_the_file_names_one() {
    let staged: Rollout =
        serde_json::from_str(r#"{"pct":0,"rings":{"internal":{"pct":100}}}"#).unwrap();
    assert_eq!(staged.for_ring(Ring::Internal), Rollout::at(100));
    assert_eq!(staged.for_ring(Ring::Customer), Rollout::at(0));
    let one: Rollout = serde_json::from_str(r#"{"pct":10}"#).unwrap();
    assert_eq!(one.for_ring(Ring::Internal), Rollout::at(10), "no rings: everyone reads pct");
    assert_eq!(one.for_ring(Ring::Customer), Rollout::at(10));
    assert_eq!(serde_json::to_string(&one).unwrap(), r#"{"pct":10}"#, "no rings field written");
}

#[test]
fn an_internal_share_out_of_range_is_refused() {
    let bad: Rollout =
        serde_json::from_str(r#"{"pct":0,"rings":{"internal":{"pct":101}}}"#).unwrap();
    assert!(bad.checked().is_err());
}
