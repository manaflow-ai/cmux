//! What happens in the middle of a round: saves on the VM, reported while the leader waits for an
//! answer, and saves on the Mac meanwhile. The VM's side is a script on the wire, so
//! each case falls at exactly the same point every time.
#![cfg(unix)]

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::thread;
use std::time::Duration;

use cmux_live_sync::proto::{self, Item, Msg, WireOp};
use cmux_live_sync::replica::{Hash, Replica, hash_of};
use cmux_live_sync::{Event, Leader};
use crossbeam_channel::unbounded;

/// The wait of the leader's that a test's save falls into: it arrives after the request did, and is
/// reported before the answer.
#[derive(Clone, Copy, PartialEq)]
enum During {
    Fetch,
    SecondBatch,
}

struct Settled {
    mac: BTreeMap<String, String>,
    vm: BTreeMap<String, String>,
    /// Every synced state the leader told the VM, in order.
    synced: Vec<(String, Option<Hash>)>,
}

impl Settled {
    fn both_hold(&self, contents: &[&str]) {
        assert_eq!(self.mac, self.vm);
        let held: BTreeSet<&str> = self.mac.values().map(String::as_str).collect();
        assert_eq!(held, contents.iter().copied().collect(), "{:?}", self.mac);
    }
}

fn state(text: &str) -> Hash {
    hash_of(text.as_bytes(), false, false)
}

fn files(root: &Path) -> BTreeMap<String, String> {
    fs::read_dir(root)
        .unwrap()
        .map(|e| e.unwrap())
        .map(|e| {
            let name = e.file_name().into_string().unwrap();
            (name, fs::read_to_string(e.path()).unwrap())
        })
        .collect()
}

/// Starts a leader on a Mac folder and a VM folder that last agreed on `base`, and returns both once
/// the leader has nothing left to do. `meanwhile` runs once, in the wait named by `during`, with the
/// round decided; what it saves on the VM is reported before the leader has its answer.
fn settle(
    during: During,
    base: &[(&str, &str)],
    mac: &[(&str, &str)],
    vm: &[(&str, &str)],
    meanwhile: impl Fn(&Path, &Path) + Sync,
) -> Settled {
    let dirs = tempfile::tempdir().unwrap();
    let (mac_root, vm_root) = (dirs.path().join("mac"), dirs.path().join("vm"));
    for (root, held) in [(&mac_root, mac), (&vm_root, vm)] {
        fs::create_dir_all(root).unwrap();
        for (name, text) in held {
            fs::write(root.join(name), text).unwrap();
        }
    }
    let tree = base.iter().map(|(name, text)| ((*name).to_owned(), state(text))).collect();
    let (ours, theirs) = UnixStream::pair().unwrap();
    let (events_tx, events) = unbounded();
    let (stop, stopped) = unbounded();
    let synced = thread::scope(|scope| {
        let vm = scope
            .spawn(|| serve(theirs, &vm_root, tree, during, || meanwhile(&mac_root, &vm_root)));
        let state_dir = dirs.path().join("state");
        let mut leader = Leader::new(&mac_root, state_dir, events_tx).unwrap();
        scope.spawn(move || {
            let (reader, close) = (ours.try_clone().unwrap(), ours.try_clone().unwrap());
            leader.session(
                reader,
                ours,
                move || {
                    let _ = close.shutdown(std::net::Shutdown::Both);
                },
                &stopped,
            )
        });
        loop {
            match events.recv_timeout(Duration::from_secs(20)).expect("the leader settles") {
                Event::Online { .. } => break,
                Event::Alert { reason } => panic!("{reason}"),
                _ => {}
            }
        }
        stop.send(()).unwrap();
        vm.join().unwrap()
    });
    Settled { mac: files(&mac_root), vm: files(&vm_root), synced }
}

/// The VM's side until the link closes: the real folder and the real compare-and-swap, without a
/// watcher, so nothing is reported at any other time.
fn serve(
    mut link: UnixStream,
    root: &Path,
    tree: Vec<(String, Hash)>,
    during: During,
    meanwhile: impl Fn(),
) -> Vec<(String, Option<Hash>)> {
    let mut replica = Replica::new(root).unwrap();
    replica.full_scan();
    let id = Some("base".to_owned());
    let hello = Msg::Hello { protocol: proto::PROTOCOL, synced: id, protocol_min: None };
    proto::write_frame(&mut link, &hello, &[]).unwrap();
    let known = Msg::SyncedTree { id: "base".into(), tree };
    proto::write_frame(&mut link, &known, &[]).unwrap();
    let entries = replica.tree().into_iter().map(|(p, h)| (p, Some(h))).collect();
    let all = Msg::State { full: true, entries, alerts: vec![] };
    proto::write_frame(&mut link, &all, &[]).unwrap();
    let (mut fetches, mut batches) = (0, 0);
    let mut synced = vec![];
    while let Ok((msg, body)) = proto::read_frame(&mut link) {
        let now = match msg {
            Msg::Fetch { .. } => {
                fetches += 1;
                during == During::Fetch && fetches == 1
            }
            Msg::Apply { .. } => {
                batches += 1;
                during == During::SecondBatch && batches == 2
            }
            _ => false,
        };
        if now {
            meanwhile();
            let changed = replica.full_scan();
            let entries = changed.into_iter().map(|p| (p.clone(), replica.get(&p).cloned()));
            let report = Msg::State { full: false, entries: entries.collect(), alerts: vec![] };
            proto::write_frame(&mut link, &report, &[]).unwrap();
        }
        match msg {
            Msg::Fetch { id, paths } => {
                let (mut items, mut out) = (vec![], vec![]);
                for path in paths {
                    let (hash, bytes) = replica.read(&path).unwrap().unzip();
                    let bytes = bytes.unwrap_or_default();
                    items.push(Item { path, hash, len: bytes.len() as u64 });
                    out.extend(bytes);
                }
                proto::write_frame(&mut link, &Msg::Blobs { id, items }, &out).unwrap();
            }
            Msg::Apply { id, ops } => {
                let lens = ops.iter().map(|op| match op {
                    WireOp::Write { len, .. } => *len,
                    WireOp::Delete { .. } => 0,
                });
                let parts = proto::split_body(&body, lens).unwrap();
                let outcomes = ops
                    .iter()
                    .zip(parts)
                    .map(|(op, bytes)| match op {
                        WireOp::Write { path, expect, hash, .. } => {
                            replica.write(path, expect.as_deref(), hash, bytes)
                        }
                        WireOp::Delete { path, expect } => replica.delete(path, expect),
                    })
                    .collect();
                proto::write_frame(&mut link, &Msg::Applied { id, outcomes }, &[]).unwrap();
            }
            Msg::Synced { changes, .. } => synced.extend(changes),
            _ => {}
        }
    }
    synced
}

/// The Mac's edit was decided on against the version both sides knew. The VM's own edit arrives
/// before the write goes out, and the write must not take that one for the version it replaces.
#[test]
fn a_save_reported_in_the_middle_of_a_round_is_not_written_over() {
    let settled = settle(
        During::Fetch,
        &[("a", "base\n")],
        &[("a", "mac\n")],
        &[("a", "base\n"), ("other", "fetched\n")],
        |_, vm| fs::write(vm.join("a"), "vm\n").unwrap(),
    );
    settled.both_hold(&["fetched\n", "mac\n", "vm\n"]);
}

/// The same for a delete on the Mac.
#[test]
fn a_save_reported_in_the_middle_of_a_round_is_not_deleted() {
    let settled = settle(
        During::Fetch,
        &[("a", "base\n")],
        &[],
        &[("a", "base\n"), ("other", "fetched\n")],
        |_, vm| fs::write(vm.join("a"), "vm\n").unwrap(),
    );
    settled.both_hold(&["fetched\n", "vm\n"]);
}

/// The Mac's writes go out in batches. A save on the VM after the first one landed is reported while
/// the leader waits for the second, and is newer than what the first one's answer said.
#[test]
fn a_save_reported_between_two_batches_reaches_the_mac() {
    let big = |c: &str| c.repeat(proto::BATCH_BYTES / 2 + 1);
    let (b, c) = (big("b"), big("c"));
    let settled =
        settle(During::SecondBatch, &[], &[("a", "mac\n"), ("b", &b), ("c", &c)], &[], |_, vm| {
            assert_eq!(fs::read_to_string(vm.join("a")).unwrap(), "mac\n");
            fs::write(vm.join("a"), "vm\n").unwrap();
        });
    assert_eq!((&*settled.mac["a"], &*settled.vm["a"]), ("vm\n", "vm\n"));
    assert!(settled.mac == settled.vm && settled.mac.len() == 3);
}

/// A file the leader asked for changed before its bytes went out: they are the newer version's, and
/// must not be recorded as the older one the round was decided on.
#[test]
fn bytes_are_never_recorded_as_another_version() {
    let settled = settle(During::Fetch, &[], &[], &[("a", "one\n")], |_, vm| {
        fs::write(vm.join("a"), "two\n").unwrap();
    });
    settled.both_hold(&["two\n"]);
    assert_eq!(settled.synced, [("a".to_owned(), Some(state("two\n")))]);
}

/// The name for the Mac's copy of a conflict was free when the round was decided and is taken when
/// it is written: the conflict takes the next name instead of staying as it is.
#[test]
fn a_conflict_is_kept_although_its_copys_name_was_just_taken() {
    let settled = settle(During::Fetch, &[], &[("a", "mac\n")], &[("a", "vm\n")], |mac, _| {
        fs::write(mac.join("a.cmux-sync-conflict"), "someone's\n").unwrap();
    });
    settled.both_hold(&["mac\n", "someone's\n", "vm\n"]);
    assert_eq!(settled.mac["a"], "vm\n");
}

/// The other direction: the Mac's file is saved while the VM's version of it is on its way.
#[test]
fn a_save_on_the_mac_in_the_middle_of_a_round_is_not_written_over() {
    let vm = [("a", "vm\n")];
    let save = |mac: &Path, _: &Path| fs::write(mac.join("a"), "mac\n").unwrap();
    // Unchanged on the Mac until then, deleted there, and already in conflict.
    for before in [&[("a", "base\n")][..], &[], &[("a", "earlier\n")]] {
        let settled = settle(During::Fetch, &[("a", "base\n")], before, &vm, save);
        settled.both_hold(&["mac\n", "vm\n"]);
    }
}

/// The VM deleted the file, and the Mac saves it before the delete is carried over.
#[test]
fn a_save_on_the_mac_in_the_middle_of_a_round_is_not_deleted() {
    let settled = settle(
        During::Fetch,
        &[("a", "base\n")],
        &[("a", "base\n")],
        &[("other", "fetched\n")],
        |mac, _| fs::write(mac.join("a"), "mac\n").unwrap(),
    );
    settled.both_hold(&["fetched\n", "mac\n"]);
}

/// The Mac saves again before its first save went out: only the newer one does.
#[test]
fn a_second_save_on_the_mac_goes_out_instead_of_the_first() {
    let settled = settle(
        During::Fetch,
        &[("a", "base\n")],
        &[("a", "first\n")],
        &[("a", "base\n"), ("other", "fetched\n")],
        |mac, _| fs::write(mac.join("a"), "second\n").unwrap(),
    );
    settled.both_hold(&["fetched\n", "second\n"]);
}

/// A rename is a delete and a new file. The VM renames what the Mac has just edited: the edit stays,
/// and so does the renamed file.
#[test]
fn an_edit_outlives_a_rename_in_the_middle_of_a_round() {
    let settled = settle(
        During::Fetch,
        &[("a", "base\n")],
        &[("a", "mac\n")],
        &[("a", "base\n"), ("other", "fetched\n")],
        |_, vm| fs::rename(vm.join("a"), vm.join("b")).unwrap(),
    );
    settled.both_hold(&["base\n", "fetched\n", "mac\n"]);
    assert_eq!((&*settled.mac["a"], &*settled.mac["b"]), ("mac\n", "base\n"));
}
