//! The RFD draft `portable-agents-mcp-compute.md` acceptance rows this slice can prove with the
//! fake executor: create -> exec -> output -> cancel -> release; crash/retry at every write with
//! zero duplicate effects; expired/revoked grants, stale epoch, cross-tenant, wrong principal and
//! out-of-scope repos refused; zero credentials passed through; budget bounded; disposable
//! computers swept on grant expiry while retained ones keep their data.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering};

use cmux_compute_contract::fake::FakeExecutor;
use cmux_compute_contract::{Call, Caller, Grant, JobState, Refusal, Service, parse_call};
use serde_json::json;

const NOW: u64 = 1_000;

fn ledger_path() -> PathBuf {
    static N: AtomicU32 = AtomicU32::new(0);
    let dir = std::env::temp_dir().join(format!(
        "cmux-compute-contract-{}-{}",
        std::process::id(),
        N.fetch_add(1, Ordering::Relaxed)
    ));
    let _ = std::fs::remove_dir_all(&dir);
    dir.join("receipts.jsonl")
}

fn grant() -> Grant {
    Grant {
        grant_id: "g1".into(),
        principal: "agent-a".into(),
        tenant: "team-1".into(),
        repos: vec!["acme/app".into()],
        workspace: "ws-1".into(),
        epoch: 7,
        budget: 120,
        expires_at_ms: 10_000,
        revoked: false,
    }
}

fn caller() -> Caller {
    Caller {
        principal: "agent-a".into(),
        tenant: "team-1".into(),
        grant_id: "g1".into(),
        workspace: "ws-1".into(),
        epoch: 7,
    }
}

fn open(exec: &FakeExecutor, path: &Path) -> Service<FakeExecutor> {
    let mut s = Service::open(exec.clone(), path).expect("open ledger");
    s.set_grant(grant());
    s
}

fn create(vcpu: u32, minutes: u32, retain: bool) -> Call {
    Call::Create { repo: "acme/app".into(), vcpu, minutes, retain }
}

fn id(v: &serde_json::Value, key: &str) -> String {
    v[key].as_str().unwrap_or_else(|| panic!("{key} in {v}")).to_owned()
}

#[test]
fn full_lifecycle_create_exec_output_cancel_release() {
    let exec = FakeExecutor::default();
    let path = ledger_path();
    let mut s = open(&exec, &path);
    let c = caller();

    let made = s.call(&c, &create(4, 10, false), Some("k-create"), NOW).unwrap();
    let compute = id(&made, "compute");
    assert_eq!(s.budget_left("g1"), Some(80));

    let run = Call::Exec { compute: compute.clone(), argv: vec!["cargo".into(), "test".into()] };
    let job = id(&s.call(&c, &run, Some("k-exec"), NOW).unwrap(), "job");
    exec.finish(&job, &"x".repeat(100_000), JobState::Exited(0));

    // Bounded output: the page cap holds whatever limit asks, and cursors walk to the end.
    let mut cursor = 0;
    let mut total = 0;
    loop {
        let page = s
            .call(&c, &Call::Output { job: job.clone(), cursor, limit: Some(u32::MAX) }, None, NOW)
            .unwrap();
        let text = page["text"].as_str().unwrap();
        assert!(text.len() <= cmux_compute_contract::MAX_OUTPUT_PAGE);
        total += text.len();
        cursor = page["next_cursor"].as_u64().unwrap();
        if page["done"] == json!(true) {
            break;
        }
    }
    assert_eq!(total, 100_000);

    let second = Call::Exec { compute: compute.clone(), argv: vec!["sleep".into()] };
    let job2 = id(&s.call(&c, &second, Some("k-exec-2"), NOW).unwrap(), "job");
    s.call(&c, &Call::Cancel { job: job2.clone() }, Some("k-cancel"), NOW).unwrap();
    assert_eq!(exec.state().jobs[&job2].1, JobState::Cancelled);

    let status = s.call(&c, &Call::Status { compute: compute.clone() }, None, NOW).unwrap();
    assert_eq!(status["jobs"].as_array().unwrap().len(), 2);

    s.call(&c, &Call::Release { compute: compute.clone() }, Some("k-release"), NOW).unwrap();
    assert!(exec.state().destroyed.contains(&compute));
    let after = s.call(&c, &Call::Exec { compute, argv: vec!["ls".into()] }, Some("k-late"), NOW);
    assert_eq!(after.unwrap_err(), Refusal::Released);
}

#[test]
fn crash_between_effect_and_receipt_at_every_write_never_doubles() {
    let exec = FakeExecutor::default();
    let path = ledger_path();
    let c = caller();

    // Create: the backend made the computer, the answer was lost, cmux restarted.
    {
        let mut s = open(&exec, &path);
        exec.0.lock().unwrap().fail_after_next_effect = true;
        assert!(matches!(
            s.call(&c, &create(2, 10, false), Some("k1"), NOW),
            Err(Refusal::Executor(_))
        ));
    }
    let mut s = open(&exec, &path);
    let compute = id(&s.call(&c, &create(2, 10, false), Some("k1"), NOW).unwrap(), "compute");
    assert_eq!(exec.state().provisions, 1, "retry reused the first computer");
    assert_eq!(s.budget_left("g1"), Some(100), "budget reserved once");

    // Exec: the same.
    exec.0.lock().unwrap().fail_after_next_effect = true;
    let run = Call::Exec { compute: compute.clone(), argv: vec!["make".into()] };
    assert!(s.call(&c, &run, Some("k2"), NOW).is_err());
    drop(s);
    let mut s = open(&exec, &path);
    let job = id(&s.call(&c, &run, Some("k2"), NOW).unwrap(), "job");
    assert_eq!(exec.state().execs, 1, "retry reused the first job");

    // A retry after a receipt is the same answer, from the ledger, with no executor call.
    let again = s.call(&c, &run, Some("k2"), NOW).unwrap();
    assert_eq!(id(&again, "job"), job);
    assert_eq!(exec.state().execs, 1);

    // The same key for a different call is refused, never silently re-run.
    let other = Call::Exec { compute, argv: vec!["rm".into()] };
    assert_eq!(s.call(&c, &other, Some("k2"), NOW).unwrap_err(), Refusal::IdempotencyConflict);
}

#[test]
fn torn_last_receipt_is_cut_and_the_rest_survive() {
    let exec = FakeExecutor::default();
    let path = ledger_path();
    let c = caller();
    let compute = {
        let mut s = open(&exec, &path);
        id(&s.call(&c, &create(1, 10, false), Some("k1"), NOW).unwrap(), "compute")
    };
    {
        use std::io::Write;
        let mut f = std::fs::OpenOptions::new().append(true).open(&path).unwrap();
        f.write_all(br#"{"kind":"receipt","op_id":"op_tor"#).unwrap();
    }
    let mut s = open(&exec, &path);
    let status = s.call(&c, &Call::Status { compute }, None, NOW).unwrap();
    assert_eq!(status["released"], json!(false));
    assert_eq!(s.budget_left("g1"), Some(110));
}

#[test]
fn every_grant_violation_is_refused_before_any_effect() {
    let exec = FakeExecutor::default();
    let path = ledger_path();
    let mut s = open(&exec, &path);
    let ok = caller();
    let compute = id(&s.call(&ok, &create(1, 1, false), Some("k0"), NOW).unwrap(), "compute");
    let provisions = exec.state().provisions;

    let cases: Vec<(Caller, Refusal)> = vec![
        (Caller { tenant: "team-2".into(), ..ok.clone() }, Refusal::CrossTenant),
        (Caller { principal: "agent-b".into(), ..ok.clone() }, Refusal::WrongPrincipal),
        (Caller { workspace: "ws-9".into(), ..ok.clone() }, Refusal::WrongWorkspace),
        (Caller { epoch: 6, ..ok.clone() }, Refusal::StaleEpoch { current: 7 }),
        (Caller { grant_id: "nope".into(), ..ok.clone() }, Refusal::UnknownGrant),
    ];
    for (who, want) in cases {
        assert_eq!(s.call(&who, &create(1, 1, false), Some("kx"), NOW).unwrap_err(), want);
    }
    let out_of_scope =
        Call::Create { repo: "acme/other".into(), vcpu: 1, minutes: 1, retain: false };
    assert!(matches!(s.call(&ok, &out_of_scope, Some("ky"), NOW), Err(Refusal::RepoOutOfScope(_))));
    assert_eq!(
        s.call(&ok, &create(1, 1, false), None, NOW).unwrap_err(),
        Refusal::NeedsIdempotencyKey
    );

    // A stale writer may still read (a move's old side drains), never write.
    let stale = Caller { epoch: 6, ..ok.clone() };
    assert!(s.call(&stale, &Call::Status { compute: compute.clone() }, None, NOW).is_ok());
    let write = Call::Exec { compute: compute.clone(), argv: vec!["x".into()] };
    assert_eq!(
        s.call(&stale, &write, Some("kz"), NOW).unwrap_err(),
        Refusal::StaleEpoch { current: 7 }
    );

    // Expired, then revoked: nothing, not even reads.
    assert_eq!(
        s.call(&ok, &Call::Status { compute: compute.clone() }, None, 10_000).unwrap_err(),
        Refusal::GrantExpired
    );
    s.set_grant(Grant { revoked: true, ..grant() });
    assert_eq!(
        s.call(&ok, &Call::Status { compute }, None, NOW).unwrap_err(),
        Refusal::GrantRevoked
    );

    assert_eq!(exec.state().provisions, provisions, "no refused call reached the executor");
    assert_eq!(exec.state().execs, 0);
}

#[test]
fn another_grants_computer_is_unknown_not_forbidden() {
    let exec = FakeExecutor::default();
    let path = ledger_path();
    let mut s = open(&exec, &path);
    let compute = id(&s.call(&caller(), &create(1, 1, false), Some("k"), NOW).unwrap(), "compute");
    s.set_grant(Grant { grant_id: "g2".into(), principal: "agent-b".into(), ..grant() });
    let b = Caller { grant_id: "g2".into(), principal: "agent-b".into(), ..caller() };
    assert_eq!(
        s.call(&b, &Call::Status { compute: compute.clone() }, None, NOW).unwrap_err(),
        Refusal::UnknownCompute
    );
    assert_eq!(
        s.call(&b, &Call::Release { compute }, Some("k"), NOW).unwrap_err(),
        Refusal::UnknownCompute
    );
}

#[test]
fn budget_bounds_agent_created_compute() {
    let exec = FakeExecutor::default();
    let path = ledger_path();
    let mut s = open(&exec, &path);
    let c = caller();
    s.call(&c, &create(8, 10, false), Some("a"), NOW).unwrap();
    assert_eq!(
        s.call(&c, &create(8, 10, false), Some("b"), NOW).unwrap_err(),
        Refusal::OverBudget { left: 40, asked: 80 }
    );
    s.call(&c, &create(4, 10, false), Some("c"), NOW).unwrap();
    assert_eq!(s.budget_left("g1"), Some(0));
    assert_eq!(exec.state().provisions, 2);
}

#[test]
fn credentials_never_pass_through_tool_arguments() {
    for args in [
        json!({"op": "exec", "compute": "c", "argv": ["curl"], "token": "x"}),
        json!({"op": "exec", "compute": "c", "argv": ["curl", "Bearer abc"]}),
        json!({"op": "create", "repo": "a/b", "vcpu": 1, "minutes": 1, "env": {"OPENAI_API_KEY": "sk"}}),
        json!({"op": "create", "repo": "a/b", "vcpu": 1, "minutes": 1, "Authorization": "x"}),
    ] {
        assert!(
            matches!(parse_call(&args), Err(Refusal::CredentialInArguments(_))),
            "{args} must be refused"
        );
    }
    let fine =
        parse_call(&json!({"op": "exec", "compute": "c", "argv": ["cargo", "test"]})).unwrap();
    assert_eq!(fine, Call::Exec { compute: "c".into(), argv: vec!["cargo".into(), "test".into()] });
    assert!(matches!(
        parse_call(&json!({"op": "exec", "compute": "c", "argv": [], "x": 1})),
        Err(Refusal::BadArguments(_))
    ));
}

#[test]
fn grant_expiry_sweeps_disposable_computers_and_keeps_retained_ones() {
    let exec = FakeExecutor::default();
    let path = ledger_path();
    let c = caller();
    let (scratch, kept) = {
        let mut s = open(&exec, &path);
        let scratch = id(&s.call(&c, &create(1, 1, false), Some("a"), NOW).unwrap(), "compute");
        let kept = id(&s.call(&c, &create(1, 1, true), Some("b"), NOW).unwrap(), "compute");
        assert!(s.sweep(NOW).is_empty(), "a live grant sweeps nothing");
        assert_eq!(s.sweep(10_000), vec![scratch.clone()]);
        (scratch, kept)
    };
    assert!(exec.state().destroyed.contains(&scratch));
    assert!(exec.state().alive.contains(&kept));

    // The sweep is durable: after a restart the swept computer stays released.
    let mut s = open(&exec, &path);
    assert!(s.sweep(10_000).is_empty());
    let status = s.call(&c, &Call::Status { compute: scratch }, None, NOW).unwrap();
    assert_eq!(status["released"], json!(true));
}
