//! Which snapshots may enter the reusable environment cache, and which may be restored or forked: a pure metadata
//! state machine for recommendation 3 of the env/vault contract (cmuxterm-hq
//! `plans/cmux-next/cloud-env-vault-contract.md`, "Snapshot and cache semantics" and "Owner decisions").
//!
//! It holds no values, keys or leases: only which machines ever received a vault delivery, which capture intents are
//! in flight, the owner's grant epoch, and each snapshot's class and state. No I/O. The server authority (one
//! ledger, whichever store the platform picks) applies these transitions in order; the tests drive it with
//! synthetic adversarial schedules and check the invariants against an independent oracle.
//!
//! Decisions it encodes (recorded in the contract):
//! - **Clean layer**: captured from a machine whose whole lineage is a clean base with no vault delivery, and no
//!   delivery between capture dispatch and the provider's terminal receipt. Cleanliness comes from this provenance,
//!   never from scanning files. Only clean layers enter the cache.
//! - **Private checkpoint**: anything with credential exposure in its lineage. Supported as a checkpoint for its
//!   owner, never cached or shared. Restore or fork is refused until a containment-and-reauthorization procedure is
//!   enforced before any captured workload runs ([`Containment::Enforced`]); none is today, so callers pass
//!   [`Containment::Unavailable`]. A checkpoint captured under an older grant epoch is refused (revoked since).
//! - **Unknown (legacy)**: every snapshot that predates this ledger. Its owner keeps today's restore behavior
//!   ([`Admission::LegacyCompat`]), so nothing changes silently; it is never cached, never forked to anyone else,
//!   and whatever is captured from it is Unknown too. Age, owner, name, cache hits or a negative scan never
//!   upgrade it.
//! - **Fencing**: a delivery while a capture intent is pending taints that intent; a revocation of the owner while
//!   an intent is pending quarantines it, and its late receipt publishes a quarantined snapshot, never a clean one.
//! - Restoring a snapshot never moves an owner's grant epoch back, and deleting is two states: `DeletionPending`
//!   until the provider confirms `Deleted`.

use std::collections::BTreeMap;

pub type MachineId = u64;
pub type IntentId = u64;
pub type SnapshotId = u64;

/// What a snapshot may hold.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Class {
    CleanLayer,
    PrivateCheckpoint,
    Unknown,
}

/// Where a snapshot is in its life.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum State {
    Published,
    Quarantined,
    DeletionPending,
    Deleted,
}

/// A machine's lineage, worst first wins.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Lineage {
    Clean,
    Exposed,
    Unknown,
}

#[derive(Debug, Clone)]
struct Machine {
    owner: String,
    lineage: Lineage,
}

#[derive(Debug, Clone)]
struct Intent {
    machine: MachineId,
    owner: String,
    /// The machine's lineage at dispatch, made worse by any delivery before the receipt.
    lineage: Lineage,
    epoch: u64,
    quarantined: bool,
}

#[derive(Debug, Clone)]
pub struct Snapshot {
    pub owner: String,
    pub class: Class,
    pub state: State,
    /// The owner's grant epoch when it was captured.
    pub epoch: u64,
}

/// Whether a containment-and-reauthorization procedure runs before any captured workload executes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Containment {
    Enforced,
    Unavailable,
}

/// Restore (same owner) or fork (a new machine, possibly for another principal).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Boot {
    Restore,
    Fork,
}

/// Why something was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Refusal {
    NoSuchSnapshot,
    NoSuchMachine,
    NoSuchIntent,
    NotOwner,
    NotCleanLayer,
    NotPublished,
    ContainmentUnavailable,
    RevokedSinceCapture,
    LegacyNotShareable,
}

/// The answer to a restore or fork.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Admission {
    /// Boot it; the new machine is the returned id.
    Admit(MachineId),
    /// A legacy snapshot booted by its owner exactly as before this ledger; the new machine's lineage is Unknown.
    LegacyCompat(MachineId),
    Refused(Refusal),
}

/// The single authority's metadata.
#[derive(Debug, Default, Clone)]
pub struct Ledger {
    next: u64,
    machines: BTreeMap<MachineId, Machine>,
    intents: BTreeMap<IntentId, Intent>,
    snapshots: BTreeMap<SnapshotId, Snapshot>,
    epochs: BTreeMap<String, u64>,
}

fn worse(a: Lineage, b: Lineage) -> Lineage {
    use Lineage::*;
    match (a, b) {
        (Unknown, _) | (_, Unknown) => Unknown,
        (Exposed, _) | (_, Exposed) => Exposed,
        _ => Clean,
    }
}

impl Ledger {
    fn id(&mut self) -> u64 {
        self.next += 1;
        self.next
    }

    pub fn epoch(&self, owner: &str) -> u64 {
        self.epochs.get(owner).copied().unwrap_or(0)
    }

    pub fn snapshot(&self, id: SnapshotId) -> Option<&Snapshot> {
        self.snapshots.get(&id)
    }

    /// A machine from the clean base image.
    pub fn boot_clean(&mut self, owner: &str) -> MachineId {
        let id = self.id();
        self.machines.insert(id, Machine { owner: owner.into(), lineage: Lineage::Clean });
        id
    }

    /// A snapshot that predates this ledger (migration): Unknown, published, at the owner's current epoch.
    pub fn import_legacy(&mut self, owner: &str) -> SnapshotId {
        let id = self.id();
        let epoch = self.epoch(owner);
        self.snapshots.insert(
            id,
            Snapshot { owner: owner.into(), class: Class::Unknown, state: State::Published, epoch },
        );
        id
    }

    /// A vault delivery reached `machine`. Its lineage is exposed from now on (removing env files does not undo
    /// it), and every capture intent pending on it is tainted.
    pub fn deliver(&mut self, machine: MachineId) -> Result<(), Refusal> {
        let m = self.machines.get_mut(&machine).ok_or(Refusal::NoSuchMachine)?;
        m.lineage = worse(m.lineage, Lineage::Exposed);
        for intent in self.intents.values_mut().filter(|i| i.machine == machine) {
            intent.lineage = worse(intent.lineage, Lineage::Exposed);
        }
        Ok(())
    }

    /// The owner's grants are revoked: the epoch moves on and every pending capture of theirs is quarantined.
    pub fn revoke(&mut self, owner: &str) {
        if let Some(epoch) = self.epochs.get_mut(owner) {
            *epoch = epoch.saturating_add(1);
        } else {
            self.epochs.insert(owner.into(), 1);
        }
        for intent in self.intents.values_mut().filter(|i| i.owner == owner) {
            intent.quarantined = true;
        }
    }

    /// A capture was dispatched to the provider.
    pub fn capture_dispatch(&mut self, machine: MachineId) -> Result<IntentId, Refusal> {
        let m = self.machines.get(&machine).ok_or(Refusal::NoSuchMachine)?.clone();
        let epoch = self.epoch(&m.owner);
        let id = self.id();
        self.intents.insert(
            id,
            Intent { machine, owner: m.owner, lineage: m.lineage, epoch, quarantined: false },
        );
        Ok(id)
    }

    /// The provider's terminal receipt. Consumes the intent; a duplicate or unknown receipt is refused.
    pub fn capture_receipt(&mut self, intent: IntentId) -> Result<SnapshotId, Refusal> {
        let i = self.intents.remove(&intent).ok_or(Refusal::NoSuchIntent)?;
        let class = match i.lineage {
            Lineage::Clean => Class::CleanLayer,
            Lineage::Exposed => Class::PrivateCheckpoint,
            Lineage::Unknown => Class::Unknown,
        };
        let state = if i.quarantined { State::Quarantined } else { State::Published };
        let id = self.id();
        self.snapshots.insert(id, Snapshot { owner: i.owner, class, state, epoch: i.epoch });
        Ok(id)
    }

    /// Whether `snapshot` may enter the reusable environment cache.
    pub fn cache_admit(&self, snapshot: SnapshotId) -> Result<(), Refusal> {
        let s = self.snapshots.get(&snapshot).ok_or(Refusal::NoSuchSnapshot)?;
        if s.state != State::Published {
            return Err(Refusal::NotPublished);
        }
        if s.class != Class::CleanLayer {
            return Err(Refusal::NotCleanLayer);
        }
        Ok(())
    }

    /// Restore or fork `snapshot` for `requester`. Checks current state and epoch at admission, every time.
    pub fn boot(
        &mut self,
        snapshot: SnapshotId,
        requester: &str,
        kind: Boot,
        containment: Containment,
    ) -> Admission {
        let Some(s) = self.snapshots.get(&snapshot) else {
            return Admission::Refused(Refusal::NoSuchSnapshot);
        };
        if s.state != State::Published {
            return Admission::Refused(Refusal::NotPublished);
        }
        let owner = s.owner == requester;
        let (lineage, legacy) = match s.class {
            // A clean layer is shareable: whoever boots it owns the new machine.
            Class::CleanLayer => (Lineage::Clean, false),
            Class::PrivateCheckpoint => {
                if !owner {
                    return Admission::Refused(Refusal::NotOwner);
                }
                if s.epoch != self.epoch(&s.owner) {
                    return Admission::Refused(Refusal::RevokedSinceCapture);
                }
                if containment != Containment::Enforced {
                    return Admission::Refused(Refusal::ContainmentUnavailable);
                }
                (Lineage::Exposed, false)
            }
            Class::Unknown => {
                if !owner {
                    return Admission::Refused(Refusal::LegacyNotShareable);
                }
                (Lineage::Unknown, true)
            }
        };
        let _ = kind; // restore and fork share one rule; the kind is for the audit row the caller writes.
        let id = self.id();
        self.machines.insert(id, Machine { owner: requester.into(), lineage });
        if legacy { Admission::LegacyCompat(id) } else { Admission::Admit(id) }
    }

    /// Deletion asked: refused for restore at once, gone only when the provider confirms.
    pub fn delete(&mut self, snapshot: SnapshotId) -> Result<(), Refusal> {
        let s = self.snapshots.get_mut(&snapshot).ok_or(Refusal::NoSuchSnapshot)?;
        if s.state != State::Deleted {
            s.state = State::DeletionPending;
        }
        Ok(())
    }

    pub fn deletion_confirmed(&mut self, snapshot: SnapshotId) -> Result<(), Refusal> {
        let s = self.snapshots.get_mut(&snapshot).ok_or(Refusal::NoSuchSnapshot)?;
        if s.state != State::DeletionPending {
            return Err(Refusal::NotPublished);
        }
        s.state = State::Deleted;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const A: &str = "user:a";
    const B: &str = "user:b";

    #[test]
    fn clean_base_capture_is_a_cached_layer_and_shareable() {
        let mut l = Ledger::default();
        let m = l.boot_clean(A);
        let i = l.capture_dispatch(m).unwrap();
        let s = l.capture_receipt(i).unwrap();
        assert_eq!(l.cache_admit(s), Ok(()));
        assert!(matches!(l.boot(s, B, Boot::Fork, Containment::Unavailable), Admission::Admit(_)));
    }

    #[test]
    fn delivery_before_or_during_capture_makes_a_private_checkpoint() {
        let mut l = Ledger::default();
        let before = l.boot_clean(A);
        l.deliver(before).unwrap();
        let i = l.capture_dispatch(before).unwrap();
        let s1 = l.capture_receipt(i).unwrap();

        let during = l.boot_clean(A);
        let i = l.capture_dispatch(during).unwrap();
        l.deliver(during).unwrap();
        let s2 = l.capture_receipt(i).unwrap();

        for s in [s1, s2] {
            assert_eq!(l.snapshot(s).unwrap().class, Class::PrivateCheckpoint);
            assert_eq!(l.cache_admit(s), Err(Refusal::NotCleanLayer));
            assert_eq!(
                l.boot(s, A, Boot::Restore, Containment::Unavailable),
                Admission::Refused(Refusal::ContainmentUnavailable)
            );
            assert_eq!(
                l.boot(s, B, Boot::Fork, Containment::Enforced),
                Admission::Refused(Refusal::NotOwner)
            );
            assert!(matches!(
                l.boot(s, A, Boot::Restore, Containment::Enforced),
                Admission::Admit(_)
            ));
        }
    }

    #[test]
    fn descendants_of_a_checkpoint_stay_tainted() {
        let mut l = Ledger::default();
        let m = l.boot_clean(A);
        l.deliver(m).unwrap();
        let i = l.capture_dispatch(m).unwrap();
        let s = l.capture_receipt(i).unwrap();
        let Admission::Admit(child) = l.boot(s, A, Boot::Restore, Containment::Enforced) else {
            panic!()
        };
        let i = l.capture_dispatch(child).unwrap();
        let grandchild = l.capture_receipt(i).unwrap();
        assert_eq!(l.cache_admit(grandchild), Err(Refusal::NotCleanLayer));
    }

    #[test]
    fn revocation_racing_capture_quarantines_and_late_receipt_cannot_publish() {
        let mut l = Ledger::default();
        let m = l.boot_clean(A);
        let i = l.capture_dispatch(m).unwrap();
        l.revoke(A);
        let s = l.capture_receipt(i).unwrap();
        assert_eq!(l.snapshot(s).unwrap().state, State::Quarantined);
        assert_eq!(l.cache_admit(s), Err(Refusal::NotPublished));
        assert_eq!(l.capture_receipt(i), Err(Refusal::NoSuchIntent));
    }

    #[test]
    fn checkpoint_from_before_a_revocation_is_refused() {
        let mut l = Ledger::default();
        let m = l.boot_clean(A);
        l.deliver(m).unwrap();
        let i = l.capture_dispatch(m).unwrap();
        let s = l.capture_receipt(i).unwrap();
        l.revoke(A);
        assert_eq!(
            l.boot(s, A, Boot::Restore, Containment::Enforced),
            Admission::Refused(Refusal::RevokedSinceCapture)
        );
    }

    #[test]
    fn legacy_keeps_owner_restore_but_never_caches_or_shares() {
        let mut l = Ledger::default();
        let s = l.import_legacy(A);
        assert_eq!(l.cache_admit(s), Err(Refusal::NotCleanLayer));
        assert_eq!(
            l.boot(s, B, Boot::Fork, Containment::Enforced),
            Admission::Refused(Refusal::LegacyNotShareable)
        );
        let Admission::LegacyCompat(m) = l.boot(s, A, Boot::Restore, Containment::Unavailable)
        else {
            panic!()
        };
        let i = l.capture_dispatch(m).unwrap();
        let child = l.capture_receipt(i).unwrap();
        assert_eq!(l.snapshot(child).unwrap().class, Class::Unknown);
        assert_eq!(l.cache_admit(child), Err(Refusal::NotCleanLayer));
    }

    #[test]
    fn deletion_is_pending_until_confirmed_and_refuses_restore_at_once() {
        let mut l = Ledger::default();
        let m = l.boot_clean(A);
        let i = l.capture_dispatch(m).unwrap();
        let s = l.capture_receipt(i).unwrap();
        l.delete(s).unwrap();
        assert_eq!(l.snapshot(s).unwrap().state, State::DeletionPending);
        assert_eq!(
            l.boot(s, A, Boot::Restore, Containment::Enforced),
            Admission::Refused(Refusal::NotPublished)
        );
        l.deletion_confirmed(s).unwrap();
        assert_eq!(l.snapshot(s).unwrap().state, State::Deleted);
    }

    /// Synthetic adversarial schedules: random interleavings of boots, deliveries, dispatches, reordered and
    /// duplicate receipts, revocations, legacy imports, restores, forks and deletions, for many seeds. An oracle
    /// that knows nothing of the ledger's rules tracks ground truth (did any value ever reach this lineage? was a
    /// revocation issued while this capture was in flight?) and every step checks the ledger never disagrees.
    #[test]
    fn adversarial_schedules_keep_the_invariants() {
        struct Rng(u64);
        impl Rng {
            fn next(&mut self) -> u64 {
                self.0 ^= self.0 << 13;
                self.0 ^= self.0 >> 7;
                self.0 ^= self.0 << 17;
                self.0
            }
            fn pick<T: Copy>(&mut self, xs: &[T]) -> Option<T> {
                (!xs.is_empty()).then(|| xs[(self.next() % xs.len() as u64) as usize])
            }
        }
        #[derive(Default, Clone, Copy)]
        struct Truth {
            tainted: bool, // a value or a legacy origin reached this lineage
            revoked: bool, // a revocation landed while the capture was in flight
            epoch: u64,
        }
        const OWNERS: [&str; 3] = ["user:a", "user:b", "team:t"];
        let mut checked = 0u64;
        for seed in 1..=3000u64 {
            let mut rng = Rng(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
            let mut l = Ledger::default();
            let mut machines: BTreeMap<MachineId, (Truth, &str)> = BTreeMap::new();
            let mut intents: BTreeMap<IntentId, (Truth, MachineId)> = BTreeMap::new();
            let mut snaps: BTreeMap<SnapshotId, Truth> = BTreeMap::new();
            let mut epochs_seen: BTreeMap<&str, u64> = BTreeMap::new();
            for _ in 0..80 {
                let owner = rng.pick(&OWNERS).unwrap();
                let ms: Vec<_> = machines.keys().copied().collect();
                let is: Vec<_> = intents.keys().copied().collect();
                let ss: Vec<_> = snaps.keys().copied().collect();
                match rng.next() % 10 {
                    0 => {
                        let m = l.boot_clean(owner);
                        machines.insert(m, (Truth::default(), owner));
                    }
                    1 => {
                        if let Some(m) = rng.pick(&ms) {
                            l.deliver(m).unwrap();
                            machines.get_mut(&m).unwrap().0.tainted = true;
                            for (t, im) in intents.values_mut() {
                                if *im == m {
                                    t.tainted = true;
                                }
                            }
                        }
                    }
                    2 => {
                        if let Some(m) = rng.pick(&ms) {
                            let i = l.capture_dispatch(m).unwrap();
                            let (mut t, o) = machines[&m];
                            t.revoked = false;
                            t.epoch = l.epoch(o);
                            intents.insert(i, (t, m));
                        }
                    }
                    3 | 4 => {
                        // Receipts arrive in any order; sometimes a duplicate of one already consumed.
                        if rng.next().is_multiple_of(4) {
                            let stale = rng.next() % (l.next + 1);
                            if !intents.contains_key(&stale) {
                                assert!(l.capture_receipt(stale).is_err());
                            }
                        } else if let Some(i) = rng.pick(&is) {
                            let s = l.capture_receipt(i).unwrap();
                            let (t, _) = intents.remove(&i).unwrap();
                            snaps.insert(s, t);
                        }
                    }
                    5 => {
                        l.revoke(owner);
                        for (t, m) in intents.values_mut() {
                            if machines[m].1 == owner {
                                t.revoked = true;
                            }
                        }
                    }
                    6 => {
                        let s = l.import_legacy(owner);
                        snaps.insert(
                            s,
                            Truth { tainted: true, revoked: false, epoch: l.epoch(owner) },
                        );
                    }
                    7 | 8 => {
                        if let Some(s) = rng.pick(&ss) {
                            let kind = if rng.next().is_multiple_of(2) {
                                Boot::Restore
                            } else {
                                Boot::Fork
                            };
                            let c = if rng.next().is_multiple_of(3) {
                                Containment::Enforced
                            } else {
                                Containment::Unavailable
                            };
                            let snap = l.snapshot(s).unwrap().clone();
                            let before: Vec<u64> = OWNERS.iter().map(|o| l.epoch(o)).collect();
                            let t = snaps[&s];
                            match l.boot(s, owner, kind, c) {
                                Admission::Admit(m) | Admission::LegacyCompat(m) => {
                                    assert_eq!(
                                        snap.state,
                                        State::Published,
                                        "seed {seed}: booted unpublished"
                                    );
                                    assert!(
                                        !t.revoked,
                                        "seed {seed}: booted a capture raced by revocation"
                                    );
                                    if t.tainted {
                                        assert_eq!(
                                            snap.owner, owner,
                                            "seed {seed}: tainted snapshot left its owner"
                                        );
                                        if snap.class == Class::PrivateCheckpoint {
                                            assert_eq!(
                                                c,
                                                Containment::Enforced,
                                                "seed {seed}: uncontained"
                                            );
                                            assert_eq!(
                                                t.epoch,
                                                l.epoch(owner),
                                                "seed {seed}: stale grants"
                                            );
                                        }
                                    }
                                    machines.insert(
                                        m,
                                        (Truth { tainted: t.tainted, ..Truth::default() }, owner),
                                    );
                                }
                                Admission::Refused(_) => {}
                            }
                            let after: Vec<u64> = OWNERS.iter().map(|o| l.epoch(o)).collect();
                            assert_eq!(before, after, "seed {seed}: boot moved an epoch");
                        }
                    }
                    _ => {
                        if let Some(s) = rng.pick(&ss) {
                            if rng.next().is_multiple_of(2) {
                                l.delete(s).unwrap();
                            } else {
                                let _ = l.deletion_confirmed(s);
                            }
                        }
                    }
                }
                for o in OWNERS {
                    let e = l.epoch(o);
                    let seen = epochs_seen.entry(o).or_insert(0);
                    assert!(e >= *seen, "seed {seed}: epoch went back");
                    *seen = e;
                }
                for (&s, t) in &snaps {
                    if l.cache_admit(s).is_ok() {
                        checked += 1;
                        assert!(
                            !t.tainted,
                            "seed {seed}: tainted snapshot {s} admitted to the cache"
                        );
                        assert!(
                            !t.revoked,
                            "seed {seed}: revocation-raced snapshot {s} admitted to the cache"
                        );
                        assert_eq!(l.snapshot(s).unwrap().state, State::Published);
                    }
                }
            }
        }
        assert!(checked > 10_000, "schedules exercised too few cache admissions: {checked}");
    }
}
