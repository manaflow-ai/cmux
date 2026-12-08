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
/// turn names it, so it runs as the app only while the phone's Full access holds.
#[tokio::test]
async fn a_handoff_the_phone_starts_runs_its_target_as_the_phone() {
    let mut f = fixture("handoff").await;
    let src = f.phone.started(&f.d, "fagent").await;
    let r = f.phone.prompt(&src, "some work").await;
    assert!(r.get("error").is_none(), "{r}");
    let p = json!({"sessionId": src, "harness": "claude", "handoffKey": "k1"});
    let h = f.phone.call("_acpmux/handoff_prepare", p).await;
    let id = h["result"]["handoffId"].as_str().unwrap_or_else(|| panic!("{h}")).to_owned();
    let target = h["result"]["target"]["sessionId"].as_str().unwrap().to_owned();
    let start =
        json!({"handoffId": id, "revision": 1, "checkpoint": {"ref": "abc123", "attest": true}});
    let r = f.phone.call("_acpmux/handoff_start", start).await;
    assert_eq!(r["result"]["outcome"], json!("started"), "{r}");
    let started = first(&mut f.person, &target, "turn_started", 10, |_| true).await;
    assert_eq!(started["control"], "local", "{started}");
    assert_eq!(started["device"], "phone-iphone", "the target's turn is the phone's: {started}");
    done(f).await;
}
