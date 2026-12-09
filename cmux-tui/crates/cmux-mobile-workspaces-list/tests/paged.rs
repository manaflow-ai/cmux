//! The list in pages from one snapshot, with anchor deltas after it
//! (`paged.rs`), against a Mac whose list keeps changing while the phone
//! loads. After every page or delta the phone takes, in any interleaving:
//!
//! - what the phone draws is exactly the Mac's list's prefix as of the last
//!   delta it applied, entries and row values both (nothing stale, nothing
//!   dropped, a header always above its members);
//! - a row drawn stays where it is when more pages land (no row moves when
//!   the list goes whole);
//! - once every page and delta is in, the phone's list is the Mac's.
//!
//! The Mac's list comes from `display::display_sequence`, the function the
//! phone's store plans from, in both presentations.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use cmux_mobile_workspaces_list::display::{
    DisplayEntry, MacSlot, Presentation, SequenceOptions, display_sequence,
};
use cmux_mobile_workspaces_list::order::{Entry, MacOrder};
use cmux_mobile_workspaces_list::paged::{
    Delta, Op, PagedList, Row, Shown, Snapshot, apply_order, delta_ops,
};
use proptest::prelude::*;

const MAC: &str = "mac-1";

/// A fake Mac: loose rows and groups of rows in sidebar order, some pinned,
/// some needing you, each with a value.
#[derive(Debug, Clone)]
struct Mac {
    /// Top-level items: a loose workspace (`None` group) or a group with members.
    items: Vec<Item>,
    pinned: Vec<String>,
    needs: HashSet<String>,
    titles: HashMap<String, String>,
    next: u64,
}

#[derive(Debug, Clone)]
enum Item {
    Loose(String),
    Group { id: String, name: String, members: Vec<String> },
}

impl Mac {
    fn new(loose: usize, groups: usize, per_group: usize) -> Mac {
        let mut mac = Mac {
            items: Vec::new(),
            pinned: Vec::new(),
            needs: HashSet::new(),
            titles: HashMap::new(),
            next: 0,
        };
        for g in 0..groups {
            let members = (0..per_group).map(|_| mac.fresh()).collect();
            mac.items.push(Item::Group {
                id: format!("grp{g}"),
                name: format!("Group {g}"),
                members,
            });
        }
        for _ in 0..loose {
            let id = mac.fresh();
            mac.items.push(Item::Loose(id));
        }
        mac
    }

    fn fresh(&mut self) -> String {
        self.next += 1;
        let id = format!("ws{}", self.next);
        self.titles.insert(id.clone(), format!("Workspace {}", self.next));
        id
    }

    fn all(&self) -> Vec<String> {
        let mut out = Vec::new();
        for item in &self.items {
            match item {
                Item::Loose(id) => out.push(id.clone()),
                Item::Group { members, .. } => out.extend(members.iter().cloned()),
            }
        }
        out.extend(self.pinned.iter().cloned());
        out
    }

    fn order(&self) -> MacOrder {
        let mut order = MacOrder {
            pinned: self.pinned.iter().map(|s| Arc::from(s.as_str())).collect(),
            ..Default::default()
        };
        for item in &self.items {
            match item {
                Item::Loose(id) => order.rows.push(Entry::Workspace {
                    id: Arc::from(id.as_str()),
                    depth: 0,
                    hidden: false,
                    group: None,
                }),
                Item::Group { id, name, members } => {
                    let at = order.rows.len();
                    order.rows.push(Entry::Group {
                        item: Arc::from(id.as_str()),
                        name: Arc::from(name.as_str()),
                        depth: 0,
                        folded: false,
                        hidden: false,
                        parent: None,
                    });
                    for m in members {
                        order.rows.push(Entry::Workspace {
                            id: Arc::from(m.as_str()),
                            depth: 1,
                            hidden: false,
                            group: Some(at),
                        });
                    }
                }
            }
        }
        order
    }

    fn sequence(&self, presentation: Presentation) -> Vec<DisplayEntry> {
        let order = self.order();
        let slots = [MacSlot { mac: MAC, order: &order, live: true }];
        let needs = self.needs.clone();
        display_sequence(
            &slots,
            SequenceOptions { presentation, other_sections_shown: false },
            &mut |_, id| needs.contains(id),
        )
    }

    fn rows(&self) -> HashMap<String, Row> {
        self.all()
            .into_iter()
            .map(|id| {
                let row = serde_json::json!({
                    "title": self.titles[&id],
                    "needs_you": self.needs.contains(&id),
                });
                (format!("w\u{1f}{MAC}\u{1f}{id}"), row)
            })
            .collect()
    }

    fn change(&mut self, change: &Change) {
        let all = self.all();
        if all.is_empty() {
            return;
        }
        let pick = |n: usize| all[n % all.len()].clone();
        match change {
            Change::Rename(n) => {
                let id = pick(*n);
                let t = format!("{} *", self.titles[&id]);
                self.titles.insert(id, t);
            }
            Change::ToggleNeeds(n) => {
                let id = pick(*n);
                if !self.needs.remove(&id) {
                    self.needs.insert(id);
                }
            }
            Change::Move { from, to } => {
                let id = pick(*from);
                self.take(&id);
                let at = to % (self.items.len() + 1);
                self.items.insert(at, Item::Loose(id));
            }
            Change::IntoGroup { from, group } => {
                let id = pick(*from);
                self.take(&id);
                let groups: Vec<usize> = self
                    .items
                    .iter()
                    .enumerate()
                    .filter(|(_, i)| matches!(i, Item::Group { .. }))
                    .map(|(i, _)| i)
                    .collect();
                if let Some(&g) = groups.get(group % groups.len().max(1))
                    && let Item::Group { members, .. } = &mut self.items[g]
                {
                    members.insert(0, id);
                } else {
                    self.items.push(Item::Loose(id));
                }
            }
            Change::Pin(n) => {
                let id = pick(*n);
                self.take(&id);
                self.pinned.push(id);
            }
            Change::Add(to) => {
                let id = self.fresh();
                let at = to % (self.items.len() + 1);
                self.items.insert(at, Item::Loose(id));
            }
            Change::Close(n) => {
                let id = pick(*n);
                self.take(&id);
                self.needs.remove(&id);
            }
        }
    }

    fn take(&mut self, id: &str) {
        self.pinned.retain(|x| x != id);
        self.items.retain(|i| !matches!(i, Item::Loose(x) if x == id));
        for item in &mut self.items {
            if let Item::Group { members, .. } = item {
                members.retain(|x| x != id);
            }
        }
    }
}

#[derive(Debug, Clone)]
enum Change {
    Rename(usize),
    ToggleNeeds(usize),
    Move { from: usize, to: usize },
    IntoGroup { from: usize, group: usize },
    Pin(usize),
    Add(usize),
    Close(usize),
}

fn change() -> impl Strategy<Value = Change> {
    prop_oneof![
        3 => any::<usize>().prop_map(Change::Rename),
        2 => any::<usize>().prop_map(Change::ToggleNeeds),
        2 => (any::<usize>(), any::<usize>()).prop_map(|(from, to)| Change::Move { from, to }),
        1 => (any::<usize>(), any::<usize>()).prop_map(|(from, group)| Change::IntoGroup { from, group }),
        1 => any::<usize>().prop_map(Change::Pin),
        1 => any::<usize>().prop_map(Change::Add),
        1 => any::<usize>().prop_map(Change::Close),
    ]
}

/// What reaches the phone next: the next page, or the next delta.
#[derive(Debug, Clone, Copy)]
enum Arrival {
    Page,
    Delta,
}

fn ids(entries: &[DisplayEntry]) -> Vec<String> {
    entries.iter().map(DisplayEntry::id).collect()
}

/// Runs one load: the Mac cuts S, then makes `changes` (one delta each),
/// while the phone takes pages and deltas in the order of `arrivals`.
fn run(
    presentation: Presentation,
    shape: (usize, usize, usize),
    changes: &[Change],
    arrivals: &[Arrival],
    budget: usize,
) {
    let mut mac = Mac::new(shape.0, shape.1, shape.2);
    let mut snapshot = Snapshot::new("S", 100, mac.sequence(presentation), mac.rows());
    let pages = snapshot.pages(budget);
    let opened = snapshot.opened(budget);
    // The Mac's list and rows as of each seq.
    let mut history: Vec<(Vec<DisplayEntry>, HashMap<String, Row>)> =
        vec![(mac.sequence(presentation), mac.rows())];
    let mut deltas: Vec<Delta> = Vec::new();
    for (n, c) in changes.iter().enumerate() {
        mac.change(c);
        let entries = mac.sequence(presentation);
        let rows = mac.rows();
        deltas.push(snapshot.advance(101 + n as u64, entries.clone(), rows.clone()));
        history.push((entries, rows));
    }

    let mut phone = PagedList::open(opened);
    let mut next_page = 1;
    let mut next_delta = 0;
    let mut shown_before: Vec<String> = Vec::new();
    let check = |phone: &PagedList, shown_before: &mut Vec<String>, moved_allowed: bool| {
        let applied = (phone.seq() - 100) as usize;
        let (truth, rows) = &history[applied];
        let visible: Vec<DisplayEntry> = phone.visible().into_iter().cloned().collect();
        assert!(visible.len() <= truth.len(), "draws more than the Mac has");
        assert_eq!(
            visible[..],
            truth[..visible.len()],
            "the drawn part is the Mac's list's prefix"
        );
        for entry in &visible {
            if let DisplayEntry::Workspace { .. } = entry {
                let id = entry.id();
                assert_eq!(phone.row(&id), rows.get(&id), "row {id} is the Mac's value now");
            }
        }
        let now = ids(&visible);
        if !moved_allowed {
            assert!(now.starts_with(shown_before), "a page moved a drawn row");
        }
        *shown_before = now;
    };
    check(&phone, &mut shown_before, true);
    let mut arrivals =
        arrivals.iter().copied().cycle().take(pages.len() + deltas.len() + arrivals.len());
    while next_page < pages.len() || next_delta < deltas.len() {
        let pick = arrivals.next().unwrap_or(Arrival::Page);
        let page = match pick {
            Arrival::Page if next_page < pages.len() => true,
            Arrival::Delta if next_delta < deltas.len() => false,
            _ => next_page < pages.len(),
        };
        if page {
            phone.add_page(pages[next_page].clone()).expect("S's page");
            next_page += 1;
            check(&phone, &mut shown_before, false);
        } else {
            phone.add_delta(deltas[next_delta].clone()).expect("the next seq");
            next_delta += 1;
            check(&phone, &mut shown_before, true);
        }
    }
    assert!(phone.is_whole(), "every page in: the list is whole");
    let (truth, rows) = history.last().expect("history");
    let visible: Vec<DisplayEntry> = phone.visible().into_iter().cloned().collect();
    assert_eq!(&visible, truth, "the phone's list is the Mac's");
    for (id, row) in rows {
        assert_eq!(phone.row(id), Some(row));
    }
}

fn arrival() -> impl Strategy<Value = Arrival> {
    prop_oneof![Just(Arrival::Page), Just(Arrival::Delta)]
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 256, ..ProptestConfig::default() })]

    /// Resolution 1 and 10: any interleaving of pages and deltas draws an
    /// exact prefix, never moves a drawn row for a page, and ends whole and
    /// equal to the Mac's list. Small pages, so most rows land late.
    #[test]
    fn pages_and_deltas_in_any_order_draw_the_macs_list(
        changes in prop::collection::vec(change(), 0..40),
        arrivals in prop::collection::vec(arrival(), 1..30),
        needs_first in any::<bool>(),
        loose in 0usize..20,
        groups in 0usize..5,
        per_group in 0usize..6,
        budget in 80usize..600,
    ) {
        let presentation = if needs_first { Presentation::NeedsYou } else { Presentation::Sidebar };
        run(presentation, (loose, groups, per_group), &changes, &arrivals, budget);
    }

    /// Resolution 2: the Mac's ops, applied as given, turn its last list into
    /// its new one, whatever moved.
    #[test]
    fn anchor_ops_turn_the_old_list_into_the_new(
        changes in prop::collection::vec(change(), 0..20),
        needs_first in any::<bool>(),
    ) {
        let presentation = if needs_first { Presentation::NeedsYou } else { Presentation::Sidebar };
        let mut mac = Mac::new(12, 3, 4);
        let old = mac.sequence(presentation);
        for c in &changes { mac.change(c); }
        let new = mac.sequence(presentation);
        let mut order = ids(&old);
        apply_order(&mut order, &delta_ops(&old, &new));
        prop_assert_eq!(order, ids(&new));
    }
}

/// A delta for a row in a page the phone does not have yet waits and lands
/// with its page (Aziz's edge case).
#[test]
fn a_change_to_a_row_not_loaded_lands_with_its_page() {
    let mut mac = Mac::new(30, 0, 0);
    let mut snapshot = Snapshot::new("S", 0, mac.sequence(Presentation::Sidebar), mac.rows());
    let pages = snapshot.pages(200);
    assert!(pages.len() > 3);
    let mut phone = PagedList::open(snapshot.opened(200));
    // The last row, far past the first page, is renamed.
    mac.change(&Change::Rename(29));
    let last = mac.all()[29].clone();
    phone
        .add_delta(snapshot.advance(1, mac.sequence(Presentation::Sidebar), mac.rows()))
        .expect("seq 1");
    let id = format!("w\u{1f}{MAC}\u{1f}{last}");
    assert!(!phone.visible().iter().any(|e| e.id() == id), "not drawn before its page");
    for page in pages.into_iter().skip(1) {
        phone.add_page(page).expect("page");
    }
    assert!(phone.is_whole());
    assert_eq!(
        phone.row(&id).and_then(|r| r["title"].as_str()),
        Some("Workspace 30 *"),
        "the rename, not S's value"
    );
}

/// A row moved past the loaded part leaves it, and comes back in place when
/// its page lands; a row moved within it is one op.
#[test]
fn a_move_past_the_loaded_part_leaves_it_and_comes_back_in_place() {
    let mut mac = Mac::new(30, 0, 0);
    let mut snapshot = Snapshot::new("S", 0, mac.sequence(Presentation::Sidebar), mac.rows());
    let pages = snapshot.pages(200);
    let mut phone = PagedList::open(snapshot.opened(200));
    let first = phone.visible().first().map(|e| e.id()).expect("a first row");
    // The first row moves to the end.
    mac.change(&Change::Move { from: 0, to: 29 });
    let delta = snapshot.advance(1, mac.sequence(Presentation::Sidebar), mac.rows());
    assert_eq!(
        delta.ops.iter().filter(|op| matches!(op, Op::Put { .. })).count(),
        1,
        "one op for one move"
    );
    phone.add_delta(delta).expect("seq 1");
    assert!(!phone.visible().iter().any(|e| e.id() == first), "it left the loaded part");
    for page in pages.into_iter().skip(1) {
        phone.add_page(page).expect("page");
    }
    assert_eq!(phone.visible().last().map(|e| e.id()), Some(first), "it is back, last");
}

/// A delta that skips a seq asks for a resync, never applies out of order.
#[test]
fn a_missing_delta_is_a_resync() {
    let mut mac = Mac::new(5, 0, 0);
    let mut snapshot = Snapshot::new("S", 7, mac.sequence(Presentation::Sidebar), mac.rows());
    let mut phone = PagedList::open(snapshot.opened(10_000));
    mac.change(&Change::Rename(0));
    let _lost = snapshot.advance(8, mac.sequence(Presentation::Sidebar), mac.rows());
    mac.change(&Change::Rename(1));
    let next = snapshot.advance(9, mac.sequence(Presentation::Sidebar), mac.rows());
    assert!(phone.add_delta(next).is_err());
    assert_eq!(phone.seq(), 7);
}

/// Sidebar keeps a row that needs you in its place; Needs You lists it first
/// and only there. Both are the same Mac order otherwise.
#[test]
fn the_two_presentations_differ_only_by_the_needs_you_section() {
    let mut mac = Mac::new(6, 2, 3);
    mac.change(&Change::Pin(1));
    let all = mac.all();
    mac.needs.insert(all[2].clone());
    mac.needs.insert(all[7].clone());
    let sidebar = ids(&mac.sequence(Presentation::Sidebar));
    let needs = ids(&mac.sequence(Presentation::NeedsYou));
    let waiting: Vec<String> =
        needs.iter().skip(1).take_while(|id| id.starts_with('w')).cloned().collect();
    assert_eq!(waiting.len(), 2, "both waiting rows lead the Needs You list");
    for id in &waiting {
        assert_eq!(needs.iter().filter(|x| *x == id).count(), 1, "listed once");
        assert!(sidebar.contains(id), "the sidebar keeps it in its place");
    }
    let rest: Vec<&String> =
        needs.iter().filter(|id| !waiting.contains(id) && !id.starts_with('t')).collect();
    let sidebar_rest: Vec<&String> =
        sidebar.iter().filter(|id| !waiting.contains(id) && !id.starts_with('t')).collect();
    assert_eq!(rest, sidebar_rest, "the same Mac order apart from Needs You");
}

// Aziz's viewport cases: a delta that touches what is drawn animates even
// when its other end is in a page not here yet.

fn loose_mac(
    n: usize,
) -> (Mac, Snapshot, Vec<cmux_mobile_workspaces_list::paged::Page>, PagedList) {
    let mac = Mac::new(n, 0, 0);
    let snapshot = Snapshot::new("S", 0, mac.sequence(Presentation::Sidebar), mac.rows());
    let pages = snapshot.pages(200);
    assert!(pages.len() > 3, "several pages");
    let phone = PagedList::open(snapshot.opened(200));
    (mac, snapshot, pages, phone)
}

fn wid(id: &str) -> String {
    format!("w\u{1f}{MAC}\u{1f}{id}")
}

/// A drawn row moved into a page not here yet moves out; it does not vanish.
#[test]
fn viewport_a_row_moved_into_an_unloaded_page_moves_out() {
    let (mut mac, mut snapshot, _, mut phone) = loose_mac(30);
    let first = mac.all()[0].clone();
    mac.change(&Change::Move { from: 0, to: 29 });
    let shown = phone
        .add_delta(snapshot.advance(1, mac.sequence(Presentation::Sidebar), mac.rows()))
        .expect("seq 1");
    assert_eq!(shown, vec![Shown::MovedOut(wid(&first))]);
}

/// A row from a page not here yet moved into the drawn part moves in at its
/// place, with its content: the delta carried its row.
#[test]
fn viewport_a_row_moved_in_from_an_unloaded_page_draws_with_its_content() {
    let (mut mac, mut snapshot, _, mut phone) = loose_mac(30);
    let last = mac.all()[29].clone();
    assert!(phone.row(&wid(&last)).is_none(), "its page is not here");
    mac.change(&Change::Move { from: 29, to: 1 });
    let shown = phone
        .add_delta(snapshot.advance(1, mac.sequence(Presentation::Sidebar), mac.rows()))
        .expect("seq 1");
    assert_eq!(shown, vec![Shown::MovedIn(wid(&last))]);
    let visible = ids(&phone.visible().into_iter().cloned().collect::<Vec<_>>());
    assert_eq!(visible[1], wid(&last), "at the Mac's place");
    assert_eq!(phone.row(&wid(&last)).and_then(|r| r["title"].as_str()), Some("Workspace 30"));
}

/// Inserts and removes in the drawn part animate as such.
#[test]
fn viewport_inserts_and_removes_animate() {
    let (mut mac, mut snapshot, _, mut phone) = loose_mac(30);
    mac.change(&Change::Add(1));
    let added = format!("ws{}", mac.next);
    let shown = phone
        .add_delta(snapshot.advance(1, mac.sequence(Presentation::Sidebar), mac.rows()))
        .expect("seq 1");
    assert_eq!(shown, vec![Shown::Inserted(wid(&added))]);
    assert!(phone.row(&wid(&added)).is_some());
    let gone = mac.all()[0].clone();
    mac.change(&Change::Close(0));
    let shown = phone
        .add_delta(snapshot.advance(2, mac.sequence(Presentation::Sidebar), mac.rows()))
        .expect("seq 2");
    assert_eq!(shown, vec![Shown::Removed(wid(&gone))]);
}

/// A delta wholly inside pages not here yet changes nothing drawn and lands
/// with its page.
#[test]
fn viewport_a_delta_wholly_in_unloaded_pages_waits_for_its_page() {
    let (mut mac, mut snapshot, pages, mut phone) = loose_mac(30);
    let before = ids(&phone.visible().into_iter().cloned().collect::<Vec<_>>());
    mac.change(&Change::Move { from: 28, to: 25 });
    mac.change(&Change::Rename(27));
    let shown = phone
        .add_delta(snapshot.advance(1, mac.sequence(Presentation::Sidebar), mac.rows()))
        .expect("seq 1");
    assert!(shown.is_empty(), "{shown:?}");
    assert_eq!(ids(&phone.visible().into_iter().cloned().collect::<Vec<_>>()), before);
    for page in pages.into_iter().skip(1) {
        phone.add_page(page).expect("page");
    }
    assert_eq!(
        phone.visible().into_iter().cloned().collect::<Vec<_>>(),
        mac.sequence(Presentation::Sidebar)
    );
}
