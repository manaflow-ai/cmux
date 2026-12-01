use super::*;

fn registry() -> Value {
    json!({
        "machines": {
            "gcp-agent-lane-13": {
                "aliases": ["gcp-lane-13"],
                "hold": {"reason": "draining to owned boxes", "owner": "gcp-drain-to-owned-r2"},
                "lanes": {"accept_new": false}
            },
            "gcp-agent-lane-2": {"lanes": {"accept_new": false, "accept_new_why": "to Freestyle"}},
            "old": {"retired": "2026-11-01"},
            "past": {"hold": {"reason": "done", "until": "2026-01-01T00:00:00Z"}},
            "ovh-2": {"lanes": {"accept_new": true, "max_lanes": 44}},
            "reserved": {},
            "laptop": {"lanes": {"lane_host": false}},
        },
        "reservations": [{"hosts": ["reserved"], "owner": "leo", "id": "r1"}],
    })
}

const NOW: u64 = 1_764_547_200_000; // 2025-12-01

/// A hold, `lanes.accept_new` false and `retired` close a host, by name or alias; a hold whose
/// `until` passed, an open host, a reservation (its owner starts there), a person's own
/// machine and an unlisted one stay open.
#[test]
fn a_hold_drain_or_retirement_closes_a_host_and_nothing_else_does() {
    let r = registry();
    let closed = |n: &str| closed(Some(&r), &[n], NOW);
    let why = closed("gcp-agent-lane-13").unwrap();
    assert!(why.starts_with("held for gcp-drain-to-owned-r2: draining"), "{why}");
    assert_eq!(closed("gcp-lane-13.local"), Some(why), "by alias, as the registry lists it");
    assert_eq!(closed("gcp-agent-lane-2").as_deref(), Some("draining: to Freestyle"));
    assert_eq!(closed("old").as_deref(), Some("retired: 2026-11-01"));
    for open in ["past", "ovh-2", "reserved", "laptop", "unlisted"] {
        assert_eq!(closed(open), None, "{open}");
    }
    assert_eq!(super::closed(None, &["gcp-agent-lane-13"], NOW), None, "no registry");
    // The first listed name decides; one the registry does not list is passed over.
    assert!(super::closed(Some(&r), &["unlisted", "gcp-agent-lane-2"], NOW).is_some());
}

/// The refusal names the host, why, the next step and how to reopen it, and carries the reason
/// an automatic `new` moves on from.
#[test]
fn the_refusal_names_why_what_to_do_and_how_to_reopen() {
    let e = refusal("gcp-agent-lane-13", "held: draining");
    assert_eq!(e.code, -32000);
    for part in ["gcp-agent-lane-13 takes no new sessions", "held: draining", "--machine auto"] {
        assert!(e.message.contains(part), "{part}: {}", e.message);
    }
    assert!(e.message.contains("machines/fleet/machines/gcp-agent-lane-13.json"), "{}", e.message);
    let data = e.data.unwrap();
    assert_eq!(data["reason"], REASON);
    assert_eq!(data["host"], "gcp-agent-lane-13");
}

/// The detector: the receiving guard checks every new session and fork a remote connection
/// asks for, before anything that could start one, and an automatic `new` moves on from the
/// refusal. A start path that skips it fails here.
#[test]
fn every_remote_start_passes_the_held_check() {
    let guard = include_str!("server/remote_guard.rs");
    let inner = guard.find("async fn check_inner(").expect("check_inner");
    let body = &guard[inner..];
    let check = body
        .find("crate::held_here::check_here()?")
        .expect("remote_guard::check_inner refuses a new session on a held host");
    let gate = &body[..check];
    let line = gate.rfind("if ").map(|i| &gate[i..]).unwrap_or_default();
    assert!(
        line.contains("method::SESSION_NEW") && line.contains("method::SESSION_FORK"),
        "the held check covers SESSION_NEW and SESSION_FORK: {line}"
    );
    // Before any branch that admits a start: the first `return Ok(` in check_inner comes after.
    if let Some(ok) = body.find("return Ok(") {
        assert!(check < ok, "the held check runs before check_inner admits anything");
    }
    let err = anyhow::Error::from(crate::client::DaemonError(refusal("vm", "held")));
    assert!(crate::cli::place::try_next(true, Some("vm"), 1, &err), "auto moves on");
    assert!(!crate::cli::place::try_next(false, Some("vm"), 1, &err), "a named host stops");
    assert!(crate::cli::place::next_line("vm", &err).contains("held or draining"));
}
