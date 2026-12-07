use super::*;
use base64::Engine as _;
use std::cell::Cell;
use std::sync::atomic::{AtomicUsize, Ordering};

/// `run_reporting` with no login report: what each warm, claim and ready test asks.
pub(super) fn run(
    flags: &Flags,
    state: &Path,
    now_ms: u64,
    stdin: &mut dyn std::io::BufRead,
    transport: Transport<'_>,
) -> Option<Value> {
    run_reporting(flags, state, now_ms, stdin, transport, &|_, _, _, _| {})
}

const MACHINE: &str = "vm_0123456789abcdefghij";
const TEAM: &str = "team_0123456789abcdef0123";

fn flags(request: &str) -> Flags {
    Flags::parse(&["--request".to_string(), request.to_string()]).unwrap()
}

/// An install token whose `team` claim is `team` (none: no claim).
fn install(team: Option<&str>) -> String {
    let claims = team
        .map_or_else(|| json!({"sub": "user_a"}), |team| json!({"sub": "user_a", "team": team}));
    let payload = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(claims.to_string());
    format!("eyJhbGciOiJFUzI1NiJ9.{payload}.sig")
}

fn stdin(team: Option<&str>) -> String {
    format!("tok\n{}\n", install(team))
}

/// The platform's answer as it sends it (SpareWarmRoute.ts): the warm's object under `value`.
fn owner(_: &Request, _: &str, _: &str) -> Result<Value, PlatformCallError> {
    Ok(
        json!({"ok": true, "value": {"machine": MACHINE, "warm_until": 1_600_000, "vm_kind": "owner"}}),
    )
}

#[test]
fn a_team_warm_targets_its_copy_at_the_install_tokens_team() {
    let dir = tempfile::tempdir().unwrap();
    let transport = |request: &Request, credential: &str, team: &str| {
        assert_eq!((request.account.as_str(), credential, team), ("user_a", "tok", TEAM));
        Ok(json!({"machine": MACHINE, "warm_until": 1_600_000, "vm_kind": "owner",
            "carrier": {"ticket": "v2.secret"}}))
    };
    let answer = run(
        &flags(r#"{"account":"user_a"}"#),
        dir.path(),
        1_000_000,
        &mut stdin(Some(TEAM)).as_bytes(),
        &transport,
    )
    .unwrap();
    assert_eq!(
        answer,
        json!({"ok": true, "machine": MACHINE, "warm_until": 1_600_000, "team": TEAM, "fresh": true,
            "vm_kind": "owner", "copy": {"machine": MACHINE, "account": "user_a", "team": TEAM}})
    );
    assert!(!answer.to_string().contains("secret"));
}

#[test]
fn a_team_lookup_failure_refuses_the_warm_and_copies_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let calls = Cell::new(0_usize);
    let transport = |request: &Request, credential: &str, team: &str| {
        calls.set(calls.get().saturating_add(1));
        owner(request, credential, team)
    };
    // No team claim, a team that is not a backend id, no install token at all: never sent as personal.
    for input in [
        stdin(None),
        stdin(Some("8d0c3f7e-team-uuid")),
        "tok\n".to_string(),
        "tok\nnot-a-jwt\n".into(),
    ] {
        let answer = run(
            &flags(r#"{"account":"user_a"}"#),
            dir.path(),
            1,
            &mut input.as_bytes(),
            &transport,
        )
        .unwrap();
        assert_eq!(
            (answer["ok"].clone(), answer["error_code"].clone()),
            (json!(false), json!(TEAM_UNRESOLVED))
        );
        assert!(answer.get("copy").is_none() && answer.get("machine").is_none());
    }
    assert_eq!(calls.get(), 0);
}

#[test]
fn a_personal_warm_is_its_personal_team_and_a_guest_gets_no_copy() {
    let dir = tempfile::tempdir().unwrap();
    // The personal install token names the person's own backend team: the platform's personal scope.
    let personal = "team_ffffffffffffffffffff";
    let warm = |kind: &'static str, now| {
        let transport = move |_: &Request, _: &str, team: &str| {
            assert_eq!(team, personal);
            Ok(json!({"machine": MACHINE, "warm_until": 9_000_000, "vm_kind": kind}))
        };
        run(
            &flags(r#"{"account":"user_a"}"#),
            dir.path(),
            now,
            &mut stdin(Some(personal)).as_bytes(),
            &transport,
        )
        .unwrap()
    };
    let first = warm("owner", 1_000_000);
    assert_eq!(first["copy"], json!({"machine": MACHINE, "account": "user_a", "team": personal}));
    let guest = run(
        &flags(r#"{"account":"user_b"}"#),
        dir.path(),
        1_000_000,
        &mut stdin(Some(personal)).as_bytes(),
        &|_: &Request, _: &str, _: &str| {
            Ok(json!({"machine": MACHINE, "warm_until": 9_000_000, "vm_kind": "team"}))
        },
    )
    .unwrap();
    assert_eq!((guest["fresh"].clone(), guest.get("copy")), (json!(false), None));
    assert_eq!(guest["in_flight"], true);
    let active = read(dir.path()).copies;
    assert_eq!(active.len(), 1);
    assert_eq!(active[0].account, "user_a");
    // Within the gap the record answers: no call, no second copy.
    let again = warm("owner", 1_060_000);
    assert_eq!((again["fresh"].clone(), again.get("copy")), (json!(false), None));
    // Past the gap the platform is asked again (it extends the same warm).
    assert_eq!(warm("owner", 1_200_000)["fresh"], json!(true));
}

#[test]
fn concurrent_warms_take_the_lock_and_only_one_is_fresh() {
    let dir = tempfile::tempdir().unwrap();
    let calls = AtomicUsize::new(0);
    let transport = |request: &Request, credential: &str, team: &str| {
        calls.fetch_add(1, Ordering::SeqCst);
        // Long enough that every other thread reaches the lock while this call runs.
        std::thread::sleep(std::time::Duration::from_millis(50));
        owner(request, credential, team)
    };
    let answers: Vec<Value> = std::thread::scope(|scope| {
        let handles: Vec<_> = (0..8)
            .map(|_| {
                scope.spawn(|| {
                    run(
                        &flags(r#"{"account":"user_a"}"#),
                        dir.path(),
                        1_000_000,
                        &mut stdin(Some(TEAM)).as_bytes(),
                        &transport,
                    )
                    .unwrap()
                })
            })
            .collect();
        handles.into_iter().map(|handle| handle.join().unwrap()).collect()
    });
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert_eq!(answers.iter().filter(|answer| answer["fresh"] == json!(true)).count(), 1);
    assert_eq!(answers.iter().filter(|answer| answer.get("copy").is_some()).count(), 1);
}

#[test]
fn a_lock_that_cannot_be_taken_refuses_before_the_platform_call() {
    let dir = tempfile::tempdir().unwrap();
    // The state folder is a file: no lock file can be made there.
    let state = dir.path().join("state");
    std::fs::write(&state, b"").unwrap();
    let calls = Cell::new(0_usize);
    let transport = |request: &Request, credential: &str, team: &str| {
        calls.set(calls.get().saturating_add(1));
        owner(request, credential, team)
    };
    let answer = run(
        &flags(r#"{"account":"user_a"}"#),
        &state,
        1,
        &mut stdin(Some(TEAM)).as_bytes(),
        &transport,
    )
    .unwrap();
    assert_eq!(answer["error_code"], json!(THROTTLE_UNAVAILABLE));
    assert!(answer.get("copy").is_none());
    assert_eq!(calls.get(), 0);
}

#[test]
fn a_warm_reads_the_spare_from_the_platforms_wrapped_answer_and_from_a_bare_one() {
    for body in [
        json!({"ok": true, "value": {"machine": MACHINE, "warm_until": 1_600_000, "vm_kind": "owner"}}),
        json!({"machine": MACHINE, "warm_until": 1_600_000, "vm_kind": "owner"}),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let transport = move |_: &Request, _: &str, _: &str| Ok(body.clone());
        let answer = run(
            &flags(r#"{"account":"user_a"}"#),
            dir.path(),
            1,
            &mut stdin(Some(TEAM)).as_bytes(),
            &transport,
        )
        .unwrap();
        assert_eq!(
            (answer["machine"].clone(), answer["fresh"].clone(), answer["vm_kind"].clone()),
            (json!(MACHINE), json!(true), json!("owner"))
        );
        assert_eq!(answer["warm_until"], json!(1_600_000));
        assert_eq!(answer["copy"]["machine"], json!(MACHINE));
    }
}

#[test]
fn no_spare_is_no_copy_and_a_refusal_keeps_its_code() {
    let input = stdin(Some(TEAM));
    let warm =
        |request: &str,
         input: &str,
         transport: &dyn Fn(&Request, &str, &str) -> Result<Value, PlatformCallError>| {
            let dir = tempfile::tempdir().unwrap();
            run(&flags(request), dir.path(), 1, &mut input.as_bytes(), transport).unwrap()
        };
    let none = |_: &Request, _: &str, _: &str| Ok(json!({"machine": null, "reason": "spare.none"}));
    assert_eq!(
        warm(r#"{"account":"u"}"#, &input, &none),
        json!({"ok": true, "machine": null, "fresh": false, "reason": "spare.none"})
    );
    // The platform's own shape: the reason and what it said about the pool come through.
    let wrapped = |_: &Request, _: &str, _: &str| {
        Ok(
            json!({"ok": true, "value": {"machine": null, "reason": "no_plan", "why": "plan", "spares": 0}}),
        )
    };
    assert_eq!(
        warm(r#"{"account":"u"}"#, &input, &wrapped),
        json!({"ok": true, "machine": null, "fresh": false, "reason": "no_plan", "why": "plan", "spares": 0})
    );
    let refused_ = |_: &Request, _: &str, _: &str| {
        Err(PlatformCallError::Status { status: 403, code: "auth.forbidden", facts: None })
    };
    let answer = warm(r#"{"account":"u"}"#, &input, &refused_);
    assert_eq!(
        (answer["ok"].clone(), answer["error_code"].clone()),
        (json!(false), json!("auth.forbidden"))
    );
    assert_eq!(warm(r#"{"account":""}"#, &input, &none)["error_code"], json!("bad_request"));
    assert_eq!(warm(r#"{"account":"u"}"#, "", &none)["error_code"], json!("unauthorized"));
}

#[test]
fn errors_are_attempts_the_gap_throttles() {
    let answer: Result<Value, PlatformCallError> =
        Err(PlatformCallError::Status { status: 503, code: "owner.unreachable", facts: None });
    let dir = tempfile::tempdir().unwrap();
    let calls = Cell::new(0_usize);
    let transport = |_: &Request, _: &str, _: &str| {
        calls.set(calls.get().saturating_add(1));
        answer.clone()
    };
    let warm = |now| {
        run(
            &flags(r#"{"account":"user_a"}"#),
            dir.path(),
            now,
            &mut stdin(Some(TEAM)).as_bytes(),
            &transport,
        )
        .unwrap()
    };
    let first = warm(1_000_000);
    assert!(first.get("copy").is_none());
    // Every activation within the gap replays the attempt: no platform call.
    for now in [1_010_000, 1_060_000, 1_110_000] {
        let again = warm(now);
        assert_eq!(again["throttled"], json!(true));
        assert_eq!((again["ok"].clone(), again.get("copy")), (first["ok"].clone(), None));
    }
    assert_eq!(calls.get(), 1);
    // Past the gap the platform is asked again.
    assert!(warm(1_130_000).get("throttled").is_none());
    assert_eq!(calls.get(), 2);
}

#[test]
fn an_abandoned_copy_is_answered_again_within_the_gap() {
    let dir = tempfile::tempdir().unwrap();
    let calls = Cell::new(0_usize);
    let transport = |request: &Request, credential: &str, team: &str| {
        calls.set(calls.get().saturating_add(1));
        owner(request, credential, team)
    };
    let call = |request: &str, now| {
        run(&flags(request), dir.path(), now, &mut stdin(Some(TEAM)).as_bytes(), &transport)
            .unwrap()
    };
    let warm = |now| call(r#"{"account":"user_a"}"#, now);
    assert!(warm(1_000_000).get("copy").is_some());
    // The App's copy was abandoned (an account switch mid-copy).
    let abandoned = format!(r#"{{"account":"user_a","abandoned":"{MACHINE}"}}"#);
    assert_eq!(call(&abandoned, 1_010_000), json!({"ok": true, "abandoned": true}));
    // Within the gap: fresh again with its copy, from the record, with no platform call.
    let again = warm(1_020_000);
    assert_eq!(
        (again["fresh"].clone(), again["copy"]["machine"].clone()),
        (json!(true), json!(MACHINE))
    );
    assert_eq!(calls.get(), 1);
    // Handed out again: the next warm in the gap copies nothing, and still says the spare is the person's own.
    let replayed = warm(1_030_000);
    assert_eq!(
        (replayed["fresh"].clone(), replayed["vm_kind"].clone()),
        (json!(false), json!("owner"))
    );
    assert!(warm(1_040_000).get("copy").is_none());
    // Another machine's abandon is not this warm's.
    let other = r#"{"account":"user_a","abandoned":"vm_ffffffffffffffffffff"}"#;
    assert_eq!(call(other, 1_050_000)["abandoned"], json!(false));
    assert_eq!(warm(1_060_000)["fresh"], json!(false));
}

#[test]
fn the_warm_and_the_reservation_resolve_the_same_team() {
    use super::super::reservations::{self, Action, Call};
    // A team account's install token names its team; a personal one names the person's own team.
    for team in [TEAM, "team_ffffffffffffffffffff"] {
        let dir = tempfile::tempdir().unwrap();
        let warmed = std::cell::RefCell::new(None::<String>);
        let warm = |request: &Request, credential: &str, used: &str| {
            *warmed.borrow_mut() = Some(used.to_string());
            owner(request, credential, used)
        };
        let answer = run(
            &flags(r#"{"account":"user_a"}"#),
            dir.path(),
            1_000_000,
            &mut stdin(Some(team)).as_bytes(),
            &warm,
        )
        .unwrap();
        let reserved = std::cell::RefCell::new(None::<Option<String>>);
        let reserve = |call: &Call, _: &str| {
            *reserved.borrow_mut() = Some(call.team.clone());
            Ok(json!({"leaseId": "lease-1", "machine": MACHINE, "expiresAt": 1}))
        };
        let compose = r#"{"composeKey":"0b6f4e2a-6d55-4c8e-9a43-1f2e3d4c5b6a"}"#;
        let reply = reservations::run_with(
            &flags(compose),
            Action::Reserve,
            &mut stdin(Some(team)).as_bytes(),
            &reserve,
        )
        .unwrap();
        assert_eq!(reply["ok"], json!(true), "{reply}");
        // One rule, one team: the spare warmed is the one the reservation claims, and the copy targets it.
        assert_eq!(warmed.borrow().as_deref(), Some(team));
        assert_eq!(*reserved.borrow(), Some(Some(team.to_string())));
        assert_eq!(answer["copy"]["team"], json!(team));
    }
    // The throttle record stays per account and team: another team's warm is its own.
    let dir = tempfile::tempdir().unwrap();
    let calls = Cell::new(0_usize);
    let transport = |request: &Request, credential: &str, team: &str| {
        calls.set(calls.get().saturating_add(1));
        owner(request, credential, team)
    };
    for team in [TEAM, "team_ffffffffffffffffffff", TEAM] {
        run(
            &flags(r#"{"account":"user_a"}"#),
            dir.path(),
            1_000_000,
            &mut stdin(Some(team)).as_bytes(),
            &transport,
        )
        .unwrap();
    }
    assert_eq!(calls.get(), 2);
}

#[test]
fn a_claude_start_during_a_pending_warm_waits_for_its_copy() {
    let dir = tempfile::tempdir().unwrap();
    let during = Cell::new(false);
    let transport = |request: &Request, credential: &str, team: &str| {
        // While the platform call runs, the machine is not known yet: a Claude start onto any machine waits.
        during.set(copy_in_flight(dir.path(), MACHINE, 1_000_000));
        owner(request, credential, team)
    };
    let call = |request: &str, now| {
        run(&flags(request), dir.path(), now, &mut stdin(Some(TEAM)).as_bytes(), &transport)
            .unwrap()
    };
    assert!(call(r#"{"account":"user_a"}"#, 1_000_000).get("copy").is_some());
    assert!(during.get());
    // The copy runs: a start onto that machine waits, one onto another machine does not.
    assert!(copy_in_flight(dir.path(), MACHINE, 1_000_500));
    assert!(!copy_in_flight(dir.path(), "vm_ffffffffffffffffffff", 1_000_500));
    assert_eq!(
        wait_copy(dir.path(), MACHINE, "codex", &|| 1_000_500, &|| panic!("codex never waits")),
        json!({"ok": true, "waited": false})
    );
    // The start waits until the App reports the copy finished.
    let finished = format!(r#"{{"account":"user_a","finished":"{MACHINE}"}}"#);
    let pauses = Cell::new(0_usize);
    let waited = wait_copy(dir.path(), MACHINE, "claude", &|| 1_000_600, &|| {
        pauses.set(pauses.get().saturating_add(1));
        assert_eq!(call(&finished, 1_000_600)["finished"], json!(true));
    });
    assert_eq!((waited, pauses.get()), (json!({"ok": true, "waited": true}), 1));
    assert!(!copy_in_flight(dir.path(), MACHINE, 1_000_700));
}

#[test]
fn a_warm_that_copies_nothing_leaves_no_copy_in_flight_and_a_stale_one_expires() {
    let dir = tempfile::tempdir().unwrap();
    let guest = |_: &Request, _: &str, _: &str| {
        Ok(json!({"machine": MACHINE, "warm_until": 9_000_000, "vm_kind": "team"}))
    };
    let answer = run(
        &flags(r#"{"account":"user_a"}"#),
        dir.path(),
        1_000_000,
        &mut stdin(Some(TEAM)).as_bytes(),
        &guest,
    )
    .unwrap();
    assert!(answer.get("copy").is_none());
    assert!(!copy_in_flight(dir.path(), MACHINE, 1_000_100));
    // An App that never reports its copy (it quit mid-copy) holds starts only until the copy's budget.
    let dir2 = tempfile::tempdir().unwrap();
    run(
        &flags(r#"{"account":"user_a"}"#),
        dir2.path(),
        1_000_000,
        &mut stdin(Some(TEAM)).as_bytes(),
        &owner,
    )
    .unwrap();
    assert!(copy_in_flight(dir2.path(), MACHINE, 1_000_100));
    assert!(!copy_in_flight(dir2.path(), MACHINE, 1_000_000 + COPY_BUDGET_MS));
    let ticks = Cell::new(1_000_100_u64);
    let waited = wait_copy(dir2.path(), MACHINE, "claude", &|| ticks.get(), &|| {
        ticks.set(ticks.get().saturating_add(10_000));
    });
    assert_eq!(waited["waited"], json!(true));
    assert!(ticks.get() <= 1_000_100 + WAIT_COPY_MS + 10_000);
}

const OTHER: &str = "vm_ffffffffffffffffffff";

/// `{"account":"user_a","claimed":M}`: a reserve or a claim answered machine M.
fn claimed(machine: &str) -> String {
    format!(r#"{{"account":"user_a","claimed":"{machine}"}}"#)
}

fn no_call(_: &Request, _: &str, _: &str) -> Result<Value, PlatformCallError> {
    panic!("a claimed machine's copy makes no platform call")
}

#[test]
fn a_late_copy_completion_cannot_finish_a_newer_warm_attempt() {
    let dir = tempfile::tempdir().unwrap();
    let call = |mut request: Value, now| {
        request["scope"] = serde_json::to_value(scope()).unwrap();
        request["currentScope"] = request["scope"].clone();
        run(
            &flags(&request.to_string()),
            dir.path(),
            now,
            &mut stdin(Some(TEAM)).as_bytes(),
            &no_call,
        )
        .unwrap()
    };
    let first = call(json!({"account": "user_a", "claimed": MACHINE}), 1_000_000);
    let generation = first["copy"]["generation"].clone();
    call(json!({"account": "user_a", "abandoned": MACHINE, "generation": generation}), 1_000_100);
    let second = call(json!({"account": "user_a", "claimed": MACHINE}), 1_000_200);
    assert_ne!(generation, second["copy"]["generation"]);
    call(json!({"account": "user_a", "installed": MACHINE, "generation": generation}), 1_000_300);
    assert!(copy_in_flight(dir.path(), MACHINE, 1_000_400));
    assert_eq!(
        receipt_scoped(dir.path(), "user_a", MACHINE, "claude", Some(&scope()), 1_000_400)["installed"],
        false
    );
}

#[test]
fn an_unsolicited_install_completion_is_not_a_receipt() {
    let dir = tempfile::tempdir().unwrap();
    let request = json!({"account": "user_a", "installed": MACHINE});
    run(
        &flags(&request.to_string()),
        dir.path(),
        1_000_000,
        &mut stdin(Some(TEAM)).as_bytes(),
        &no_call,
    )
    .unwrap();
    assert_eq!(receipt(dir.path(), "user_a", MACHINE, "claude", 1_000_100)["installed"], false);
}

#[test]
fn a_claimed_machine_gets_its_own_copy_once_and_no_platform_call() {
    let dir = tempfile::tempdir().unwrap();
    let call = |request: &str, now| {
        run(&flags(request), dir.path(), now, &mut stdin(Some(TEAM)).as_bytes(), &no_call).unwrap()
    };
    let first = call(&claimed(MACHINE), 1_000_000);
    assert_eq!(
        first,
        json!({"ok": true, "machine": MACHINE, "team": TEAM, "fresh": true,
            "copy": {"machine": MACHINE, "account": "user_a", "team": TEAM}})
    );
    // The claim's install finds that copy in flight and waits on it instead of starting its own.
    assert!(copy_in_flight(dir.path(), MACHINE, 1_000_100));
    assert!(!copy_in_flight(dir.path(), OTHER, 1_000_100));
    // The reserve answered M, then the send's bind answers M again: still one copy.
    let again = call(&claimed(MACHINE), 1_000_200);
    assert_eq!((again["fresh"].clone(), again.get("copy")), (json!(false), None));
    assert_eq!(again["in_flight"], json!(true));
    let finished = format!(r#"{{"account":"user_a","finished":"{MACHINE}"}}"#);
    assert_eq!(call(&finished, 1_000_300)["finished"], json!(true));
    assert!(!copy_in_flight(dir.path(), MACHINE, 1_000_400));
    let after = call(&claimed(MACHINE), 1_000_500);
    assert_eq!((after.get("copy"), after["in_flight"].clone()), (None, json!(false)));
    // An abandoned copy (account switch) is copied again on the next claim.
    let abandoned = format!(r#"{{"account":"user_a","abandoned":"{MACHINE}"}}"#);
    assert_eq!(call(&abandoned, 1_000_600)["abandoned"], json!(false));
    assert!(call(&claimed(MACHINE), 1_000_700).get("copy").is_none());
    // Another machine is its own copy, even within the gap.
    assert_eq!(call(&claimed(OTHER), 1_000_800)["copy"]["machine"], json!(OTHER));
}

#[test]
fn a_claimed_machine_is_checked_and_needs_the_team() {
    let dir = tempfile::tempdir().unwrap();
    let call = |request: &str, input: &str| {
        run(&flags(request), dir.path(), 1, &mut input.as_bytes(), &no_call).unwrap()
    };
    for bad in ["vm_short", "not-a-machine", "", "vm_0123456789ABCDEFGHIJ"] {
        assert_eq!(call(&claimed(bad), &stdin(Some(TEAM)))["error_code"], json!("bad_request"));
    }
    let answer = call(&claimed(MACHINE), &stdin(None));
    assert_eq!(answer["error_code"], json!(TEAM_UNRESOLVED));
    assert!(answer.get("copy").is_none());
}

#[test]
fn a_reserve_that_wins_the_race_still_gets_the_copy_and_the_warm_none_is_not_the_end() {
    // Cause 2: the reserve claimed the spare first, so the warm found none and replays that.
    let dir = tempfile::tempdir().unwrap();
    let none = |_: &Request, _: &str, _: &str| Ok(json!({"machine": null, "reason": "spare.none"}));
    let call = |request: &str, now, transport: Transport<'_>| {
        run(&flags(request), dir.path(), now, &mut stdin(Some(TEAM)).as_bytes(), transport).unwrap()
    };
    assert!(call(r#"{"account":"user_a"}"#, 1_000_000, &none).get("copy").is_none());
    // The reserve's answer names M: its copy goes out, keyed by M, with no platform call.
    let reserved = call(&claimed(MACHINE), 1_000_100, &no_call);
    assert_eq!(reserved["copy"]["machine"], json!(MACHINE));
    // The send's start onto M waits for that copy, then reads "machine login cached".
    let finished = format!(r#"{{"account":"user_a","finished":"{MACHINE}"}}"#);
    let pauses = Cell::new(0_usize);
    let waited = wait_copy(dir.path(), MACHINE, "claude", &|| 1_000_200, &|| {
        pauses.set(pauses.get().saturating_add(1));
        assert_eq!(call(&finished, 1_000_200, &no_call)["finished"], json!(true));
    });
    assert_eq!((waited, pauses.get()), (json!({"ok": true, "waited": true}), 1));
}

#[test]
fn a_warm_and_a_reserve_racing_for_one_spare_copy_it_once() {
    // Cause 2, the other order: the warm resumes M while the reserve answers M at the same moment.
    let dir = tempfile::tempdir().unwrap();
    let transport = |request: &Request, credential: &str, team: &str| {
        std::thread::sleep(std::time::Duration::from_millis(50));
        owner(request, credential, team)
    };
    let answers: Vec<Value> = std::thread::scope(|scope| {
        let warm = scope.spawn(|| {
            run(
                &flags(r#"{"account":"user_a"}"#),
                dir.path(),
                1_000_000,
                &mut stdin(Some(TEAM)).as_bytes(),
                &transport,
            )
            .unwrap()
        });
        std::thread::sleep(std::time::Duration::from_millis(10));
        let reserve = scope.spawn(|| {
            run(
                &flags(&claimed(MACHINE)),
                dir.path(),
                1_000_010,
                &mut stdin(Some(TEAM)).as_bytes(),
                &no_call,
            )
            .unwrap()
        });
        vec![warm.join().unwrap(), reserve.join().unwrap()]
    });
    let copies = answers.iter().filter(|answer| answer.get("copy").is_some()).count();
    assert_eq!(copies, 1, "{answers:?}");
    assert!(copy_in_flight(dir.path(), MACHINE, 1_000_100));
}

#[test]
fn a_second_compose_in_the_gap_warms_the_next_spare_not_the_claimed_one() {
    // Cause 4: the throttle keyed on account and team answered `fresh: false` for a spare a chat took.
    let dir = tempfile::tempdir().unwrap();
    let calls = Cell::new(0_usize);
    let transport = |_: &Request, _: &str, _: &str| {
        let machine = if calls.get() == 0 { MACHINE } else { OTHER };
        calls.set(calls.get().saturating_add(1));
        Ok(json!({"machine": machine, "warm_until": 9_000_000, "vm_kind": "owner"}))
    };
    let call = |request: &str, now| {
        run(&flags(request), dir.path(), now, &mut stdin(Some(TEAM)).as_bytes(), &transport)
            .unwrap()
    };
    let warm = |now| call(r#"{"account":"user_a"}"#, now);
    assert_eq!(warm(1_000_000)["copy"]["machine"], json!(MACHINE));
    // The first chat claims M: the warm's copy onto M is the one it gets, no second copy.
    assert!(call(&claimed(MACHINE), 1_010_000).get("copy").is_none());
    // A second compose within the gap: M is taken, so the warm asks again and copies onto the next spare.
    let second = warm(1_020_000);
    assert_eq!(
        (second["fresh"].clone(), second["copy"]["machine"].clone()),
        (json!(true), json!(OTHER))
    );
    assert_eq!(calls.get(), 2);
    // Within the gap again, the unclaimed record answers as before.
    assert_eq!(warm(1_030_000)["fresh"], json!(false));
    assert_eq!(calls.get(), 2);
}

#[test]
fn a_warm_that_answers_a_machine_a_reserve_already_copies_onto_gives_no_second_copy() {
    let dir = tempfile::tempdir().unwrap();
    let call = |request: &str, transport: Transport<'_>| {
        run(&flags(request), dir.path(), 1_000_000, &mut stdin(Some(TEAM)).as_bytes(), transport)
            .unwrap()
    };
    assert!(call(&claimed(MACHINE), &no_call).get("copy").is_some());
    let warm = call(r#"{"account":"user_a"}"#, &owner);
    assert_eq!((warm["machine"].clone(), warm.get("copy")), (json!(MACHINE), None));
}

fn scope() -> ReceiptScope {
    ReceiptScope {
        platform: "https://staging.example".into(),
        team: TEAM.into(),
        install: "inst_a".into(),
        credential: "fingerprint-a".into(),
    }
}

fn scoped_call(dir: &Path, mut request: Value, now: u64, scope: &ReceiptScope) -> Value {
    request["scope"] = serde_json::to_value(scope).unwrap();
    request["currentScope"] = request["scope"].clone();
    run(&flags(&request.to_string()), dir, now, &mut stdin(Some(TEAM)).as_bytes(), &owner).unwrap()
}

#[test]
fn installed_and_verified_warms_are_scoped_receipts() {
    for outcome in ["installed", "verified"] {
        let dir = tempfile::tempdir().unwrap();
        let scope = scope();
        let first = scoped_call(dir.path(), json!({"account":"user_a"}), 1_000_000, &scope);
        let generation = first["copy"]["generation"].clone();
        let proof = |account, machine, provider, scope: &ReceiptScope, now| {
            receipt_scoped(dir.path(), account, machine, provider, Some(scope), now)["installed"]
                == true
        };
        assert!(!proof("user_a", MACHINE, "claude", &scope, 1_000_100));
        let mut end = json!({"account":"user_a", "generation":generation});
        end[outcome] = json!(MACHINE);
        assert_eq!(scoped_call(dir.path(), end, 1_000_200, &scope)["finished"], true);
        assert!(proof("user_a", MACHINE, "claude", &scope, 1_000_300));
        assert!(!proof("user_b", MACHINE, "claude", &scope, 1_000_300));
        assert!(!proof("user_a", "vm_ffffffffffffffffffff", "claude", &scope, 1_000_300));
        assert!(!proof("user_a", MACHINE, "codex", &scope, 1_000_300));
        assert!(!proof("user_a", MACHINE, "claude", &scope, 1_000_199));
        assert!(!proof("user_a", MACHINE, "claude", &scope, 1_000_200 + RECEIPT_MS));
        for changed in [
            ReceiptScope { platform: "https://production.example".into(), ..scope.clone() },
            ReceiptScope { team: "team_other".into(), ..scope.clone() },
            ReceiptScope { install: "inst_rebound".into(), ..scope.clone() },
            ReceiptScope { credential: "rotated".into(), ..scope.clone() },
        ] {
            assert!(!proof("user_a", MACHINE, "claude", &changed, 1_000_300));
        }
        assert_eq!(receipt(dir.path(), "user_a", MACHINE, "claude", 1_000_300)["installed"], false);
    }
}

#[test]
fn a_new_attempt_invalidates_proof_even_when_it_fails_or_never_finishes() {
    for outcome in ["finished", "abandoned", "lost"] {
        let dir = tempfile::tempdir().unwrap();
        let scope = scope();
        let first = scoped_call(dir.path(), json!({"account":"user_a"}), 1_000_000, &scope);
        scoped_call(
            dir.path(),
            json!({"account":"user_a", "installed":MACHINE,
            "generation":first["copy"]["generation"]}),
            1_000_100,
            &scope,
        );
        assert_eq!(
            receipt_scoped(dir.path(), "user_a", MACHINE, "claude", Some(&scope), 1_000_200)["installed"],
            true
        );
        let second = scoped_call(dir.path(), json!({"account":"user_a"}), 1_130_000, &scope);
        assert!(second.get("copy").is_some());
        if outcome != "lost" {
            let mut end = json!({"account":"user_a", "generation":second["copy"]["generation"]});
            end[outcome] = json!(MACHINE);
            scoped_call(dir.path(), end, 1_130_100, &scope);
        }
        assert_eq!(
            receipt_scoped(
                dir.path(),
                "user_a",
                MACHINE,
                "claude",
                Some(&scope),
                1_130_000 + COPY_BUDGET_MS
            )["installed"],
            false
        );
    }
}

#[test]
fn credential_rotation_during_copy_cannot_mint_a_receipt() {
    let dir = tempfile::tempdir().unwrap();
    let scope = scope();
    let first = scoped_call(dir.path(), json!({"account":"user_a"}), 1_000_000, &scope);
    let request = json!({"account":"user_a", "installed":MACHINE,
        "generation":first["copy"]["generation"], "scope":scope,
        "currentScope":ReceiptScope { credential:"rotated".into(), ..scope.clone() }});
    let end = run(
        &flags(&request.to_string()),
        dir.path(),
        1_000_100,
        &mut stdin(Some(TEAM)).as_bytes(),
        &no_call,
    )
    .unwrap();
    assert_eq!(end["finished"], true);
    assert!(!copy_in_flight(dir.path(), MACHINE, 1_000_200));
    assert_eq!(
        receipt_scoped(dir.path(), "user_a", MACHINE, "claude", Some(&scope), 1_000_200)["installed"],
        false
    );
}

#[test]
fn a_scoped_receipt_question_goes_through_the_cli_without_guest_or_platform_io() {
    let dir = tempfile::tempdir().unwrap();
    let scope = scope();
    let at = now_ms();
    let first = scoped_call(dir.path(), json!({"account":"user_a"}), at, &scope);
    // owner's fixture expires before real now; a claimed registration has no platform dependency.
    let first = if first.get("copy").is_some() {
        first
    } else {
        scoped_call(dir.path(), json!({"account":"user_a", "claimed":MACHINE}), at, &scope)
    };
    scoped_call(
        dir.path(),
        json!({"account":"user_a", "verified":MACHINE,
        "generation":first["copy"]["generation"]}),
        at,
        &scope,
    );
    let ask = json!({"account":"user_a", "scope":scope,
        "loginReceipt":{"machine":MACHINE,"provider":"claude"}});
    assert_eq!(
        cli("warm-spare", &flags(&ask.to_string()), &dir.path().join("ledger.json")),
        Some(json!({"ok":true,"installed":true}))
    );
}

#[test]
fn a_changed_scope_waits_for_the_existing_guest_writer() {
    for claimed in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let original = scope();
        let changed = ReceiptScope { credential: "rotated".into(), ..original.clone() };
        let first = scoped_call(dir.path(), json!({"account":"user_a"}), 1_000_000, &original);
        let mut request = json!({"account":"user_a"});
        if claimed {
            request["claimed"] = json!(MACHINE);
        }
        let waiting = scoped_call(dir.path(), request, 1_000_100, &changed);
        assert!(waiting.get("copy").is_none());
        assert_eq!(waiting["in_flight"], true);
        assert_eq!(read(dir.path()).copies.len(), 1);
        scoped_call(
            dir.path(),
            json!({"account":"user_a", "finished":MACHINE,
            "generation":first["copy"]["generation"]}),
            1_000_200,
            &original,
        );
        let next = scoped_call(
            dir.path(),
            json!({"account":"user_a", "claimed":MACHINE}),
            1_000_300,
            &changed,
        );
        assert!(next.get("copy").is_some());
        assert_ne!(next["copy"]["generation"], first["copy"]["generation"]);
    }
}

/// Leo's NIGHTLY, hourly app-chat probe, 13 of 13 spare hits on 2026-11-15/16: the App names its
/// active team (the shared company team) in the scope, while its install token, minted with no team,
/// names the person's personal team, where the spare, its claim and its copy are. Every installed
/// copy was refused as a receipt, so each claimed start read the machine's login again
/// (`login.machine` p50 1.4 s). The scope's team is the install token's own.
#[test]
fn a_receipt_scoped_by_the_active_team_counts_in_the_install_tokens_team() {
    let dir = tempfile::tempdir().unwrap();
    let scope = ReceiptScope {
        team: "team_aaaaaaaaaaaaaaaaaaaa".into(),
        install: install(Some(TEAM)),
        ..scope()
    };
    let claim =
        scoped_call(dir.path(), json!({"account":"user_a", "claimed":MACHINE}), 1_000_000, &scope);
    let generation = claim["copy"]["generation"].clone();
    assert!(generation.is_string(), "the claim hands the App a copy: {claim}");
    let end = scoped_call(
        dir.path(),
        json!({"account":"user_a", "installed":MACHINE, "generation":generation}),
        1_000_100,
        &scope,
    );
    assert_eq!(end["finished"], true);
    assert_eq!(
        receipt_scoped(dir.path(), "user_a", MACHINE, "claude", Some(&scope), 1_000_200)["installed"],
        true
    );
}

/// The scope's team comes from its own install token, so a token minted for another team than the
/// one the warm runs in (stdin's) still mints no receipt.
#[test]
fn a_scope_whose_install_token_names_another_team_mints_no_receipt() {
    let dir = tempfile::tempdir().unwrap();
    let scope = ReceiptScope {
        team: TEAM.into(),
        install: install(Some("team_ffffffffffffffffffff")),
        ..scope()
    };
    let claim =
        scoped_call(dir.path(), json!({"account":"user_a", "claimed":MACHINE}), 1_000_000, &scope);
    let end = scoped_call(
        dir.path(),
        json!({"account":"user_a", "installed":MACHINE,
            "generation":claim["copy"]["generation"]}),
        1_000_100,
        &scope,
    );
    assert_eq!(end["finished"], true);
    assert_eq!(
        receipt_scoped(dir.path(), "user_a", MACHINE, "claude", Some(&scope), 1_000_200)["installed"],
        false
    );
}

const _: () = assert!(NONE_GAP_MS < WARM_GAP_MS && NONE_GAP_MS <= 15_000);

/// Burst 43951741299: a warm that found no spare replayed that answer for the whole 120 s gap, so a
/// 290 s wait asked the platform about three times while the claim, asking fresh, took a ready spare
/// in 7 of 9 claims. A "no spare" is replayed only for NONE_GAP_MS: a spare that turns ready after it
/// is named by the next warm past that, never hidden for the error gap.
#[test]
fn no_spare_then_a_ready_spare_is_named_by_the_next_warm() {
    let dir = tempfile::tempdir().unwrap();
    let calls = Cell::new(0_usize);
    let ready_at = 1_015_000;
    let now_of = Cell::new(0_u64);
    let transport = |_: &Request, _: &str, _: &str| {
        calls.set(calls.get().saturating_add(1));
        Ok(if now_of.get() >= ready_at {
            json!({"machine": MACHINE, "warm_until": 1_600_000, "vm_kind": "owner"})
        } else {
            json!({"machine": null, "reason": "spare.none"})
        })
    };
    let warm = |now: u64| {
        now_of.set(now);
        run(
            &flags(r#"{"account":"user_a"}"#),
            dir.path(),
            now,
            &mut stdin(Some(TEAM)).as_bytes(),
            &transport,
        )
        .unwrap()
    };
    assert_eq!(warm(1_000_000)["machine"], json!(null));
    // Within NONE_GAP_MS a burst of activations is one platform call.
    let again = warm(1_000_000 + NONE_GAP_MS - 1);
    assert_eq!((again["machine"].clone(), again["throttled"].clone()), (json!(null), json!(true)));
    assert_eq!(calls.get(), 1);
    // The spare turned ready at 1_015_000: the next warm (well inside the old 120 s gap) names it.
    let named = warm(ready_at);
    assert_eq!(named["machine"], json!(MACHINE));
    assert!(named.get("throttled").is_none());
    assert_eq!(calls.get(), 2);
}

/// A cloud.spare.ready for the pair ends the "no spare" replay at once: the next warm asks the
/// platform even inside NONE_GAP_MS. A failure's replay is not a "no spare" and stays.
#[test]
fn a_ready_event_clears_the_no_spare_replay_but_not_an_errors() {
    let dir = tempfile::tempdir().unwrap();
    let calls = Cell::new(0_usize);
    let spare = Cell::new(false);
    let transport = |_: &Request, _: &str, _: &str| {
        calls.set(calls.get().saturating_add(1));
        Ok(if spare.get() {
            json!({"machine": MACHINE, "warm_until": 1_600_000, "vm_kind": "owner"})
        } else {
            json!({"machine": null, "reason": "spare.none"})
        })
    };
    let ask = |request: &str, now: u64| {
        run(&flags(request), dir.path(), now, &mut stdin(Some(TEAM)).as_bytes(), &transport)
            .unwrap()
    };
    assert_eq!(ask(r#"{"account":"user_a"}"#, 1_000_000)["machine"], json!(null));
    spare.set(true);
    ask(&format!(r#"{{"account":"user_a","ready":"{MACHINE}"}}"#), 1_001_000);
    let named = ask(r#"{"account":"user_a"}"#, 1_002_000);
    assert_eq!(named["machine"], json!(MACHINE));
    assert_eq!(calls.get(), 2);

    let dir = tempfile::tempdir().unwrap();
    let calls = Cell::new(0_usize);
    let down = |_: &Request, _: &str, _: &str| {
        calls.set(calls.get().saturating_add(1));
        Err(PlatformCallError::Status { status: 503, code: "owner.unreachable", facts: None })
    };
    let ask = |request: &str, now: u64| {
        run(&flags(request), dir.path(), now, &mut stdin(Some(TEAM)).as_bytes(), &down).unwrap()
    };
    ask(r#"{"account":"user_a"}"#, 1_000_000);
    ask(&format!(r#"{{"account":"user_a","ready":"{MACHINE}"}}"#), 1_001_000);
    let replay = ask(r#"{"account":"user_a"}"#, 1_002_000);
    assert_eq!((replay["ok"].clone(), replay["throttled"].clone()), (json!(false), json!(true)));
    assert_eq!(calls.get(), 1);
}

/// The platform names [`MACHINE`] once, then [`OTHER`] (the next spare).
fn spare_then_other(
    calls: &Cell<usize>,
) -> impl Fn(&Request, &str, &str) -> Result<Value, PlatformCallError> + '_ {
    move |_: &Request, _: &str, _: &str| {
        let machine = if calls.get() == 0 { MACHINE } else { OTHER };
        calls.set(calls.get().saturating_add(1));
        Ok(json!({"machine": machine, "warm_until": 9_000_000, "vm_kind": "owner"}))
    }
}

/// Production probe, 2026-11-19: 5 of 13 claimed starts paid `approvals.key` (about 4.5 s) because
/// a warm within the gap replayed the machine the previous chat had just claimed. No caller sends
/// `claimed: M` any more; the start's own pin in the start-chat ledger is the claim.
#[test]
fn a_warm_in_the_gap_never_replays_the_machine_a_start_pinned() {
    let dir = tempfile::tempdir().unwrap();
    let calls = Cell::new(0_usize);
    let transport = spare_then_other(&calls);
    let warm = |now| {
        let input = stdin(Some(TEAM));
        run(&flags(r#"{"account":"user_a"}"#), dir.path(), now, &mut input.as_bytes(), &transport)
            .unwrap()
    };
    assert_eq!(warm(1_000_000)["machine"], json!(MACHINE));
    // Unclaimed, the record answers within the gap with no platform call.
    assert_eq!((warm(1_010_000)["machine"].clone(), calls.get()), (json!(MACHINE), 1));
    // The chat's start takes M: the App's create, pinned to the send (`start-chat pin`).
    let ledger = dir.path().join(ledger::FILE);
    let key = "0000000a-0000-4000-8000-000000000001";
    assert_eq!(super::super::pin(&ledger, key, "user_a/", MACHINE, None)["ok"], json!(true));
    // A warm 60 s later, within the gap: M is taken, so the platform is asked and names the next spare.
    let next = warm(1_060_000);
    assert_eq!((next["machine"].clone(), next["fresh"].clone()), (json!(OTHER), json!(true)));
    assert_eq!(next["copy"]["machine"], json!(OTHER));
    assert_eq!(calls.get(), 2);
    // That next spare is replayed as before.
    assert_eq!((warm(1_070_000)["machine"].clone(), calls.get()), (json!(OTHER), 2));
}

#[test]
fn a_warm_in_the_gap_never_replays_the_machine_a_reservation_bound() {
    use super::super::reservations::Call;
    let dir = tempfile::tempdir().unwrap();
    let calls = Cell::new(0_usize);
    let transport = spare_then_other(&calls);
    let warm = |now| {
        let input = stdin(Some(TEAM));
        run(&flags(r#"{"account":"user_a"}"#), dir.path(), now, &mut input.as_bytes(), &transport)
            .unwrap()
    };
    assert_eq!(warm(1_000_000)["machine"], json!(MACHINE));
    // The send binds its compose reservation, which the platform answers with the warmed spare.
    let request = json!({"key": "0000000a-0000-4000-8000-000000000002", "account": "user_a/",
        "loaded": false, "reservation_key": "0000000a-0000-4000-8000-000000000003",
        "credential_on_stdin": true})
    .to_string();
    let bind = |_: &Call, _: &str| Ok(json!({"leaseId": "lease-1", "machine": MACHINE}));
    let never_ensure = |_: &super::super::Ensure, _: &str| panic!("no project");
    let plan = super::super::plan_with_calls(
        &dir.path().join(ledger::FILE),
        &request,
        &mut format!("tok\n{}\n", install(Some(TEAM))).as_bytes(),
        &never_ensure,
        &bind,
    );
    assert_eq!(plan["machine"], json!(MACHINE), "{plan}");
    let next = warm(1_090_000);
    assert_eq!((next["machine"].clone(), next["fresh"].clone()), (json!(OTHER), json!(true)));
    assert_eq!(calls.get(), 2);
}

#[test]
fn an_unreadable_start_ledger_takes_nothing_and_the_warm_still_replays() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join(ledger::FILE), b"{not a ledger").unwrap();
    let warm = |now| {
        let input = stdin(Some(TEAM));
        run(&flags(r#"{"account":"user_a"}"#), dir.path(), now, &mut input.as_bytes(), &owner)
            .unwrap()
    };
    assert_eq!(warm(1_000_000)["fresh"], json!(true));
    let replay = warm(1_010_000);
    assert_eq!(
        (replay["fresh"].clone(), replay["machine"].clone()),
        (json!(false), json!(MACHINE))
    );
    // Nothing was moved aside: the start's own locked read still finds the file as it is.
    assert!(dir.path().join(ledger::FILE).exists());
}

#[test]
fn a_reserve_marks_its_spare_claimed_so_a_warm_in_the_gap_asks_again() {
    // 2026-12-01 14:19Z: an app relaunched seconds after its reserve took M; the next run's warm replayed M
    // from this record, and the App keyed, linked and dialed a spare its own reserve could never get.
    let dir = tempfile::tempdir().unwrap();
    let calls = Cell::new(0_usize);
    let transport = |_: &Request, _: &str, _: &str| {
        let machine = if calls.get() == 0 { MACHINE } else { OTHER };
        calls.set(calls.get().saturating_add(1));
        Ok(json!({"machine": machine, "warm_until": 9_000_000, "vm_kind": "owner"}))
    };
    let warm = |now| {
        run(
            &flags(r#"{"account":"user_a"}"#),
            dir.path(),
            now,
            &mut stdin(Some(TEAM)).as_bytes(),
            &transport,
        )
        .unwrap()
    };
    assert_eq!(warm(1_000_000)["machine"], json!(MACHINE));
    // Within the gap, before any reserve: the record answers M again, no platform call.
    assert_eq!(warm(1_005_000)["machine"], json!(MACHINE));
    assert_eq!(calls.get(), 1);
    // A reserve (this run or a relaunched one) takes M.
    mark_reserved(dir.path(), MACHINE);
    // The next warm within the gap asks the platform, which names the next spare.
    let next = warm(1_010_000);
    assert_eq!(next["machine"], json!(OTHER));
    assert_eq!(calls.get(), 2);
}

#[test]
fn marking_a_machine_no_warm_named_writes_nothing() {
    let dir = tempfile::tempdir().unwrap();
    mark_reserved(dir.path(), MACHINE);
    assert!(!dir.path().join("spare-warm.json").exists());
}
