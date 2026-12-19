//! `GitHubAppLease`'s rules, pinned to the Swift behaviour (`GitHubAppLeaseTests` vectors).

use cmux_home_rules::call;
use cmux_home_rules::cloud::gh_lease::*;
use serde_json::{Value, json};

const PROJECT: &str = "9790718f-14cd-4f7e-824d-eaf527a82b82";
const USER: &str = "0b6c2f1e-8d0a-4a51-9a4e-5f3c7d1e2a90";
const STACK_TEAM: &str = "4c1d9e7a-2b3f-4e68-8a0c-6d5e9f1b3a27";

fn op(name: &str, request: Value) -> Value {
    call(&format!("cloud.{name}"), &request).expect(name)
}

fn b64url(bytes: &[u8]) -> String {
    const A: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::new();
    for chunk in bytes.chunks(3) {
        let n =
            chunk.iter().enumerate().fold(0u32, |acc, (i, &b)| acc | (b as u32) << (16 - 8 * i));
        for i in 0..=chunk.len() {
            out.push(A[(n >> (18 - 6 * i) & 63) as usize] as char);
        }
    }
    out
}

fn token(payload: Value) -> String {
    format!("h.{}.s", b64url(payload.to_string().as_bytes()))
}

#[test]
fn a_lend_names_the_team_by_its_cmux_id_never_its_stack_id() {
    let shared = backend_team(PROJECT, Some(USER), Some(STACK_TEAM), false);
    assert_eq!(shared.as_deref(), Some("team_18b8d7083ab4a1e6dd3e"));
    assert_eq!(
        backend_team(PROJECT, Some(USER), None, false).as_deref(),
        Some("team_249f328cf8ed89fd792e")
    );
    assert_eq!(backend_team(PROJECT, Some(USER), Some(STACK_TEAM), true), shared);
    assert_eq!(backend_team(PROJECT, Some(USER), None, true), None);
    assert_eq!(backend_team(PROJECT, None, Some(STACK_TEAM), false), None);
    // The Stack team id is hashed as given (Swift does not lower-case it here).
    assert_ne!(backend_team(PROJECT, Some(USER), Some(&STACK_TEAM.to_uppercase()), false), shared);
    assert_eq!(
        op("gh_lease_backend_team", json!({"stackProjectId": PROJECT, "userId": USER})),
        json!({"team": "team_249f328cf8ed89fd792e"})
    );
    assert_eq!(
        op("gh_lease_backend_team", json!({"stackProjectId": PROJECT})),
        json!({"team": null})
    );
}

#[test]
fn the_first_account_seen_counts_even_signed_out() {
    let mut last: Option<Value> = None;
    let mut changed = |user: Option<&str>, team: Option<&str>| {
        let reply =
            op("gh_lease_account_changed", json!({"last": last, "user": user, "team": team}));
        last = Some(reply["last"].clone());
        reply["changed"].as_bool().unwrap()
    };
    assert!(changed(None, None), "a signed-out launch clears a kept lease");
    assert!(!changed(None, None));
    assert!(changed(Some(USER), Some("team_249f328cf8ed89fd792e")));
    assert!(!changed(Some(USER), Some("team_249f328cf8ed89fd792e")));
    assert!(changed(Some(USER), Some("team_18b8d7083ab4a1e6dd3e")));
    assert!(changed(None, None));
}

#[test]
fn claims_read_sub_and_team_as_swift_does() {
    let t = token(json!({"sub": "u1", "team": "team_1", "exp": 5}));
    assert_eq!(claims(&t), Claims { user: Some("u1".into()), team: Some("team_1".into()) });
    // An empty claim stays empty; a non-string one is none.
    assert_eq!(
        claims(&token(json!({"sub": "", "team": 3}))),
        Claims { user: Some(String::new()), team: None }
    );
    // Not three non-empty parts (Swift's split drops empty ones), or no JSON object: nothing.
    assert_eq!(claims("a.b"), Claims::default());
    assert_eq!(claims(&format!("{t}.x")), Claims::default());
    assert_eq!(claims(&format!("{t}.")), claims(&t), "a trailing dot is an empty part");
    assert_eq!(claims(&format!(".{t}")), claims(&t));
    assert_eq!(claims(&token(json!(["sub"]))), Claims::default());
    assert_eq!(claims("h.!!!.s"), Claims::default());
    assert_eq!(op("gh_lease_claims", json!({"token": t})), json!({"user": "u1", "team": "team_1"}));
}

#[test]
fn a_token_is_lent_only_for_its_own_user_and_team() {
    let t = token(json!({"sub": "u1", "team": "team_1"}));
    assert!(token_fits(&t, "u1", "team_1"));
    assert!(!token_fits(&t, "u2", "team_1"));
    assert!(!token_fits(&t, "u1", "team_2"));
    assert!(own_token_serves(&t, "team_1"));
    assert!(!own_token_serves(&t, "team_2"));
    assert_eq!(
        op("gh_lease_own_token", json!({"token": t, "team": "team_1"})),
        json!({"serves": true})
    );
    assert_eq!(
        op("gh_lease_token_fits", json!({"token": t, "user": "u1"})),
        json!({"fits": false})
    );
}

#[test]
fn renewal_and_retry_waits() {
    let now = 1_700_000_000_000.0;
    // Renew 90 s before expiry, at most every 300 s, at least 10 s apart.
    assert_eq!(renew_wait_secs(1_700_000_200_000, now), 110.0);
    assert_eq!(renew_wait_secs(1_700_003_600_000, now), 300.0);
    assert_eq!(renew_wait_secs(1_700_000_050_000, now), 10.0);
    assert_eq!((0..6).map(retry_delay_secs).collect::<Vec<_>>(), [5, 15, 60, 300, 300, 300]);
    assert_eq!(
        op("gh_lease_retry_delay", json!({"failures": 1})),
        json!({"waitSecs": 15.0, "failures": 2})
    );
    let exp = token(json!({"exp": 1_700_000_600u64}));
    assert_eq!(expires_at_ms(&exp, now), 1_700_000_600_000);
    assert_eq!(expires_at_ms("x", now), cmux_home_rules::cloud::lease::fallback_expiry(now));
}

#[test]
fn the_seq_only_grows() {
    assert_eq!(account_seq(5, 1_000.0), 1_000);
    assert_eq!(account_seq(5_000, 1_000.0), 5_001);
    assert_eq!(stale_seq(10, Some(40)), 41, "the daemon held a later seq");
    assert_eq!(stale_seq(10, Some(3)), 11);
    assert_eq!(stale_seq(10, None), 11);
    assert_eq!(op("gh_lease_stale_seq", json!({"seq": 10, "held": 40})), json!({"seq": 41}));
    let rules = op("gh_lease_rules", json!({}));
    assert_eq!(rules["takeTries"], json!(2));
    assert_eq!(rules["retryDelaysSecs"], json!([5, 15, 60, 300]));
}
