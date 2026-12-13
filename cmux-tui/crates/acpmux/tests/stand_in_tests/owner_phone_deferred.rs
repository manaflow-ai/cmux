//! What the phone served as the app sent that acpmux runs later (a queued prompt, a continuation
//! of its cut turn, a handoff's first prompt) is that phone's: it runs as the app only while the
//! phone's Full access holds. Turning it off or removing the phone ends all of it then, its turn
//! that runs now in any mode included, and what runs later still checks again.
#![cfg(unix)]

use super::owner_phone_is_the_app::{Client, Fixture, fixture, prompt, reason, wait_events};
use acpmux::rpc::method;
use serde_json::{Value, json};
use std::time::Duration;

async fn events(c: &mut Client, s: &str) -> Vec<Value> {
    let r = c.call("_acpmux/events", json!({"sessionId": s, "limit": 1000})).await;
    r["result"]["events"].as_array().cloned().unwrap_or_default()
}

/// The first record of `kind` in `s`'s log that `pick` takes, within `secs`.
async fn first(
    c: &mut Client,
    s: &str,
    kind: &str,
    secs: u64,
    pick: impl Fn(&Value) -> bool,
) -> Value {
    let deadline = std::time::Instant::now() + Duration::from_secs(secs);
    loop {
        let found = events(c, s).await.into_iter().find(|e| e["kind"] == kind && pick(&e["msg"]));
        if let Some(e) = found {
            return e["msg"].clone();
        }
        assert!(std::time::Instant::now() < deadline, "no {kind} in {s} within {secs} s");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

async fn full_access_off(f: &mut Fixture) {
    let off = json!({"id": f.phone_id, "fullAccess": false});
    let r = f.person.call(method::MUX_PAIR_SET, off).await;
    assert!(r.get("error").is_none(), "{r}");
}

async fn done(f: Fixture) {
    f.hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&f.d);
}

/// A prompt the phone queued names it in its record, and turning its Full access off refuses it
/// then (`phone_sweep.rs`), not when the turn ahead of it ends: its call answers at once, its
/// agent never reads it.
#[tokio::test]
async fn a_prompt_the_phone_queued_is_refused_as_soon_as_its_full_access_ends() {
    let mut f = fixture("sweep-queue").await;
    let s = f.phone.started(&f.d, "fagent").await;
    let fifo = f.d.join("gate");
    assert!(std::process::Command::new("mkfifo").arg(&fifo).status().unwrap().success());
    let gate = format!("gate: {}", fifo.display());
    let busy = f.person.send(method::SESSION_PROMPT, prompt(&s, &gate)).await;
    wait_events(&mut f.person, &s, "before-gate").await;
    let queued = f.phone.send(method::SESSION_PROMPT, prompt(&s, "queued-from-phone")).await;
    wait_events(&mut f.person, &s, "queued-from-phone").await;
    full_access_off(&mut f).await;
    let r = tokio::time::timeout(Duration::from_secs(10), f.phone.reply(queued))
        .await
        .expect("refused while the turn ahead of it still runs");
    assert_eq!(reason(&r), "remote.full_access_ended", "{r}");
    let record = first(&mut f.person, &s, "queued", 1, |m| m["text"] == "queued-from-phone").await;
    assert_eq!(record["phoneAsApp"], "phone-iphone", "its record names the phone: {record}");
    let removed = first(&mut f.person, &s, "queue_removed", 1, |_| true).await;
    assert_eq!(removed["reason"], "remote.full_access_ended", "{removed}");
    tokio::task::spawn_blocking(move || std::fs::write(fifo, "go")).await.unwrap().unwrap();
    assert!(f.person.reply(busy).await.get("error").is_none());
    let all = Value::Array(events(&mut f.person, &s).await).to_string();
    assert!(!all.contains("echo: queued-from-phone"), "its agent read it: {all}");
    done(f).await;
}

/// The phone's own turn, in a mode that asks, ends when its Full access goes off: it was the
/// app's only while that held (before, only a turn in a mode that does not ask ended).
#[tokio::test]
async fn turning_full_access_off_ends_the_phones_turn_in_an_asking_mode() {
    let mut f = fixture("sweep-turn").await;
    let s = f.phone.started(&f.d, "claude").await;
    let asking = json!({"sessionId": s, "modeId": "default"});
    let r = f.phone.call(method::SESSION_SET_MODE, asking).await;
    assert!(r.get("error").is_none(), "{r}");
    let turn = f.phone.send(method::SESSION_PROMPT, prompt(&s, "long-step")).await;
    while f.person.call(method::MUX_INFO, json!({"sessionId": s})).await["result"]["turn"].is_null()
    {
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    full_access_off(&mut f).await;
    let r = tokio::time::timeout(Duration::from_secs(10), f.phone.reply(turn))
        .await
        .expect("the phone's turn ended");
    assert_eq!(r["result"]["stopReason"], "cancelled", "{r}");
    let cancel = first(&mut f.person, &s, "remote_floor_cancel", 1, |_| true).await;
    assert_eq!(cancel["reason"], "remote.full_access_ended", "{cancel}");
    done(f).await;
}

/// The continuation of the phone's cut turn (`auto_resume.rs`) keeps the phone: it runs when
/// nothing changed; with the phone's Full access off it is refused at its dispatch; and turning it
/// off through the Mac app refuses it then, before its wait ends.
#[tokio::test]
async fn a_continuation_of_the_phones_cut_turn_runs_as_the_app_only_while_its_full_access_holds() {
    for (tag, wait_ms) in [("resume-kept", 1500), ("resume-off", 1500), ("resume-swept", 600_000)] {
        let mut f = fixture(tag).await;
        f.hub.config.write().await.auto_resume_delays_ms = Some(vec![wait_ms]);
        let s = f.phone.started(&f.d, "fagent").await;
        let mut cut = prompt(&s, "net-fail-once: build it");
        cut["_meta"] = json!({"acpmux": {"promptId": "p-cut"}});
        let r = f.phone.call(method::SESSION_PROMPT, cut).await;
        assert!(r.get("error").is_some(), "{tag}: {r}");
        let scheduled = first(&mut f.person, &s, "auto_resume_scheduled", 10, |_| true).await;
        assert_eq!(scheduled["phoneAsApp"], "phone-iphone", "{tag}: {scheduled}");
        match tag {
            "resume-off" => drop(f.hub.pairing.set_full_access(&f.phone_id, false).unwrap()),
            "resume-swept" => full_access_off(&mut f).await,
            _ => {}
        }
        let resumed = |m: &Value| m["promptId"].as_str().is_some_and(|p| p.starts_with("p-cut~"));
        if tag == "resume-kept" {
            let result = first(&mut f.person, &s, "turn_result", 15, resumed).await;
            assert_eq!(result["status"], "completed", "{tag}: {result}");
        } else {
            let refused = first(&mut f.person, &s, "prompt_refused", 15, resumed).await;
            assert_eq!(refused["data"]["reason"], "remote.full_access_ended", "{tag}: {refused}");
            let ran = events(&mut f.person, &s).await.into_iter().any(|e| {
                e["kind"] == "turn_result"
                    && resumed(&e["msg"])
                    && e["msg"]["status"] == "completed"
            });
            assert!(!ran, "{tag}: the continuation ran");
        }
        done(f).await;
    }
}

/// A handoff the phone served as the app starts prompts its target as that phone: the target's
/// first prompt names it, so it runs as the app only while the phone's Full access holds. Waiting
/// behind the person's turn there, it runs as the phone's when nothing changed, and is refused
/// then (`phone_sweep.rs`) when the person turns the phone's Full access off or removes it.
#[tokio::test]
async fn a_handoff_the_phone_starts_runs_its_target_as_the_phone() {
    for case in ["kept", "off", "removed"] {
        let mut f = fixture(&format!("handoff-{case}")).await;
        let src = f.phone.started(&f.d, "fagent").await;
        let r = f.phone.prompt(&src, "some work").await;
        assert!(r.get("error").is_none(), "{case}: {r}");
        let p = json!({"sessionId": src, "harness": "claude", "handoffKey": "k1"});
        let h = f.phone.call("_acpmux/handoff_prepare", p).await;
        let id = h["result"]["handoffId"].as_str().unwrap_or_else(|| panic!("{h}")).to_owned();
        let target = h["result"]["target"]["sessionId"].as_str().unwrap().to_owned();
        // The person's turn in the target, held open (`fake_claude.py` "gated").
        let gates = f.d.join("gates");
        let gated = format!("gated: {}", gates.display());
        let busy = f.person.send(method::SESSION_PROMPT, prompt(&target, &gated)).await;
        wait_events(&mut f.person, &target, "gated turn 1").await;
        let start = json!({"handoffId": id, "revision": 1,
            "checkpoint": {"ref": "abc123", "attest": true}});
        let r = f.phone.call("_acpmux/handoff_start", start).await;
        assert_eq!(r["result"]["outcome"], json!("started"), "{case}: {r}");
        let prompt_id = r["result"]["promptId"].as_str().unwrap().to_owned();
        let theirs = |m: &Value| m["promptId"] == prompt_id.as_str();
        let queued = first(&mut f.person, &target, "queued", 10, theirs).await;
        assert_eq!(queued["phoneAsApp"], "phone-iphone", "{case}: it is the phone's: {queued}");
        match case {
            "off" => full_access_off(&mut f).await,
            "removed" => {
                let r = f.person.call(method::MUX_PAIR_REVOKE, json!({"id": f.phone_id})).await;
                assert!(r.get("error").is_none(), "{r}");
            }
            _ => {}
        }
        if case != "kept" {
            let removed = first(&mut f.person, &target, "queue_removed", 10, theirs).await;
            assert_eq!(removed["reason"], "remote.full_access_ended", "{case}: {removed}");
        }
        let gate = gates.with_extension("1.tmp");
        std::fs::write(&gate, "read").unwrap();
        std::fs::rename(&gate, format!("{}.1", gates.display())).unwrap();
        assert!(f.person.reply(busy).await.get("error").is_none(), "{case}");
        if case == "kept" {
            let started = first(&mut f.person, &target, "turn_started", 10, theirs).await;
            assert_eq!(started["control"], "local", "{started}");
            assert_eq!(started["device"], "phone-iphone", "the phone's turn: {started}");
        } else {
            tokio::time::sleep(Duration::from_millis(500)).await;
            let ran = events(&mut f.person, &target).await;
            let ran = ran.iter().any(|e| e["kind"] == "turn_started" && theirs(&e["msg"]));
            assert!(!ran, "{case}: the handoff's prompt ran");
        }
        done(f).await;
    }
}

/// Opens gate `n` of a "gated" turn (`fake_claude.py`) with `how`.
fn open(gates: &std::path::Path, n: u32, how: &str) {
    let tmp = gates.with_extension(format!("{n}.tmp"));
    std::fs::write(&tmp, how).unwrap();
    std::fs::rename(&tmp, format!("{}.{n}", gates.display())).unwrap();
}

/// The phone's steer that Claude Code reads after the turn it went into ended starts a turn of
/// Claude Code's own, the phone's (`carried_turn.rs` `run_carried`), and a steer into that one
/// another: each carry checks the phone's Full access as it begins, the first and every later
/// one. The first runs; once that is off (here with no sweep), the next is cancelled.
#[tokio::test]
async fn every_carry_of_the_phones_turn_ends_once_its_full_access_ended() {
    let mut f = fixture("carry-again").await;
    let s = f.person.started(&f.d, "claude").await;
    let gates = f.d.join("gates");
    let gated = format!("gated: {}", gates.display());
    let turn = f.person.send(method::SESSION_PROMPT, prompt(&s, &gated)).await;
    wait_events(&mut f.person, &s, "gated turn 1").await;
    let mut from = first(&mut f.person, &s, "turn_started", 10, |_| true).await["turnId"].clone();
    let mut steers = Vec::new();
    for n in 1..=2u32 {
        let (text, id) = (format!("PHONE-STEER-{n}"), format!("p-phone-{n}"));
        let steer = json!({"sessionId": s, "prompt": [{"type": "text", "text": text}],
                           "_meta": {"acpmux": {"promptId": id, "steer": true}}});
        steers.push(f.phone.send(method::SESSION_PROMPT, steer).await);
        // On Claude Code's stdin, where it waits for the gate.
        let on_stdin = |e: &acpmux::store::EventRecord| {
            e.kind == "claude.stdin" && e.msg.to_string().contains(&text)
        };
        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        while !f.hub.events(&s, 0, 10_000).unwrap().iter().any(on_stdin) {
            assert!(std::time::Instant::now() < deadline, "steer {n} never reached Claude Code");
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        if n == 2 {
            // Off with no sweep: only the next carry's own check sees it.
            f.hub.pairing.set_full_access(&f.phone_id, false).unwrap();
        }
        open(&gates, n, "end");
        let next = |m: &Value| m["carried"]["fromTurnId"] == from;
        let started = first(&mut f.person, &s, "turn_started", 15, next).await;
        assert_eq!(started["device"], "phone-iphone", "carry {n} is the phone's: {started}");
        from = started["turnId"].clone();
        let cancelled = |m: &Value| m["turnId"] == from;
        let all = events(&mut f.person, &s).await;
        let cancel = all.iter().find(|e| e["kind"] == "remote_floor_cancel");
        if n == 1 {
            assert!(cancel.is_none(), "the first carry runs: {cancel:?}");
        } else {
            let cancel = first(&mut f.person, &s, "remote_floor_cancel", 10, cancelled).await;
            assert_eq!(cancel["reason"], "remote.full_access_ended", "{cancel}");
        }
    }
    let r = f.person.reply(turn).await;
    assert_eq!(r["result"]["stopReason"], "end_turn", "the person's turn: {r}");
    open(&gates, 3, "end");
    done(f).await;
}

const LIMIT: &str =
    "API Error: Request rejected (429) · This request would exceed your account's rate limit";

/// The phone's turn in `s` cut by the account's rate limit, its continuation waiting
/// `retry_after` seconds for the reset.
async fn cut_by_the_limit(f: &mut Fixture, s: &str, retry_after: u64) {
    f.hub.config.write().await.auto_resume_delays_ms = Some(vec![25, 25, 25, 25]);
    let mut cut = prompt(s, &format!("recover-once: {LIMIT}; Retry-After: {retry_after}"));
    cut["_meta"] = json!({"acpmux": {"promptId": "p-cut"}});
    let r = f.phone.call(method::SESSION_PROMPT, cut).await;
    assert!(r.get("error").is_some(), "{r}");
}

/// Review of #77642 at 433441ed, F4: turning the phone's Full access off while the continuation
/// of its cut turn waits out the chat's rate limit ends that continuation only. The hold stays to
/// its reset: the Mac app's prompt queued behind it starts no turn before the reset, then runs
/// alone, without the continuation's words, and the hold ends as reset, not as stopped.
#[tokio::test]
async fn turning_the_phone_off_ends_its_continuation_and_keeps_the_rate_limit_hold() {
    let mut f = fixture("rate-swept").await;
    let s = f.phone.started(&f.d, "fagent").await;
    cut_by_the_limit(&mut f, &s, 4).await;
    let scheduled = first(&mut f.person, &s, "auto_resume_scheduled", 10, |_| true).await;
    assert_eq!(scheduled["reason"], "rate_limit", "{scheduled}");
    let held = first(&mut f.person, &s, "rate_limit_held", 1, |_| true).await;
    let until = held["until"].as_u64().expect("the hold's reset");
    let mac = f.person.send(method::SESSION_PROMPT, prompt(&s, "from-the-mac")).await;
    wait_events(&mut f.person, &s, "from-the-mac").await;
    full_access_off(&mut f).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(acpmux::store::now_ms() < until, "the test reached the reset before it looked");
    let log = f.hub.events(&s, 0, 10_000).unwrap();
    let kinds: Vec<&str> = log.iter().map(|e| e.kind.as_str()).collect();
    assert!(!kinds.contains(&"rate_limit_lifted"), "the hold ended before its reset: {kinds:?}");
    let starts = kinds.iter().filter(|k| **k == "turn_started").count();
    assert_eq!(starts, 1, "a turn started before the reset: {kinds:?}");
    let resumed = |m: &Value| m["promptId"].as_str().is_some_and(|p| p.starts_with("p-cut~"));
    let refused = first(&mut f.person, &s, "prompt_refused", 5, resumed).await;
    assert_eq!(refused["data"]["reason"], "remote.full_access_ended", "{refused}");
    let r = tokio::time::timeout(Duration::from_secs(15), f.person.reply(mac))
        .await
        .expect("the Mac app's prompt ran after the reset");
    assert!(r.get("error").is_none(), "{r}");
    let log = f.hub.events(&s, 0, 10_000).unwrap();
    let lifted: Vec<&Value> =
        log.iter().filter(|e| e.kind == "rate_limit_lifted").map(|e| &e.msg).collect();
    assert_eq!(lifted.len(), 1, "{lifted:?}");
    assert_eq!(lifted[0]["why"], "reset", "{lifted:?}");
    let macs = |e: &&acpmux::store::EventRecord| e.msg.to_string().contains("from-the-mac");
    let started = log.iter().filter(|e| e.kind == "turn_started").find(macs).expect("its turn");
    assert!(started.at >= until, "it started before the reset: {} < {until}", started.at);
    let said = log.iter().filter(|e| e.kind == "user_message").find(macs).expect("its words");
    assert!(!said.msg.to_string().contains("HTTP 429"), "it took the continuation's words");
    done(f).await;
}

/// Review of #77642 at 1810c8a7, F2: in a chat the person's Stop parked on the rate limit, the
/// phone's continuation ends when its Full access does, and leaves no words behind: the person's
/// own prompt that takes the chat back runs alone, without "your previous turn was cut off".
#[tokio::test]
async fn the_phones_continuation_refused_in_a_parked_chat_leaves_no_words() {
    let mut f = fixture("rate-parked").await;
    let s = f.phone.started(&f.d, "fagent").await;
    cut_by_the_limit(&mut f, &s, 600).await;
    first(&mut f.person, &s, "auto_resume_scheduled", 10, |_| true).await;
    let r = f.person.call(method::SESSION_CANCEL, json!({"sessionId": s})).await;
    assert!(r.get("error").is_none(), "{r}");
    let parked = first(&mut f.person, &s, "rate_limit_parked", 10, |_| true).await;
    assert_eq!(parked["why"], "stopped", "{parked}");
    full_access_off(&mut f).await;
    let resumed = |m: &Value| m["promptId"].as_str().is_some_and(|p| p.starts_with("p-cut~"));
    let refused = first(&mut f.person, &s, "prompt_refused", 10, resumed).await;
    assert_eq!(refused["data"]["reason"], "remote.full_access_ended", "{refused}");
    let r = f.person.call(method::SESSION_PROMPT, prompt(&s, "from-the-mac")).await;
    assert!(r.get("error").is_none(), "{r}");
    let log = f.hub.events(&s, 0, 10_000).unwrap();
    let unparked = log.iter().find(|e| e.kind == "rate_limit_unparked").expect("taken back");
    assert_eq!(unparked.msg["continues"], false, "{}", unparked.msg);
    let macs = |e: &&acpmux::store::EventRecord| e.msg.to_string().contains("from-the-mac");
    let said = log.iter().filter(|e| e.kind == "user_message").find(macs).expect("its words");
    assert!(!said.msg.to_string().contains("HTTP 429"), "it took the refused words: {}", said.msg);
    done(f).await;
}
