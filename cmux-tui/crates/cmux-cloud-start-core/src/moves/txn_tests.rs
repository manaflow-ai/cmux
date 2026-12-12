use super::*;
use std::collections::{BTreeSet, VecDeque};

fn local_chat() -> ChatMoves {
    ChatMoves::new(Holder { epoch: 1, place: Place::Local })
}

#[test]
fn the_same_key_returns_the_same_intent() {
    let mut chat = local_chat();
    let first = chat.submit("k1", Target::Cloud, 0);
    let again = chat.submit("k1", Target::Cloud, 50);
    assert_eq!(first, again);
    assert_eq!(chat.generation, 1);
    assert_eq!(chat.intents.len(), 1);
}

#[test]
fn a_click_to_the_holder_ends_at_once_with_no_divider() {
    let mut chat = local_chat();
    let intent = chat.submit("k1", Target::Local, 0);
    assert_eq!(intent.phase, Phase::Done);
    assert!(chat.next(true, 0, 60_000).is_empty());
    assert!(chat.dividers.is_empty());
    assert_eq!(chat.chip(), Chip::On(Place::Local));
}

#[test]
fn a_stale_holder_is_fenced() {
    let mut witness = Witness::new(Place::Local);
    let mut fence = Fence::default();
    fence.admit(1).unwrap();
    let new = witness.cas(1, Place::Cloud("m1".into())).unwrap();
    assert_eq!(new.epoch, 2);
    fence.admit(2).unwrap();
    // The Mac wakes after the switch and writes with the epoch it had.
    assert_eq!(fence.admit(1), Err(Fenced::StaleEpoch { wrote: 1, current: 2 }));
    assert_eq!(
        witness.may_write(&Place::Local, 1),
        Err(Fenced::StaleEpoch { wrote: 1, current: 2 })
    );
    assert_eq!(witness.may_write(&Place::Local, 2), Err(Fenced::WrongPlace { epoch: 2 }));
    // A second switch from the old epoch loses.
    assert!(witness.cas(1, Place::Local).is_err());

    let mut chat = local_chat();
    chat.observe("none", Observed::Switched { holder: new }, 0);
    assert_eq!(chat.append(&Place::Local, 1), Err(Fenced::StaleEpoch { wrote: 1, current: 2 }));
    assert_eq!(chat.append(&Place::Cloud("m1".into()), 2), Ok(1));
}

#[test]
fn a_refusal_comes_before_any_side_effect() {
    let mut chat = local_chat();
    chat.submit("k1", Target::Cloud, 0);
    assert_eq!(
        chat.next(false, 0, 60_000),
        vec![Action::Admit { key: "k1".into(), target: Target::Cloud }]
    );
    chat.observe("k1", Observed::Refused { code: "transfer.harness".into() }, 400);
    let intent = &chat.intents["k1"];
    assert_eq!(intent.phase, Phase::Refused);
    assert!(intent.compensations.is_empty());
    assert!(chat.next(true, 400, 60_000).is_empty());
    assert_eq!(chat.chip(), Chip::NotMoved { on: Place::Local, why: "transfer.harness".into() });
}

#[test]
fn a_failure_before_the_pivot_rolls_back_in_reverse() {
    let mut chat = local_chat();
    chat.submit("k1", Target::Cloud, 0);
    chat.observe("k1", Observed::Admitted, 1);
    chat.observe("k1", Observed::Claimed { machine: "m1".into() }, 2);
    chat.observe("k1", Observed::Projected, 3);
    chat.observe("k1", Observed::Replicated { seq: 0 }, 4);
    // The sandbox canary failed while warming.
    chat.observe("k1", Observed::Failed { code: "sandbox.canary".into() }, 5);
    let cloud = Place::Cloud("m1".into());
    assert_eq!(
        chat.next(true, 5, 60_000),
        vec![Action::Compensate {
            key: "k1".into(),
            steps: vec![
                Compensation::DropProjection(cloud),
                Compensation::ReleaseMachine("m1".into()),
            ],
        }]
    );
    chat.observe("k1", Observed::Compensated, 6);
    assert_eq!(chat.intents["k1"].phase, Phase::RolledBack);
    assert_eq!(chat.holder.place, Place::Local);
    assert_eq!(chat.chip(), Chip::NotMoved { on: Place::Local, why: "sandbox.canary".into() });
}

#[test]
fn a_failure_after_the_pivot_does_not_roll_back() {
    let mut chat = local_chat();
    chat.submit("k1", Target::Cloud, 0);
    chat.observe("k1", Observed::Admitted, 1);
    chat.observe("k1", Observed::Claimed { machine: "m1".into() }, 2);
    chat.observe("k1", Observed::Projected, 3);
    chat.observe("k1", Observed::Replicated { seq: 0 }, 4);
    chat.observe("k1", Observed::Warm, 5);
    let holder = Holder { epoch: 2, place: Place::Cloud("m1".into()) };
    chat.observe("k1", Observed::Switched { holder }, 6);
    chat.observe("k1", Observed::Failed { code: "attach.timeout".into() }, 7);
    assert_eq!(chat.intents["k1"].phase, Phase::Switched);
    assert_eq!(
        chat.next(false, 7, 60_000),
        vec![Action::Attach { key: "k1".into(), place: Place::Cloud("m1".into()) }]
    );
}

#[test]
fn a_restarted_daemon_asks_the_same_thing() {
    let mut chat = local_chat();
    chat.submit("k1", Target::Cloud, 0);
    chat.observe("k1", Observed::Admitted, 1);
    chat.observe("k1", Observed::Claimed { machine: "m1".into() }, 2);
    let saved = serde_json::to_string(&chat).unwrap();
    let back: ChatMoves = serde_json::from_str(&saved).unwrap();
    assert_eq!(back, chat);
    assert_eq!(back.next(false, 3, 60_000), chat.next(false, 3, 60_000));
    assert_eq!(
        back.next(false, 3, 60_000),
        vec![Action::Project { key: "k1".into(), place: Place::Cloud("m1".into()) }]
    );
}

#[test]
fn the_switch_waits_for_the_boundary_and_the_replica() {
    let mut chat = local_chat();
    let cloud = Place::Cloud("m1".into());
    chat.submit("k1", Target::Cloud, 0);
    chat.observe("k1", Observed::Admitted, 1);
    chat.observe("k1", Observed::Claimed { machine: "m1".into() }, 2);
    chat.observe("k1", Observed::Projected, 3);
    chat.observe("k1", Observed::Replicated { seq: 0 }, 4);
    chat.observe("k1", Observed::Warm, 5);
    // A prompt lands mid-move: the composer is never blocked, and the replica is now behind.
    assert_eq!(chat.append(&Place::Local, 1), Ok(1));
    assert_eq!(
        chat.next(true, 6, 60_000),
        vec![Action::Replicate { key: "k1".into(), place: cloud.clone(), from_seq: 0 }]
    );
    chat.observe("k1", Observed::Replicated { seq: 1 }, 7);
    // Mid-tool: no switch.
    assert!(chat.next(false, 8, 60_000).is_empty());
    assert_eq!(
        chat.next(true, 9, 60_000),
        vec![Action::Switch { key: "k1".into(), expect: 1, place: cloud }]
    );
}

#[test]
fn a_parked_machine_is_released_after_its_lease() {
    let mut chat = local_chat();
    chat.submit("k1", Target::Cloud, 0);
    chat.observe("k1", Observed::Admitted, 1);
    chat.observe("k1", Observed::Claimed { machine: "m1".into() }, 2);
    chat.submit("k2", Target::Local, 3);
    assert_eq!(chat.intents["k1"].phase, Phase::Parked);
    assert_eq!(chat.intents["k2"].phase, Phase::Done);
    assert!(chat.next(true, 100, 60_000).is_empty());
    assert_eq!(
        chat.next(true, 60_002, 60_000),
        vec![Action::Compensate {
            key: "k1".into(),
            steps: vec![Compensation::ReleaseMachine("m1".into())],
        }]
    );
    chat.observe("k1", Observed::Compensated, 60_003);
    assert_eq!(chat.intents["k1"].phase, Phase::Superseded);
}

#[test]
fn a_click_back_adopts_the_parked_machine() {
    let mut chat = local_chat();
    chat.submit("k1", Target::Cloud, 0);
    chat.observe("k1", Observed::Admitted, 1);
    chat.observe("k1", Observed::Claimed { machine: "m1".into() }, 2);
    chat.observe("k1", Observed::Projected, 3);
    chat.submit("k2", Target::Local, 4);
    let k3 = chat.submit("k3", Target::Cloud, 5);
    assert_eq!(k3.place, Some(Place::Cloud("m1".into())));
    assert_eq!(k3.phase, Phase::Projected);
    assert_eq!(chat.intents["k1"].phase, Phase::Superseded);
    assert!(chat.intents["k1"].compensations.is_empty());
    assert_eq!(k3.compensations.len(), 2);
}

/// One toggle run: the daemon, the witness, the composer and the clock, all simulated.
struct Sim {
    chat: ChatMoves,
    witness: Witness,
    /// (due ms, key, observation) of actions in flight.
    flying: Vec<(u64, String, Observed)>,
    busy: BTreeSet<(String, &'static str)>,
    /// The log as the holder wrote it: client message ids, by seq.
    log: Vec<u64>,
    sent: Vec<u64>,
    outbox: VecDeque<u64>,
    claims: usize,
    switches: usize,
    stale_refused: usize,
    composer_blocked_ms: u64,
}

impl Sim {
    fn new() -> Self {
        Self {
            chat: local_chat(),
            witness: Witness::new(Place::Local),
            flying: Vec::new(),
            busy: BTreeSet::new(),
            log: Vec::new(),
            sent: Vec::new(),
            outbox: VecDeque::new(),
            claims: 0,
            switches: 0,
            stale_refused: 0,
            composer_blocked_ms: 0,
        }
    }

    fn kind(action: &Action) -> (&str, &'static str) {
        match action {
            Action::Admit { key, .. } => (key, "admit"),
            Action::Claim { key } => (key, "claim"),
            Action::Project { key, .. } => (key, "project"),
            Action::Replicate { key, .. } => (key, "replicate"),
            Action::Warm { key, .. } => (key, "warm"),
            Action::Switch { key, .. } => (key, "switch"),
            Action::Attach { key, .. } => (key, "attach"),
            Action::Compensate { key, .. } => (key, "compensate"),
        }
    }

    fn tick(&mut self, now: u64, at_boundary: bool) {
        // Land what finished.
        let (done, left): (Vec<_>, Vec<_>) =
            self.flying.drain(..).partition(|(due, ..)| *due <= now);
        self.flying = left;
        for (_, key, what) in done {
            let kind = match &what {
                Observed::Admitted | Observed::Refused { .. } => "admit",
                Observed::Claimed { .. } => "claim",
                Observed::Projected => "project",
                Observed::Replicated { .. } => "replicate",
                Observed::Warm => "warm",
                Observed::Attached => "attach",
                Observed::Compensated => "compensate",
                _ => "switch",
            };
            self.busy.remove(&(key.clone(), kind));
            self.chat.observe(&key, what, now);
        }
        // The composer: whatever is queued goes to the holder now, whatever a move is doing.
        let mut blocked = false;
        while let Some(id) = self.outbox.front().copied() {
            let holder = self.witness.holder.clone();
            match self.chat.append(&holder.place, holder.epoch) {
                Ok(seq) => {
                    assert_eq!(seq as usize, self.log.len() + 1);
                    self.log.push(id);
                    self.outbox.pop_front();
                }
                Err(_) => {
                    blocked = true;
                    break;
                }
            }
        }
        if blocked {
            self.composer_blocked_ms += 10;
        }
        // The reconciler.
        for action in self.chat.next(at_boundary, now, 60_000) {
            let (key, kind) = Self::kind(&action);
            let key = key.to_owned();
            if !self.busy.insert((key.clone(), kind)) {
                continue;
            }
            let (ms, what) = match action {
                Action::Admit { .. } => (80, Observed::Admitted),
                Action::Claim { .. } => {
                    // The chat's own machine, a running spare.
                    self.claims += 1;
                    (300, Observed::Claimed { machine: "m1".into() })
                }
                Action::Project { .. } => (200, Observed::Projected),
                Action::Replicate { .. } => (60, Observed::Replicated { seq: self.chat.head_seq }),
                Action::Warm { .. } => (400, Observed::Warm),
                Action::Switch { expect, place, .. } => {
                    let old = self.witness.holder.clone();
                    let answer = match self.witness.cas(expect, place) {
                        Ok(holder) => {
                            self.switches += 1;
                            Observed::Switched { holder }
                        }
                        Err(_) => Observed::SwitchRefused { current: self.witness.holder.clone() },
                    };
                    let switched = matches!(answer, Observed::Switched { .. });
                    // The CAS is atomic: the holder changes in this tick.
                    self.busy.remove(&(key.clone(), "switch"));
                    self.chat.observe(&key, answer, now);
                    // The old holder's in-flight tool output arrives after the switch: fenced.
                    if switched && self.chat.append(&old.place, old.epoch).is_err() {
                        self.stale_refused += 1;
                    }
                    continue;
                }
                Action::Attach { .. } => (50, Observed::Attached),
                Action::Compensate { .. } => (100, Observed::Compensated),
            };
            self.flying.push((now + ms, key, what));
        }
    }
}

/// Leo's acceptance test: 20 toggles in 10 s, a prompt every 250 ms, turn boundaries every 700 ms.
/// Zero lost or duplicated events, the composer never blocked, the final holder is the last
/// click's side, one divider per real switch, and one Cloud machine for the whole burst.
#[test]
fn twenty_toggles_in_ten_seconds() {
    for (interval, first) in [(500u64, Target::Cloud), (300, Target::Cloud), (450, Target::Cloud)] {
        let mut sim = Sim::new();
        let mut last = first;
        let mut next_id = 0u64;
        let clicks: Vec<(u64, Target)> = (0..20)
            .map(|i| {
                let target = if i % 2 == 0 {
                    first
                } else if first == Target::Cloud {
                    Target::Local
                } else {
                    Target::Cloud
                };
                (i * interval, target)
            })
            .collect();
        for now in (0..30_000u64).step_by(10) {
            for (at, target) in &clicks {
                if *at == now {
                    sim.chat.submit(&format!("click-{now}"), *target, now);
                    last = *target;
                }
            }
            if now % 250 == 0 && now <= 10_000 {
                next_id += 1;
                sim.sent.push(next_id);
                sim.outbox.push_back(next_id);
            }
            sim.tick(now, now % 700 < 10);
        }
        let label = format!("interval {interval} ms");
        assert!(sim.outbox.is_empty(), "{label}: a prompt was never appended");
        assert_eq!(sim.log, sim.sent, "{label}: lost, duplicated or reordered events");
        assert_eq!(sim.composer_blocked_ms, 0, "{label}: the composer blocked");
        assert!(
            last.holds(&sim.witness.holder.place),
            "{label}: final holder is not the last click"
        );
        assert_eq!(sim.chat.holder, sim.witness.holder, "{label}: chat and witness disagree");
        assert_eq!(sim.chat.dividers.len(), sim.switches, "{label}: a divider per real switch");
        assert!(sim.switches <= 20, "{label}: more switches than clicks");
        assert_eq!(sim.stale_refused, sim.switches, "{label}: a stale write got through");
        assert!(sim.claims <= 10, "{label}: {} claims for 10 Cloud clicks", sim.claims);
        assert_eq!(sim.chat.chip(), Chip::On(sim.witness.holder.place.clone()), "{label}: chip");
        let newest = sim.chat.newest().unwrap();
        assert!(
            matches!(newest.phase, Phase::Done | Phase::Parked),
            "{label}: the last click ended {:?}",
            newest.phase
        );
        assert!(
            sim.chat.intents.values().all(|i| i.phase.ended() || i.phase == Phase::Parked),
            "{label}: an intent was left open"
        );
    }
}
