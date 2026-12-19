//! A fake Mac for the store's tests: its sidebar document changes through
//! the daemon's own reducer and every change goes out as the
//! `session.events` batch the daemon publishes; its live workspaces carry
//! values. The oracle works out what the list must show from the Mac's
//! state alone, with plain walks of the document (not the view and
//! projection the store uses), so the two are checked against each other.

#![allow(dead_code)]

use std::collections::{HashMap, HashSet};

use cmux_layout_reducer::sidebar_doc::GroupSort;
use cmux_layout_reducer::sidebar_doc::reduce::apply_in_place;
use cmux_layout_reducer::sidebar_doc::{
    Body, Doc, Item, Op, PINNED_SECTION_ID, Section, Target, WorkspaceRef, machine_section_id,
    order_key, workspace_item_id,
};
use cmux_mobile_workspaces_list::diff::{IndexPath, replay};
use cmux_mobile_workspaces_list::frames::Frame;
use cmux_mobile_workspaces_list::order::natural_cmp;
use cmux_mobile_workspaces_list::plan::{Plan, RowKey, RowKind};
use cmux_mobile_workspaces_list::store::{MacInfo, MacState, WorkspacesList};
use cmux_mobile_workspaces_list::value::RowInput;
use serde_json::{Value, json};

#[derive(Debug, Clone)]
pub struct FakeWorkspace {
    pub key: String,
    pub resource: Option<String>,
    pub needs_you: bool,
    pub title: String,
    pub activity: Option<f64>,
    pub shape: u8,
    /// Bumped on every change: the payload, so the store sees a new value.
    pub rev: u64,
}

impl FakeWorkspace {
    pub fn input(&self) -> RowInput {
        RowInput {
            id: self.key.clone(),
            resource: self.resource.clone(),
            needs_you: self.needs_you,
            title: self.title.clone(),
            last_activity: self.activity,
            shape: self.shape,
            payload: format!("{}|{}|{}", self.title, self.shape, self.rev).into_bytes(),
        }
    }
}

#[derive(Debug)]
pub struct FakeMac {
    pub mac: String,
    pub session: String,
    pub doc: Doc,
    /// Live workspaces in the daemon's order.
    pub live: Vec<FakeWorkspace>,
    pub next: u64,
    pub groups_made: u64,
    /// Batches published and not yet delivered.
    pub outbox: Vec<Value>,
}

pub fn reference(session: &str, resource: &str) -> WorkspaceRef {
    WorkspaceRef::new(session, resource)
}

impl FakeMac {
    /// A Mac with `loose` loose workspaces, `groups` groups of `size`
    /// members, and `pinned` of the loose ones pinned.
    pub fn new(
        mac: &str,
        session: &str,
        loose: usize,
        groups: usize,
        size: usize,
        pinned: usize,
    ) -> Self {
        let mut sections = vec![Section::machine(session), Section::pinned()];
        for (section, key) in sections.iter_mut().zip(order_key::spread(2)) {
            section.order = key;
        }
        let machine = machine_section_id(session);
        let mut items = Vec::new();
        let mut live = Vec::new();
        let tops = order_key::spread(loose + groups);
        let mut n = 0u64;
        let mut new_ws = |live: &mut Vec<FakeWorkspace>| {
            n += 1;
            let ws = FakeWorkspace {
                key: format!("{mac}-k{n}"),
                resource: Some(format!("r{n}")),
                needs_you: false,
                title: format!("ws {n}"),
                activity: Some(n as f64),
                shape: 0,
                rev: 0,
            };
            live.push(ws.clone());
            ws
        };
        let mut top = tops.into_iter();
        for _ in 0..loose {
            let ws = new_ws(&mut live);
            let mut item =
                Item::workspace(reference(session, ws.resource.as_deref().unwrap()), &machine);
            item.order = top.next().unwrap();
            items.push(item);
        }
        for g in 0..groups {
            let id = format!("itm_g_{mac}_{g}");
            let body = Body::Group {
                name: format!("Group {g}"),
                color: None,
                icon: None,
                collapsed: g % 3 == 2,
                profile: None,
            };
            let mut group = Item::new(&id, &machine, body);
            group.order = top.next().unwrap();
            items.push(group);
            for key in order_key::spread(size) {
                let ws = new_ws(&mut live);
                let mut item =
                    Item::workspace(reference(session, ws.resource.as_deref().unwrap()), &machine);
                item.parent = Some(id.clone());
                item.order = key;
                items.push(item);
            }
        }
        let next = live.len() as u64;
        let mut mac = FakeMac {
            mac: mac.into(),
            session: session.into(),
            doc: Doc::from_parts(1, sections, items),
            live,
            next,
            groups_made: groups as u64,
            outbox: Vec::new(),
        };
        let pins: Vec<String> = mac.live.iter().take(pinned).map(|ws| mac.item_of(ws)).collect();
        if !pins.is_empty() {
            mac.apply(vec![Op::Pin { items: pins }]);
            mac.outbox.clear();
        }
        mac
    }

    pub fn info(&self, state: MacState) -> MacInfo {
        MacInfo { mac: self.mac.clone(), session: self.session.clone(), state }
    }

    pub fn item_of(&self, ws: &FakeWorkspace) -> String {
        workspace_item_id(&reference(&self.session, ws.resource.as_deref().unwrap_or_default()))
    }

    pub fn sidebar_get(&self) -> Vec<u8> {
        serde_json::to_vec(&json!({"result": self.doc})).unwrap()
    }

    /// Applies `ops` as the daemon does; a change publishes its batch.
    pub fn apply(&mut self, ops: Vec<Op>) -> bool {
        let previous = self.doc.revision;
        let mut minted = 0u64;
        let groups = &mut self.groups_made;
        let mac = self.mac.clone();
        let mut mint = || {
            minted += 1;
            *groups += 1;
            format!("itm_g_{mac}_m{groups}")
        };
        let Ok(applied) = apply_in_place(&mut self.doc, &ops, &mut mint) else { return false };
        let changes = applied.changes;
        if changes.is_empty() {
            return false;
        }
        let mut out = Vec::new();
        for section in &changes.sections {
            out.push(json!({"kind": "state_upsert", "resource": "sidebar_section", "id": section.id, "value": section}));
        }
        for id in &changes.deleted_sections {
            out.push(json!({"kind": "state_delete", "resource": "sidebar_section", "id": id}));
        }
        for item in &changes.items {
            out.push(json!({"kind": "state_upsert", "resource": "sidebar_item", "id": item.id, "value": item}));
        }
        for id in &changes.deleted_items {
            out.push(json!({"kind": "state_delete", "resource": "sidebar_item", "id": id}));
        }
        out.push(json!({"kind": "state_upsert", "resource": "sidebar_doc", "id": "user",
            "value": {"revision": self.doc.revision.to_string(), "previous_revision": previous.to_string()}}));
        // An unrelated resource rides in the same delta, as on the real stream.
        out.push(json!({"kind": "state_upsert", "resource": "terminal", "id": "t1", "value": {"title": "x"}}));
        self.outbox.push(json!({"kind": "delta", "revision": "999", "changes": out}));
        true
    }

    pub fn open(&mut self) -> FakeWorkspace {
        self.next += 1;
        let n = self.next;
        let ws = FakeWorkspace {
            key: format!("{}-k{n}", self.mac),
            resource: Some(format!("r{n}")),
            needs_you: false,
            title: format!("ws {n}"),
            activity: Some(n as f64),
            shape: 0,
            rev: 0,
        };
        self.live.push(ws.clone());
        ws
    }

    pub fn close(&mut self, at: usize) -> Option<FakeWorkspace> {
        if self.live.is_empty() {
            return None;
        }
        let ws = self.live.remove(at % self.live.len());
        if let Some(resource) = &ws.resource {
            self.apply(vec![Op::Close { refs: vec![reference(&self.session, resource)] }]);
        }
        Some(ws)
    }

    pub fn placed(&self) -> Vec<FakeWorkspace> {
        self.live
            .iter()
            .filter(|ws| {
                ws.resource.as_ref().is_some_and(|r| {
                    self.doc.workspace_item(&reference(&self.session, r)).is_some()
                })
            })
            .cloned()
            .collect()
    }

    pub fn groups(&self) -> Vec<String> {
        let machine = machine_section_id(&self.session);
        self.doc
            .section_items(&machine)
            .into_iter()
            .filter(|item| item.body.is_group())
            .map(|item| item.id.clone())
            .collect()
    }

    pub fn ws_mut(&mut self, at: usize) -> Option<&mut FakeWorkspace> {
        let len = self.live.len();
        (len > 0).then(|| &mut self.live[at % len])
    }

    pub fn top_target(&self, at: usize) -> Target {
        let machine = machine_section_id(&self.session);
        let tops: Vec<String> = self.doc.list(&machine, None).map(|item| item.id.clone()).collect();
        let mut target = Target::end(&machine);
        if !tops.is_empty() {
            target.before = Some(tops[at % tops.len()].clone());
        }
        target
    }
}

/// One row of the oracle's list, as text.
pub fn describe(plan: &Plan) -> Vec<String> {
    let mut out = Vec::new();
    for section in &plan.sections {
        out.push(format!("[{}]", section.id));
        for row in &section.rows {
            out.push(match &row.kind {
                RowKind::Title { section } => format!("title {}", section.id()),
                RowKind::Workspace { workspace, .. } => {
                    format!("{}{workspace}", "  ".repeat(row.depth as usize))
                }
                RowKind::GroupHeader { name, folded, members, .. } => format!(
                    "{}{name} ({members}{})",
                    "  ".repeat(row.depth as usize),
                    if *folded { ", folded" } else { "" }
                ),
            });
        }
    }
    out
}

/// The phone's folds the oracle keeps: a group seen for the first time
/// takes the Mac's fold once.
pub type OracleFolds = HashMap<(String, String), bool>;

fn group_collapsed(item: &Item) -> bool {
    matches!(item.body, Body::Group { collapsed: true, .. })
}

fn group_name(item: &Item) -> String {
    match &item.body {
        Body::Group { name, .. } => name.clone(),
        _ => String::new(),
    }
}

enum Slot<'a> {
    Header { group: &'a Item, depth: usize, hidden: bool, folded: bool },
    Ws { ws: &'a FakeWorkspace, depth: usize, hidden: bool },
}

/// What the list must show for these Macs (in this order), by plain walks
/// of each Mac's document. Needs You only for live Macs.
pub fn oracle(macs: &[(&FakeMac, MacState)], folds: &mut OracleFolds) -> Vec<String> {
    let with: Vec<(&FakeMac, &Doc, MacState)> =
        macs.iter().map(|(mac, state)| (*mac, &mac.doc, *state)).collect();
    oracle_with(&with, folds)
}

/// The phone's folds learn every group of `doc` it has not seen (the
/// Mac's fold, once).
pub fn learn_folds(mac: &str, session: &str, doc: &Doc, folds: &mut OracleFolds) {
    for item in doc.section_items(&machine_section_id(session)) {
        if item.body.is_group() {
            folds.entry((mac.to_owned(), item.id.clone())).or_insert(group_collapsed(item));
        }
    }
    fn nested(doc: &Doc, machine: &str, parent: &str, mac: &str, folds: &mut OracleFolds) {
        for item in doc.list(machine, Some(parent)) {
            if item.body.is_group() {
                folds.entry((mac.to_owned(), item.id.clone())).or_insert(group_collapsed(item));
                nested(doc, machine, &item.id, mac, folds);
            }
        }
    }
    let machine = machine_section_id(session);
    for item in doc.list(&machine, None) {
        if item.body.is_group() {
            nested(doc, &machine, &item.id, mac, folds);
        }
    }
}

/// [`oracle`] over the documents the phone holds (a lost batch leaves the
/// phone's behind the Mac's until the next one refetches).
pub fn oracle_with(macs: &[(&FakeMac, &Doc, MacState)], folds: &mut OracleFolds) -> Vec<String> {
    let mut needs: Vec<((usize, usize), String)> = Vec::new();
    let mut pinned: Vec<((usize, usize), String)> = Vec::new();
    let mut rows: Vec<String> = Vec::new();
    for (rank, (mac, doc, state)) in macs.iter().enumerate() {
        let doc: &Doc = doc;
        let machine = machine_section_id(&mac.session);
        // Folds are learned for every Mac the list knows, shown or not.
        learn_folds(&mac.mac, &mac.session, doc, folds);
        if *state == MacState::Offline {
            continue;
        }
        let live = *state == MacState::Live;
        let by_resource: HashMap<&str, &FakeWorkspace> =
            mac.live.iter().filter_map(|ws| Some((ws.resource.as_deref()?, ws))).collect();
        let live_ws = |item: &Item| -> Option<&FakeWorkspace> {
            match &item.body {
                Body::Workspace { reference } if reference.session_id == mac.session => {
                    by_resource.get(reference.workspace_id.as_str()).copied()
                }
                _ => None,
            }
        };
        // The machine section: a group's header, its live workspaces, then its nested groups.
        #[allow(clippy::too_many_arguments)]
        fn walk<'a>(
            doc: &'a Doc,
            machine: &str,
            group: &'a Item,
            depth: usize,
            hidden: bool,
            folded: &dyn Fn(&Item) -> bool,
            live_ws: &dyn Fn(&Item) -> Option<&'a FakeWorkspace>,
            out: &mut Vec<Slot<'a>>,
        ) {
            let fold = folded(group);
            out.push(Slot::Header { group, depth, hidden, folded: fold });
            let children: Vec<&Item> = doc.list(machine, Some(group.id.as_str())).collect();
            // The group's sort: pinned in the group first, archived last, then by name or
            // newest activity; ties keep the document's order.
            // A member pinned inside its group lists in Pinned, not here (the daemon's pin rule).
            let mut members: Vec<(&Item, &FakeWorkspace)> = children
                .iter()
                .filter(|child| !child.pinned_in_group())
                .filter_map(|child| Some((*child, live_ws(child)?)))
                .collect();
            let band = |item: &Item| {
                if item.pinned_in_group() {
                    0
                } else if item.archived() || group.archived() {
                    2
                } else {
                    1
                }
            };
            match group.group_sort() {
                GroupSort::Manual => {}
                GroupSort::Name => members.sort_by(|a, b| {
                    band(a.0).cmp(&band(b.0)).then_with(|| natural_cmp(&a.1.title, &b.1.title))
                }),
                GroupSort::Recent => members.sort_by(|a, b| {
                    band(a.0).cmp(&band(b.0)).then_with(|| {
                        b.1.activity.partial_cmp(&a.1.activity).unwrap_or(std::cmp::Ordering::Equal)
                    })
                }),
            }
            for (_, ws) in members {
                out.push(Slot::Ws { ws, depth: depth + 1, hidden: hidden || fold });
            }
            for child in children.into_iter().filter(|c| c.body.is_group()) {
                walk(doc, machine, child, depth + 1, hidden || fold, folded, live_ws, out);
            }
        }
        let folded = |group: &Item| {
            folds.get(&(mac.mac.clone(), group.id.clone())).copied().unwrap_or(false)
        };
        let tops: Vec<&Item> = doc.list(&machine, None).collect();
        let shown = |item: &Item| item.body.is_group() || live_ws(item).is_some();
        // Workspaces the document does not place yet: before the trailing archived run.
        let unplaced: Vec<&FakeWorkspace> = mac
            .live
            .iter()
            .filter(|ws| {
                ws.resource
                    .as_ref()
                    .is_some_and(|r| doc.workspace_item(&reference(&mac.session, r)).is_none())
            })
            .collect();
        let tail = tops.iter().rposition(|item| shown(item) && !item.archived());
        let mut slots: Vec<Slot> = Vec::new();
        // The Pinned band's groups that hold an unpinned live workspace of this Mac, first.
        fn holds<'a>(
            doc: &'a Doc,
            group: &'a Item,
            live_ws: &dyn Fn(&Item) -> Option<&'a FakeWorkspace>,
        ) -> bool {
            doc.list(PINNED_SECTION_ID, Some(group.id.as_str())).any(|child| {
                if child.body.is_group() {
                    holds(doc, child, live_ws)
                } else {
                    !child.pinned_in_group() && live_ws(child).is_some()
                }
            })
        }
        for group in doc.list(PINNED_SECTION_ID, None).filter(|item| item.body.is_group()) {
            if holds(doc, group, &live_ws) {
                walk(doc, PINNED_SECTION_ID, group, 0, false, &folded, &live_ws, &mut slots);
            }
        }
        let mut unplaced_done = false;
        for (i, item) in tops.iter().enumerate() {
            if !shown(item) {
                continue;
            }
            if !unplaced_done && tail.is_none_or(|t| i > t) {
                slots.extend(unplaced.iter().map(|ws| Slot::Ws { ws, depth: 0, hidden: false }));
                unplaced_done = true;
            }
            match live_ws(item) {
                Some(ws) => slots.push(Slot::Ws { ws, depth: 0, hidden: false }),
                None => walk(doc, &machine, item, 0, false, &folded, &live_ws, &mut slots),
            }
        }
        if !unplaced_done {
            slots.extend(unplaced.iter().map(|ws| Slot::Ws { ws, depth: 0, hidden: false }));
        }
        let mut listed: HashSet<&str> = HashSet::new();
        // Pinned, as the daemon's `workspace list --pinned` (`state::workspace_sidebar`): a
        // workspace at the top level of the Pinned band, or a member pinned inside its group, in
        // display order (`sidebar_doc_order::order_in`). A pinned group's members are not pinned.
        let mut pins: Vec<&FakeWorkspace> = Vec::new();
        fn pinned_under<'a>(doc: &'a Doc, section: &str, group: &'a Item, out: &mut Vec<&'a Item>) {
            for child in doc.list(section, Some(group.id.as_str())) {
                if child.body.is_group() {
                    pinned_under(doc, section, child, out);
                } else if child.pinned_in_group() {
                    out.push(child);
                }
            }
        }
        for section in doc.sections() {
            for item in doc.list(&section.id, None) {
                let mut found = Vec::new();
                if item.body.is_group() {
                    pinned_under(doc, &section.id, item, &mut found);
                } else if section.id == PINNED_SECTION_ID {
                    found.push(item);
                }
                pins.extend(found.into_iter().filter_map(&live_ws));
            }
        }
        for ws in &pins {
            listed.insert(ws.key.as_str());
        }
        // Workspaces placed in another section: after the machine rows.
        for item in doc.items_in_order() {
            if item.section == machine
                || item.section == PINNED_SECTION_ID
                || item.pinned_in_group()
            {
                continue;
            }
            if let Some(ws) = live_ws(item) {
                slots.push(Slot::Ws { ws, depth: 0, hidden: false });
            }
        }
        // Live rows with no resource id: last.
        for ws in mac.live.iter().filter(|ws| ws.resource.is_none()) {
            slots.push(Slot::Ws { ws, depth: 0, hidden: false });
        }
        // Rows, Needs You pulled out; each header counts its members listed outside Needs You.
        let mut texts: Vec<Option<String>> = Vec::new();
        let mut counts: Vec<u32> = Vec::new();
        let mut header_of_depth: Vec<usize> = Vec::new(); // header index per open depth
        let mut header_text: HashMap<usize, (String, bool)> = HashMap::new();
        for (place, slot) in slots.iter().enumerate() {
            match slot {
                Slot::Header { group, depth, hidden, folded } => {
                    header_of_depth.truncate(*depth);
                    header_of_depth.push(texts.len());
                    counts.push(0);
                    let text = format!(
                        "{}{} ({{}}{})",
                        "  ".repeat(*depth),
                        group_name(group),
                        if *folded { ", folded" } else { "" }
                    );
                    header_text.insert(texts.len(), (text, *hidden));
                    texts.push(None);
                }
                Slot::Ws { ws, depth, hidden } => {
                    if !listed.insert(ws.key.as_str()) {
                        continue;
                    }
                    if *depth == 0 {
                        header_of_depth.clear();
                    }
                    if live && ws.needs_you {
                        needs.push(((rank, place), ws.key.clone()));
                        continue;
                    }
                    if *depth > 0
                        && let Some(&h) = header_of_depth.get(depth - 1)
                    {
                        *counts.get_mut(header_index(&header_text, h)).unwrap() += 1;
                    }
                    texts.push((!hidden).then(|| format!("{}{}", "  ".repeat(*depth), ws.key)));
                }
            }
        }
        let mut header_n = 0;
        for (index, text) in texts.into_iter().enumerate() {
            if let Some((header, hidden)) = header_text.get(&index) {
                if !hidden {
                    rows.push(header.replacen("{}", &counts[header_n].to_string(), 1));
                }
                header_n += 1;
                continue;
            }
            if let Some(text) = text {
                rows.push(text);
            }
        }
        for (place, ws) in pins.iter().enumerate() {
            if live && ws.needs_you {
                needs.push(((rank, slots.len() + place), ws.key.clone()));
            } else {
                pinned.push(((place, rank), ws.key.clone()));
            }
        }
    }
    needs.sort_by_key(|(place, _)| *place);
    pinned.sort_by_key(|(place, _)| *place);
    let mut out = Vec::new();
    if !needs.is_empty() {
        out.push("[needs]".to_owned());
        out.push("title needs".to_owned());
        out.extend(needs.into_iter().map(|(_, key)| key));
    }
    if !pinned.is_empty() {
        out.push("[pinned]".to_owned());
        out.push("title pinned".to_owned());
        out.extend(pinned.into_iter().map(|(_, key)| key));
    }
    if !rows.is_empty() {
        let titled = !out.is_empty();
        out.push("[workspaces]".to_owned());
        if titled {
            out.push("title workspaces".to_owned());
        }
        out.extend(rows);
    }
    out
}

/// The ordinal of the header at text index `at` among the headers.
fn header_index(headers: &HashMap<usize, (String, bool)>, at: usize) -> usize {
    headers.keys().filter(|k| **k < at).count()
}

/// What the screen holds: each shown row's key and the value version its
/// cell drew (headers: the plan row they drew).
#[derive(Debug, Default)]
pub struct Screen {
    pub plan: Plan,
    pub drawn: HashMap<RowKey, u64>,
    pub headers: HashMap<RowKey, RowKind>,
    pub frames: usize,
}

impl Screen {
    /// The screen after the main thread took every waiting frame, every
    /// shown row drawn.
    pub fn start(store: &WorkspacesList) -> Screen {
        while store.take_frame().is_some() {}
        let mut screen = Screen { plan: store.shown().plan.clone(), ..Screen::default() };
        for section in &screen.plan.sections.clone() {
            for row in &section.rows {
                screen.draw(store, row.key, &row.kind);
            }
        }
        screen
    }

    /// Applies a frame as UIKit would: checks the batch against UIKit's
    /// rules, draws inserted rows fresh, redraws the value lane, keeps every
    /// other cell as it was.
    pub fn apply(&mut self, store: &WorkspacesList, frame: &Frame) {
        assert_eq!(frame.base, self.plan.version, "a frame is worked out from what the list shows");
        let shown = replay(&self.plan, &frame.structure, &frame.target.plan)
            .unwrap_or_else(|e| panic!("UIKit would refuse the batch: {e}\n{:?}", frame.structure));
        assert_eq!(shown, frame.target.plan.keys(), "the batch reaches the target");
        let old: HashSet<RowKey> = self.plan.index().into_keys().collect();
        let redraw: HashSet<RowKey> = frame.values.iter().map(|v| v.key).collect();
        let s = &frame.structure;
        // UIKit gives a fresh cell to every row the batch inserts, itself or
        // with its section; every other cell stays as it was unless the
        // value lane names it.
        let inserted = |at: IndexPath| {
            s.inserted_sections.contains(&at.section) || s.inserted_items.contains(&at)
        };
        for change in &frame.values {
            assert_eq!(
                frame.target.plan.row(change.at).map(|r| r.key),
                Some(change.key),
                "value lane path"
            );
            assert!(
                !inserted(change.at),
                "a row the batch inserts draws fresh, never in the value lane: {change:?}"
            );
        }
        for (si, section) in frame.target.plan.sections.iter().enumerate() {
            for (ii, row) in section.rows.iter().enumerate() {
                let fresh = inserted(IndexPath::new(si, ii)) || !old.contains(&row.key);
                if !fresh && !redraw.contains(&row.key) {
                    continue;
                }
                self.draw(store, row.key, &row.kind);
            }
        }
        self.plan = frame.target.plan.clone();
        self.frames += 1;
    }

    fn draw(&mut self, store: &WorkspacesList, key: RowKey, kind: &RowKind) {
        match kind {
            RowKind::Workspace { .. } => {
                let value = store.value(key).expect("a workspace row always has its value");
                self.drawn.insert(key, value.version);
            }
            _ => {
                self.headers.insert(key, kind.clone());
            }
        }
    }

    /// Takes every waiting frame.
    pub fn sync(&mut self, store: &WorkspacesList) {
        while let Some(frame) = store.take_frame() {
            self.apply(store, &frame);
        }
    }

    /// No cell shows anything older than the store holds.
    pub fn assert_fresh(&self, store: &WorkspacesList) {
        for section in &self.plan.sections {
            for row in &section.rows {
                match &row.kind {
                    RowKind::Workspace { .. } => {
                        let latest = store.value(row.key).expect("value").version;
                        assert_eq!(
                            self.drawn.get(&row.key),
                            Some(&latest),
                            "stale cell {}",
                            row.id
                        );
                    }
                    kind => assert_eq!(
                        self.headers.get(&row.key),
                        Some(kind),
                        "stale header {}",
                        row.id
                    ),
                }
            }
        }
    }
}

/// Feeds every published batch of `mac` to the store, refetching when it
/// says so, as the app does.
pub fn deliver(store: &WorkspacesList, mac: &mut FakeMac) {
    for batch in std::mem::take(&mut mac.outbox) {
        let reply = store.apply_doc_batch(&mac.mac, &serde_json::to_vec(&batch).unwrap());
        assert!(reply.error.is_none(), "{reply:?}");
        if reply.refetch {
            let reply = store.load_doc(&mac.mac, &mac.sidebar_get());
            assert!(reply.ok, "{reply:?}");
        }
    }
}

pub fn send_rows(store: &WorkspacesList, mac: &FakeMac) {
    store.reset_rows(&mac.mac, mac.live.iter().map(FakeWorkspace::input).collect());
}
