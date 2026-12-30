//! Property tests over random delta streams: two Macs whose sidebars change
//! through the daemon's reducer (moves, pins, groups, folds, archive,
//! opens and closes) while their rows change values and Needs You, the
//! phone folds groups, links come and go, batches are lost and repeated,
//! and the main thread takes frames at random points. After every step and
//! at the end:
//!
//! - every frame is a batch UIKit takes, worked out from what the list
//!   shows, and reaches its target (`Screen::apply`);
//! - once the frames are taken, no cell shows a value older than the store
//!   holds (`Screen::assert_fresh`);
//! - the list is the oracle's: the Macs' sidebar order outside Needs You,
//!   by plain document walks, and the store's incremental plan equals one
//!   built from scratch;
//! - a reopened store paints the same list with the Macs cached.

use crate::common;

use cmux_layout_reducer::sidebar_doc::{Doc, GroupPatch, Op, Patch, Target, machine_section_id};
use cmux_mobile_workspaces_list::store::{MacState, WorkspacesList};
use common::*;
use proptest::prelude::*;

#[derive(Debug, Clone)]
enum Step {
    /// The Mac moves a row (`at`) before another top-level row (`to`), or into a group.
    Move {
        mac: usize,
        at: usize,
        to: usize,
        into_group: bool,
    },
    Pin {
        mac: usize,
        at: usize,
    },
    Unpin {
        mac: usize,
        at: usize,
    },
    Group {
        mac: usize,
        at: usize,
        size: usize,
    },
    Ungroup {
        mac: usize,
        at: usize,
    },
    MacFold {
        mac: usize,
        at: usize,
        folded: bool,
    },
    SortByName {
        mac: usize,
        at: usize,
        on: bool,
    },
    Archive {
        mac: usize,
        at: usize,
    },
    Open {
        mac: usize,
        adopt: bool,
    },
    Close {
        mac: usize,
        at: usize,
    },
    Title {
        mac: usize,
        at: usize,
        title: u8,
    },
    Shape {
        mac: usize,
        at: usize,
    },
    /// The app sees a row close and come back with a new value before the
    /// list shows it gone (`remove_rows` then `upsert_rows`, or two resets),
    /// with a plan in between or not.
    Blip {
        mac: usize,
        at: usize,
        via_reset: bool,
        prepare_between: bool,
    },
    NeedsYou {
        mac: usize,
        at: usize,
        on: bool,
    },
    /// The app's full re-read of a Mac's rows.
    Reset {
        mac: usize,
    },
    PhoneFold {
        mac: usize,
        at: usize,
        folded: bool,
    },
    Link {
        mac: usize,
        state: u8,
    },
    /// The next published batch of this Mac is lost (the next one refetches).
    Drop {
        mac: usize,
    },
    /// The last delivered batch arrives again.
    Repeat {
        mac: usize,
    },
    /// The background queue plans.
    Prepare,
    /// The main thread takes a frame.
    Frame,
}

fn step() -> impl Strategy<Value = Step> {
    let mac = 0usize..2;
    let at = 0usize..64;
    prop_oneof![
        4 => (mac.clone(), at.clone(), at.clone(), any::<bool>()).prop_map(|(mac, at, to, into_group)| Step::Move { mac, at, to, into_group }),
        1 => (mac.clone(), at.clone()).prop_map(|(mac, at)| Step::Pin { mac, at }),
        1 => (mac.clone(), at.clone()).prop_map(|(mac, at)| Step::Unpin { mac, at }),
        1 => (mac.clone(), at.clone(), 1usize..4).prop_map(|(mac, at, size)| Step::Group { mac, at, size }),
        1 => (mac.clone(), at.clone()).prop_map(|(mac, at)| Step::Ungroup { mac, at }),
        1 => (mac.clone(), at.clone(), any::<bool>()).prop_map(|(mac, at, folded)| Step::MacFold { mac, at, folded }),
        1 => (mac.clone(), at.clone(), any::<bool>()).prop_map(|(mac, at, on)| Step::SortByName { mac, at, on }),
        1 => (mac.clone(), at.clone()).prop_map(|(mac, at)| Step::Archive { mac, at }),
        2 => (mac.clone(), any::<bool>()).prop_map(|(mac, adopt)| Step::Open { mac, adopt }),
        2 => (mac.clone(), at.clone()).prop_map(|(mac, at)| Step::Close { mac, at }),
        4 => (mac.clone(), at.clone(), 0u8..6).prop_map(|(mac, at, title)| Step::Title { mac, at, title }),
        2 => (mac.clone(), at.clone()).prop_map(|(mac, at)| Step::Shape { mac, at }),
        2 => (mac.clone(), at.clone(), any::<bool>(), any::<bool>()).prop_map(
            |(mac, at, via_reset, prepare_between)| Step::Blip { mac, at, via_reset, prepare_between }
        ),
        3 => (mac.clone(), at.clone(), any::<bool>()).prop_map(|(mac, at, on)| Step::NeedsYou { mac, at, on }),
        1 => mac.clone().prop_map(|mac| Step::Reset { mac }),
        2 => (mac.clone(), at, any::<bool>()).prop_map(|(mac, at, folded)| Step::PhoneFold { mac, at, folded }),
        1 => (mac.clone(), 0u8..6).prop_map(|(mac, state)| Step::Link { mac, state }),
        1 => mac.clone().prop_map(|mac| Step::Drop { mac }),
        1 => mac.prop_map(|mac| Step::Repeat { mac }),
        4 => Just(Step::Prepare),
        4 => Just(Step::Frame),
    ]
}

struct World {
    macs: Vec<FakeMac>,
    states: Vec<MacState>,
    /// The phone's folds as the oracle keeps them.
    folds: OracleFolds,
    dropping: Vec<bool>,
    last: Vec<Option<serde_json::Value>>,
    /// The document the store holds of each Mac.
    held: Vec<Doc>,
}

impl World {
    fn new() -> World {
        let macs = vec![FakeMac::new("ma", "SA", 4, 2, 3, 1), FakeMac::new("mb", "SB", 3, 1, 2, 1)];
        let held = macs.iter().map(|mac| mac.doc.clone()).collect();
        World {
            macs,
            states: vec![MacState::Live, MacState::Live],
            folds: OracleFolds::new(),
            dropping: vec![false, false],
            last: vec![None, None],
            held,
        }
    }

    fn infos(&self) -> Vec<cmux_mobile_workspaces_list::store::MacInfo> {
        self.macs.iter().zip(&self.states).map(|(mac, state)| mac.info(*state)).collect()
    }

    fn oracle(&mut self) -> Vec<String> {
        let with: Vec<(&FakeMac, &Doc, MacState)> = self
            .macs
            .iter()
            .zip(&self.held)
            .zip(self.states.iter().copied())
            .map(|((m, d), s)| (m, d, s))
            .collect();
        oracle_with(&with, &mut self.folds)
    }

    /// The store plans: it learns the folds of groups it sees for the first time.
    fn prepare(&mut self, store: &WorkspacesList) {
        store.prepare();
        for (mac, doc) in self.macs.iter().zip(&self.held) {
            learn_folds(&mac.mac, &mac.session, doc, &mut self.folds);
        }
    }

    /// Delivers what the Mac published, losing one batch when asked.
    fn deliver(&mut self, store: &WorkspacesList, m: usize) {
        let mac = &mut self.macs[m];
        for batch in std::mem::take(&mut mac.outbox) {
            if std::mem::take(&mut self.dropping[m]) {
                continue;
            }
            let reply = store.apply_doc_batch(&mac.mac, &serde_json::to_vec(&batch).unwrap());
            assert!(reply.error.is_none(), "{reply:?}");
            if reply.refetch {
                assert!(store.load_doc(&mac.mac, &mac.sidebar_get()).ok);
            }
            self.held[m] = mac.doc.clone();
            self.last[m] = Some(batch);
        }
    }

    fn run(&mut self, store: &WorkspacesList, screen: &mut Screen, step: &Step) {
        match *step {
            Step::Move { mac: m, at, to, into_group } => {
                let mac = &mut self.macs[m];
                let placed = mac.placed();
                if placed.is_empty() {
                    return;
                }
                let item = mac.item_of(&placed[at % placed.len()]);
                let groups = mac.groups();
                let to = if into_group && !groups.is_empty() {
                    let mut target = Target::end(&machine_section_id(&mac.session));
                    target.parent = Some(groups[to % groups.len()].clone());
                    target
                } else {
                    mac.top_target(to)
                };
                mac.apply(vec![Op::Move { items: vec![item], to }]);
                self.deliver(store, m);
            }
            Step::Pin { mac: m, at } | Step::Unpin { mac: m, at } => {
                let mac = &mut self.macs[m];
                let placed = mac.placed();
                if placed.is_empty() {
                    return;
                }
                let item = mac.item_of(&placed[at % placed.len()]);
                let op = if matches!(step, Step::Pin { .. }) {
                    Op::Pin { items: vec![item] }
                } else {
                    Op::Unpin { items: vec![item] }
                };
                mac.apply(vec![op]);
                self.deliver(store, m);
            }
            Step::Group { mac: m, at, size } => {
                let mac = &mut self.macs[m];
                let placed = mac.placed();
                if placed.is_empty() {
                    return;
                }
                let items: Vec<String> =
                    (0..size).map(|n| mac.item_of(&placed[(at + n) % placed.len()])).collect();
                let name = format!("New {at}");
                mac.apply(vec![Op::GroupCreate {
                    id: None,
                    name,
                    color: None,
                    icon: None,
                    profile: None,
                    items,
                    to: None,
                }]);
                self.deliver(store, m);
            }
            Step::Ungroup { mac: m, at } => {
                let mac = &mut self.macs[m];
                let groups = mac.groups();
                if groups.is_empty() {
                    return;
                }
                mac.apply(vec![Op::GroupUngroup { id: groups[at % groups.len()].clone() }]);
                self.deliver(store, m);
            }
            Step::MacFold { mac: m, at, folded } => {
                let mac = &mut self.macs[m];
                let groups = mac.groups();
                if groups.is_empty() {
                    return;
                }
                let patch = GroupPatch { collapsed: Some(folded), ..GroupPatch::default() };
                mac.apply(vec![Op::GroupUpdate { id: groups[at % groups.len()].clone(), patch }]);
                self.deliver(store, m);
            }
            Step::SortByName { mac: m, at, on } => {
                let mac = &mut self.macs[m];
                let groups = mac.groups();
                if groups.is_empty() {
                    return;
                }
                let sort = if on { Patch::Set("name".to_owned()) } else { Patch::Clear };
                let patch = GroupPatch { sort, ..GroupPatch::default() };
                mac.apply(vec![Op::GroupUpdate { id: groups[at % groups.len()].clone(), patch }]);
                self.deliver(store, m);
            }
            Step::Archive { mac: m, at } => {
                let mac = &mut self.macs[m];
                let placed = mac.placed();
                if placed.is_empty() {
                    return;
                }
                let item = mac.item_of(&placed[at % placed.len()]);
                mac.apply(vec![Op::Archive { items: vec![item] }]);
                self.deliver(store, m);
            }
            Step::Open { mac: m, adopt } => {
                let mac = &mut self.macs[m];
                let ws = mac.open();
                store.upsert_rows(&mac.mac, vec![ws.input()]);
                if adopt {
                    let refs = vec![reference(&mac.session, ws.resource.as_deref().unwrap())];
                    mac.apply(vec![Op::Adopt { refs, to: None }]);
                    self.deliver(store, m);
                }
            }
            Step::Close { mac: m, at } => {
                let mac = &mut self.macs[m];
                if let Some(ws) = mac.close(at) {
                    store.remove_rows(&mac.mac, vec![ws.key]);
                }
                self.deliver(store, m);
            }
            Step::Title { mac: m, at, title } => {
                let mac = &mut self.macs[m];
                if let Some(ws) = mac.ws_mut(at) {
                    ws.title = ["alpha", "Beta", "beta 2", "beta 10", "gamma", "Alpha"]
                        [title as usize]
                        .into();
                    ws.rev += 1;
                    let input = ws.input();
                    store.upsert_rows(&mac.mac, vec![input]);
                }
            }
            Step::Shape { mac: m, at } => {
                let mac = &mut self.macs[m];
                if let Some(ws) = mac.ws_mut(at) {
                    ws.shape = (ws.shape + 1) % 3;
                    ws.rev += 1;
                    let input = ws.input();
                    store.upsert_rows(&mac.mac, vec![input]);
                }
            }
            Step::Blip { mac: m, at, via_reset, prepare_between } => {
                let Some(key) = self.macs[m].ws_mut(at).map(|ws| ws.key.clone()) else {
                    return;
                };
                let mac = &self.macs[m];
                if via_reset {
                    let rest = mac.live.iter().filter(|ws| ws.key != key).map(|ws| ws.input());
                    store.reset_rows(&mac.mac, rest.collect());
                } else {
                    store.remove_rows(&mac.mac, vec![key.clone()]);
                }
                if prepare_between {
                    self.prepare(store);
                }
                let mac = &mut self.macs[m];
                if let Some(ws) = mac.live.iter_mut().find(|ws| ws.key == key) {
                    ws.shape = (ws.shape + 1) % 3;
                    ws.rev += 1;
                }
                if via_reset {
                    send_rows(store, mac);
                } else if let Some(ws) = mac.live.iter().find(|ws| ws.key == key) {
                    store.upsert_rows(&mac.mac, vec![ws.input()]);
                    // An upsert lists an arriving row last; the daemon's
                    // re-read puts it back in its place (values unchanged).
                    send_rows(store, mac);
                }
            }
            Step::NeedsYou { mac: m, at, on } => {
                let mac = &mut self.macs[m];
                if let Some(ws) = mac.ws_mut(at) {
                    ws.needs_you = on;
                    ws.rev += 1;
                    let input = ws.input();
                    store.upsert_rows(&mac.mac, vec![input]);
                }
            }
            Step::Reset { mac: m } => send_rows(store, &self.macs[m]),
            Step::PhoneFold { mac: m, at, folded } => {
                let mac = &self.macs[m];
                let groups = mac.groups();
                if groups.is_empty() {
                    return;
                }
                let group = groups[at % groups.len()].clone();
                store.set_fold(&mac.mac, &group, folded);
                self.folds.insert((mac.mac.clone(), group), folded);
            }
            Step::Link { mac: m, state } => {
                self.states[m] = match state {
                    0 => MacState::Offline,
                    1 => MacState::Cached,
                    _ => MacState::Live,
                };
                store.set_macs(self.infos());
            }
            Step::Drop { mac: m } => self.dropping[m] = true,
            Step::Repeat { mac: m } => {
                if let Some(batch) = &self.last[m] {
                    let reply = store
                        .apply_doc_batch(&self.macs[m].mac, &serde_json::to_vec(batch).unwrap());
                    assert!(reply.ok, "a repeated batch is stale, not a gap: {reply:?}");
                }
            }
            Step::Prepare => self.prepare(store),
            Step::Frame => {
                if let Some(frame) = store.take_frame() {
                    screen.apply(store, &frame);
                }
            }
        }
    }
}

/// Everything settles: the queue plans, the main thread takes the frame.
fn settle(world: &mut World, store: &WorkspacesList, screen: &mut Screen) {
    world.prepare(store);
    screen.sync(store);
}

fn check(
    world: &mut World,
    store: &WorkspacesList,
    screen: &mut Screen,
) -> Result<(), TestCaseError> {
    settle(world, store, screen);
    screen.assert_fresh(store);
    let expected = world.oracle();
    prop_assert_eq!(&describe(&screen.plan), &expected, "the list is the Macs' order");
    prop_assert_eq!(&describe(&store.rebuild()), &expected, "incremental plan = plan from scratch");
    Ok(())
}

fn start(world: &mut World, store: &WorkspacesList) -> Screen {
    store.set_macs(world.infos());
    for mac in &world.macs {
        store.load_doc(&mac.mac, &mac.sidebar_get());
        send_rows(store, mac);
    }
    world.prepare(store);
    Screen::start(store)
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 256, ..ProptestConfig::default() })]

    #[test]
    fn no_stale_value_and_the_macs_order_after_any_stream(steps in prop::collection::vec(step(), 1..60)) {
        let mut world = World::new();
        let store = WorkspacesList::in_memory();
        let mut screen = start(&mut world, &store);
        check(&mut world, &store, &mut screen)?;
        for step in &steps {
            world.run(&store, &mut screen, step);
            // Between frames anything may be pending; what a cell shows is
            // never older than the frame it came from, and once the frame
            // lands it is the newest.
            if matches!(step, Step::Frame) {
                world.prepare(&store);
                screen.sync(&store);
                screen.assert_fresh(&store);
            }
        }
        check(&mut world, &store, &mut screen)?;
    }

    #[test]
    fn a_burst_is_one_frame_whatever_it_holds(steps in prop::collection::vec(step(), 1..80)) {
        let mut world = World::new();
        let store = WorkspacesList::in_memory();
        let mut screen = start(&mut world, &store);
        for step in steps.iter().filter(|s| !matches!(s, Step::Frame)) {
            world.run(&store, &mut screen, step);
        }
        world.prepare(&store);
        if let Some(frame) = store.take_frame() {
            screen.apply(&store, &frame);
        }
        prop_assert!(store.take_frame().is_none(), "one frame per burst");
        screen.assert_fresh(&store);
        prop_assert_eq!(describe(&screen.plan), world.oracle());
    }

    #[test]
    fn the_disk_paints_the_last_list_after_any_stream(steps in prop::collection::vec(step(), 1..40)) {
        let dir = tempfile::tempdir().unwrap();
        let mut world = World::new();
        {
            let store = WorkspacesList::open(dir.path()).unwrap();
            let mut screen = start(&mut world, &store);
            for step in &steps {
                world.run(&store, &mut screen, step);
            }
            settle(&mut world, &store, &mut screen);
            store.flush();
        }
        // Reopened: every live Mac cached, its last document, rows and folds.
        let store = WorkspacesList::open(dir.path()).unwrap();
        let cached: Vec<MacState> = world
            .states
            .iter()
            .map(|state| if *state == MacState::Live { MacState::Cached } else { *state })
            .collect();
        let with: Vec<(&FakeMac, &Doc, MacState)> =
            world.macs.iter().zip(&world.held).zip(cached).map(|((m, d), s)| (m, d, s)).collect();
        let expected = oracle_with(&with, &mut world.folds);
        prop_assert_eq!(describe(&store.shown().plan), expected);
        let screen = Screen::start(&store);
        screen.assert_fresh(&store);
    }
}
