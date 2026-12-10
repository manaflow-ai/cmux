//! The progressive list rule (progressive_list.rs) against a Mac that changes while its pages are
//! read: random interleavings of page deliveries and event deliveries, checked after every step
//! against a copy of the Mac's list brought forward by the same events (the oracle).
//!
//! The model is the daemon's and the phone's as far as the rule sees them:
//! - the Mac holds an ordered list of rows (a title and a set of tabs); every change sends one
//!   event, in order. Workspace events (added, closed, moved, renamed) carry a revision and, but
//!   for a close, the whole row; a tab event carries only itself and is safe to apply twice;
//! - the phone subscribes, then the Mac takes the snapshot `S` (a few changes may fall between
//!   the two: their events reach the phone although `S` holds them), then the pages of `S` and
//!   the events arrive in any interleaving that keeps each stream's own order;
//! - the phone starts applying events at its first page, drops a workspace event whose revision
//!   `S` already holds (as `WorkspaceProjection` does), and asks the rule about the rest.
//!
//! Checked after every step, once the phone has read the events from before `S`: every row the
//! phone holds is a row of the oracle with the oracle's value, no row is held twice, no closed row
//! is held, and every row of a delivered page that still exists is held. After the last page and
//! the last event: the phone's rows are the Mac's rows, all of them.

use super::*;
use std::collections::{BTreeSet, HashMap, VecDeque};

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        // xorshift64*
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }

    fn below(&mut self, n: usize) -> usize {
        if n == 0 { 0 } else { (self.next() % n as u64) as usize }
    }

    fn chance(&mut self, percent: u64) -> bool {
        self.next() % 100 < percent
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Row {
    id: u64,
    title: u64,
    tabs: BTreeSet<u8>,
}

#[derive(Debug, Clone)]
enum Change {
    Added { at: usize, row: Row },
    Closed,
    Moved { to: usize, row: Row },
    Renamed { row: Row },
    TabAdded(u8),
    TabClosed(u8),
}

#[derive(Debug, Clone)]
struct Event {
    workspace: u64,
    /// The workspace revision after it (workspace events only).
    revision: Option<u64>,
    change: Change,
}

/// The Mac's list, and the oracle's copy of it.
#[derive(Clone, Default)]
struct List {
    rows: Vec<Row>,
}

impl List {
    fn place(&self, id: u64) -> Option<usize> {
        self.rows.iter().position(|row| row.id == id)
    }

    fn apply(&mut self, event: &Event) {
        match &event.change {
            Change::Added { at, row } => {
                let at = (*at).min(self.rows.len());
                self.rows.insert(at, row.clone());
            }
            Change::Closed => self.rows.retain(|row| row.id != event.workspace),
            Change::Moved { to, row } => {
                self.rows.retain(|held| held.id != event.workspace);
                let to = (*to).min(self.rows.len());
                self.rows.insert(to, row.clone());
            }
            Change::Renamed { row } => {
                if let Some(held) = self.rows.iter_mut().find(|held| held.id == event.workspace) {
                    *held = row.clone();
                }
            }
            Change::TabAdded(tab) => {
                if let Some(held) = self.rows.iter_mut().find(|held| held.id == event.workspace) {
                    held.tabs.insert(*tab);
                }
            }
            Change::TabClosed(tab) => {
                if let Some(held) = self.rows.iter_mut().find(|held| held.id == event.workspace) {
                    held.tabs.remove(tab);
                }
            }
        }
    }
}

struct Mac {
    list: List,
    next_id: u64,
    revision: u64,
    sent: VecDeque<Event>,
}

/// Where a change aims: anywhere, or at the place the delivered pages end (the seam).
#[derive(Clone, Copy)]
struct Aim {
    seam: usize,
    near: bool,
}

impl Mac {
    fn new(rows: usize) -> Self {
        let list = List {
            rows: (0..rows as u64)
                .map(|id| Row { id: id + 1, title: id, tabs: BTreeSet::from([0]) })
                .collect(),
        };
        Self { list, next_id: rows as u64 + 1, revision: 1, sent: VecDeque::new() }
    }

    fn pick(&self, rng: &mut Rng, aim: Aim) -> Option<usize> {
        let len = self.list.rows.len();
        if len == 0 {
            return None;
        }
        if aim.near {
            let from = aim.seam.saturating_sub(6).min(len - 1);
            let to = (aim.seam + 6).min(len);
            return Some(from + rng.below(to.saturating_sub(from).max(1)).min(len - 1 - from));
        }
        Some(rng.below(len))
    }

    fn send(&mut self, workspace: u64, workspace_event: bool, change: Change) {
        let revision = workspace_event.then(|| {
            self.revision += 1;
            self.revision
        });
        let event = Event { workspace, revision, change };
        self.list.apply(&event);
        self.sent.push_back(event);
    }

    fn add(&mut self, rng: &mut Rng, aim: Aim) {
        let id = self.next_id;
        self.next_id += 1;
        let at =
            if aim.near { aim.seam.min(self.list.rows.len()) } else { rng.below(self.list.rows.len() + 1) };
        let row = Row { id, title: rng.next(), tabs: BTreeSet::from([0]) };
        self.send(id, true, Change::Added { at, row });
    }

    fn close(&mut self, rng: &mut Rng, aim: Aim) {
        let Some(at) = self.pick(rng, aim) else { return };
        let Some(id) = self.list.rows.get(at).map(|row| row.id) else { return };
        self.send(id, true, Change::Closed);
    }

    fn move_row(&mut self, rng: &mut Rng, aim: Aim, far: bool) {
        let Some(at) = self.pick(rng, aim) else { return };
        let Some(row) = self.list.rows.get(at).cloned() else { return };
        let len = self.list.rows.len();
        let to = if aim.near {
            // Across the seam, either way.
            if at < aim.seam {
                (aim.seam + rng.below(8)).min(len - 1)
            } else {
                aim.seam.saturating_sub(1 + rng.below(8))
            }
        } else if far {
            if at < len / 2 { len - 1 - rng.below(len.min(20)) } else { rng.below(len.min(20)) }
        } else {
            (at + 1 + rng.below(3)).min(len - 1)
        };
        self.send(row.id, true, Change::Moved { to, row });
    }

    fn rename(&mut self, rng: &mut Rng, aim: Aim) {
        let Some(at) = self.pick(rng, aim) else { return };
        let Some(mut row) = self.list.rows.get(at).cloned() else { return };
        row.title = rng.next();
        self.send(row.id, true, Change::Renamed { row });
    }

    fn tab(&mut self, rng: &mut Rng, aim: Aim) {
        let Some(at) = self.pick(rng, aim) else { return };
        let Some(row) = self.list.rows.get(at) else { return };
        let tab = 1 + (rng.next() % 6) as u8;
        let change = if row.tabs.contains(&tab) { Change::TabClosed(tab) } else { Change::TabAdded(tab) };
        self.send(row.id, false, change);
    }

    fn change(&mut self, rng: &mut Rng, aim: Aim) {
        match rng.next() % 100 {
            0..=11 => self.add(rng, aim),
            12..=25 => self.close(rng, aim),
            26..=37 => self.move_row(rng, aim, false),
            38..=47 => self.move_row(rng, aim, true),
            48..=67 => self.rename(rng, aim),
            _ => self.tab(rng, aim),
        }
    }
}

/// The phone: its rows, the events it keeps, and the rule.
struct Phone {
    rule: Arc<ProgressiveList>,
    rows: HashMap<u64, Row>,
    kept: HashMap<u64, Event>,
    next_token: u64,
    /// The snapshot's workspace revision: a workspace event at or under it is in the pages.
    snapshot_revision: u64,
    /// Ids of the snapshot rows delivered so far.
    delivered: Vec<u64>,
}

impl Phone {
    fn new(rule: Arc<ProgressiveList>, snapshot_revision: u64) -> Self {
        Self {
            rule,
            rows: HashMap::new(),
            kept: HashMap::new(),
            next_token: 1,
            snapshot_revision,
            delivered: Vec::new(),
        }
    }

    /// `in_range`: what Swift says of the row's place. Here: an add or a move to a place among
    /// the rows held is in range, and so is anything else one time in four (the phone's idea of
    /// the range is only roughly the Mac's: the rule must hold whatever it says).
    fn kind(event: &Event, held: usize, coin: bool) -> ProgressiveEvent {
        match &event.change {
            Change::Added { at, .. } => ProgressiveEvent::Whole { in_range: *at <= held || coin },
            Change::Moved { to, .. } => ProgressiveEvent::Whole { in_range: *to <= held || coin },
            Change::Renamed { .. } => ProgressiveEvent::Whole { in_range: coin },
            Change::Closed => ProgressiveEvent::Closed,
            Change::TabAdded(_) | Change::TabClosed(_) => ProgressiveEvent::Nested,
        }
    }

    fn apply(rows: &mut HashMap<u64, Row>, event: &Event) -> Result<(), String> {
        match &event.change {
            Change::Added { row, .. } => {
                // A replayed add of a row already there is a no-op (`patchWorkspace`).
                rows.entry(event.workspace).or_insert_with(|| row.clone());
            }
            Change::Closed => {
                rows.remove(&event.workspace);
            }
            Change::Moved { row, .. } | Change::Renamed { row } => {
                rows.insert(event.workspace, row.clone());
            }
            Change::TabAdded(tab) => {
                rows.get_mut(&event.workspace).ok_or("tab event for a row not held")?.tabs.insert(*tab);
            }
            Change::TabClosed(tab) => {
                rows.get_mut(&event.workspace).ok_or("tab event for a row not held")?.tabs.remove(tab);
            }
        }
        Ok(())
    }

    fn event(&mut self, event: Event, coin: bool) -> Result<(), String> {
        if event.revision.is_some_and(|revision| revision <= self.snapshot_revision) {
            return Ok(());
        }
        let token = self.next_token;
        self.next_token += 1;
        let verdict = self.rule.event(event.workspace, Self::kind(&event, self.rows.len(), coin), token);
        for freed in &verdict.freed {
            self.kept.remove(freed).ok_or("freed a token that was not kept")?;
        }
        match verdict.action {
            ProgressiveAction::Apply => Self::apply(&mut self.rows, &event)?,
            ProgressiveAction::Defer => {
                self.kept.insert(token, event);
            }
            ProgressiveAction::Drop => {}
        }
        Ok(())
    }

    fn page(&mut self, page: &[Row]) -> Result<(), String> {
        let ids = page.iter().map(|row| row.id).collect::<Vec<_>>();
        let answers = self.rule.page(ids.clone());
        if answers.len() != page.len() {
            return Err("a page answer for every row".into());
        }
        for (row, answer) in page.iter().zip(answers) {
            if answer.workspace != row.id {
                return Err("page answers in the page's order".into());
            }
            if !answer.take {
                continue;
            }
            if self.rows.contains_key(&row.id) {
                return Err(format!("row {} taken twice", row.id));
            }
            self.take(row.id, Some(row), answer)?;
        }
        self.delivered.extend(ids);
        Ok(())
    }

    /// Takes a row: the page's (or none, for a promoted one), replaced by its base, then the replays.
    fn take(&mut self, id: u64, page: Option<&Row>, answer: ProgressivePageRow) -> Result<(), String> {
        let mut taken = page.cloned();
        if let Some(base) = answer.base {
            let kept = self.kept.remove(&base).ok_or("base token not kept")?;
            match kept.change {
                Change::Added { row, .. } | Change::Moved { row, .. } | Change::Renamed { row } => {
                    taken = Some(row)
                }
                _ => return Err("base is not a whole row".into()),
            }
        }
        self.rows.insert(id, taken.ok_or("a row taken with neither a page nor a base")?);
        for token in answer.replay {
            let kept = self.kept.remove(&token).ok_or("replay token not kept")?;
            Self::apply(&mut self.rows, &kept)?;
        }
        Ok(())
    }

    /// Brings `count` of the rows kept as a base into the list (their place came into range);
    /// all of them when `count` is None. The ids promoted.
    fn promote(&mut self, count: Option<usize>) -> Result<Vec<u64>, String> {
        let mut ids = self.rule.bases();
        if let Some(count) = count {
            ids.truncate(count);
        }
        let mut promoted = Vec::new();
        for answer in self.rule.promote(ids) {
            if !answer.take {
                return Err(format!("a base of {} was listed but not promoted", answer.workspace));
            }
            let id = answer.workspace;
            self.take(id, None, answer)?;
            promoted.push(id);
        }
        Ok(promoted)
    }
}

/// How the Mac's changes are spread over the read.
#[derive(Clone, Copy, Debug)]
enum Shape {
    /// A change, an event or a page at random.
    Mixed,
    /// Thousands of changes after the first page, all read before the second.
    StormBeforeSecondPage,
    /// A burst of changes between every two pages, read before the next page.
    BurstBetweenPages,
    /// The same bursts, but the phone reads none of them until every page is in.
    EventsAfterPages,
    /// Changes aimed at the place the delivered pages end.
    Seam,
    /// 500 rows close at once in the middle of the read.
    BulkClose,
    /// Every event the phone is owed arrives before its first page... of which it applies none
    /// until that page, then all at once.
    EventsBeforeFirstPage,
}

const SHAPES: [Shape; 7] = [
    Shape::Mixed,
    Shape::StormBeforeSecondPage,
    Shape::BurstBetweenPages,
    Shape::EventsAfterPages,
    Shape::Seam,
    Shape::BulkClose,
    Shape::EventsBeforeFirstPage,
];

struct Run {
    rng: Rng,
    mac: Mac,
    oracle: List,
    phone: Phone,
    pages: VecDeque<Vec<Row>>,
    /// Events sent before the snapshot was taken, still to read: values are compared once it is 0.
    before_snapshot: usize,
    first_page_in: bool,
    steps: usize,
    full_check_every: usize,
    limits: bool,
}

impl Run {
    fn new(seed: u64, rows: usize, page_rows: usize, limits: Option<(u32, u32)>) -> Self {
        let mut rng = Rng(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
        let mut mac = Mac::new(rows);
        // The phone subscribes here: the oracle starts from this list.
        let oracle = mac.list.clone();
        // Changes between the subscribe and the snapshot: the snapshot holds them, and their
        // events reach the phone all the same.
        let early = rng.below(6);
        for _ in 0..early {
            mac.change(&mut rng, Aim { seam: 0, near: false });
        }
        let before_snapshot = mac.sent.len();
        let snapshot = mac.list.clone();
        let pages = snapshot.rows.chunks(page_rows.max(1)).map(<[Row]>::to_vec).collect();
        let rule = match limits {
            Some((total, per_row)) => ProgressiveList::with_limits(total, per_row),
            None => ProgressiveList::new(),
        };
        let phone = Phone::new(rule, mac.revision);
        Self {
            rng,
            mac,
            oracle,
            phone,
            pages,
            before_snapshot,
            first_page_in: false,
            steps: 0,
            full_check_every: (rows / 40).max(1),
            limits: limits.is_some(),
        }
    }

    fn aim(&self, near: bool) -> Aim {
        Aim { seam: self.phone.delivered.len(), near }
    }

    fn deliver_page(&mut self) -> Result<bool, String> {
        let Some(page) = self.pages.pop_front() else { return Ok(false) };
        self.phone.page(&page)?;
        self.first_page_in = true;
        self.check(false)?;
        Ok(true)
    }

    /// The phone reads its next event (none before its first page: the list is not live yet).
    fn deliver_event(&mut self) -> Result<bool, String> {
        if !self.first_page_in {
            return Ok(false);
        }
        let Some(event) = self.mac.sent.pop_front() else { return Ok(false) };
        self.oracle.apply(&event);
        self.before_snapshot = self.before_snapshot.saturating_sub(1);
        let touched = event.workspace;
        let coin = self.rng.chance(25);
        self.phone.event(event, coin)?;
        self.check_row(touched)?;
        if self.rng.chance(3) {
            for id in self.phone.promote(Some(2))? {
                self.check_row(id)?;
            }
        }
        self.check(false)?;
        Ok(true)
    }

    fn drain_events(&mut self) -> Result<(), String> {
        while self.deliver_event()? {}
        Ok(())
    }

    fn changes(&mut self, count: usize, near: bool) {
        for _ in 0..count {
            let aim = self.aim(near);
            self.mac.change(&mut self.rng, aim);
        }
    }

    fn check_row(&self, id: u64) -> Result<(), String> {
        if self.before_snapshot > 0 {
            return Ok(());
        }
        let truth = self.oracle.rows.iter().find(|row| row.id == id);
        match (self.phone.rows.get(&id), truth) {
            (Some(held), Some(truth)) if held != truth => {
                Err(format!("row {id} is stale: {held:?}, the Mac has {truth:?}"))
            }
            (Some(_), None) => Err(format!("row {id} is held but the Mac closed it")),
            _ => Ok(()),
        }
    }

    fn check(&mut self, force: bool) -> Result<(), String> {
        self.steps += 1;
        if !force && self.steps % self.full_check_every != 0 {
            return Ok(());
        }
        let truth = self.oracle.rows.iter().map(|row| (row.id, row)).collect::<HashMap<_, _>>();
        if truth.len() != self.oracle.rows.len() {
            return Err("the oracle holds a row twice".into());
        }
        for (id, held) in &self.phone.rows {
            match truth.get(id) {
                None if self.before_snapshot == 0 => {
                    return Err(format!("row {id} is held but the Mac closed it"));
                }
                Some(truth) if self.before_snapshot == 0 && *truth != held => {
                    return Err(format!("row {id} is stale: {held:?}, the Mac has {truth:?}"));
                }
                _ => {}
            }
        }
        if self.before_snapshot == 0 {
            let tainted = self.phone.rule.tainted().into_iter().collect::<BTreeSet<_>>();
            if !self.limits && !tainted.is_empty() {
                return Err(format!("{} rows tainted under the default bounds", tainted.len()));
            }
            // Under tight bounds a tainted row can be whole again as a base, after its page: it
            // waits for its promotion (Swift promotes a row whose place is in range).
            let waiting: BTreeSet<u64> =
                if self.limits { self.phone.rule.bases().into_iter().collect() } else { BTreeSet::new() };
            for id in &self.phone.delivered {
                if truth.contains_key(id)
                    && !self.phone.rows.contains_key(id)
                    && !tainted.contains(id)
                    && !waiting.contains(id)
                {
                    return Err(format!("row {id} of a delivered page is missing"));
                }
            }
        }
        let stats = self.phone.rule.stats();
        if stats.held as usize != self.phone.rows.len() {
            return Err(format!("the rule holds {} rows, the phone {}", stats.held, self.phone.rows.len()));
        }
        if stats.kept as usize != self.phone.kept.len() {
            return Err(format!("the rule keeps {} events, the phone {}", stats.kept, self.phone.kept.len()));
        }
        Ok(())
    }

    /// After the last page and the last event: the phone's rows are the Mac's.
    fn check_whole(&mut self) -> Result<(), String> {
        self.check(true)?;
        if self.oracle.rows != self.mac.list.rows {
            return Err("the oracle did not follow the Mac".into());
        }
        let tainted = self.phone.rule.tainted().into_iter().collect::<BTreeSet<_>>();
        let mut missing = 0;
        for row in &self.mac.list.rows {
            match self.phone.rows.get(&row.id) {
                Some(held) if held == row => {}
                Some(held) => {
                    return Err(format!("at the end row {} is stale: {held:?}, the Mac has {row:?}", row.id));
                }
                None if tainted.contains(&row.id) => missing += 1,
                None => return Err(format!("at the end row {} is missing", row.id)),
            }
        }
        if self.phone.rows.len() + missing != self.mac.list.rows.len() {
            return Err(format!(
                "at the end the phone holds {} rows, the Mac {}",
                self.phone.rows.len(),
                self.mac.list.rows.len()
            ));
        }
        if !self.phone.kept.is_empty() && tainted.is_empty() {
            // Only events about rows the snapshot never held (added and closed around it) may stay.
            let stray = self
                .phone
                .kept
                .values()
                .filter(|event| self.mac.list.place(event.workspace).is_some())
                .count();
            if stray > 0 {
                return Err(format!("{stray} kept events for rows the Mac still has were never replayed"));
            }
        }
        Ok(())
    }

    fn run(&mut self, shape: Shape, changes: usize) -> Result<(), String> {
        match shape {
            Shape::Mixed => {
                let mut left = changes;
                while left > 0 || !self.pages.is_empty() {
                    match self.rng.next() % 10 {
                        0..=4 if left > 0 => {
                            let near = self.rng.chance(30);
                            self.changes(1, near);
                            left -= 1;
                        }
                        5..=7 => {
                            self.deliver_event()?;
                        }
                        _ => {
                            self.deliver_page()?;
                        }
                    }
                }
            }
            Shape::StormBeforeSecondPage => {
                self.deliver_page()?;
                self.changes(changes, false);
                self.drain_events()?;
                while self.deliver_page()? {
                    if self.rng.chance(50) {
                        self.changes(3, true);
                    }
                }
            }
            Shape::BurstBetweenPages => {
                let pages = self.pages.len().max(1);
                while self.deliver_page()? {
                    let near = self.rng.chance(50);
                    self.changes(changes / pages + 1, near);
                    self.drain_events()?;
                }
            }
            Shape::EventsAfterPages => {
                let pages = self.pages.len().max(1);
                while self.deliver_page()? {
                    self.changes(changes / pages + 1, false);
                }
            }
            Shape::Seam => {
                let pages = self.pages.len().max(1);
                while self.deliver_page()? {
                    self.changes(changes / pages + 1, true);
                    if self.rng.chance(70) {
                        self.drain_events()?;
                    }
                }
            }
            Shape::BulkClose => {
                let half = self.pages.len() / 2;
                for _ in 0..half.max(1) {
                    self.deliver_page()?;
                }
                for _ in 0..500 {
                    let aim = self.aim(false);
                    self.mac.close(&mut self.rng, aim);
                }
                self.changes(changes / 4, false);
                if self.rng.chance(50) {
                    self.drain_events()?;
                }
                while self.deliver_page()? {
                    self.deliver_event()?;
                }
            }
            Shape::EventsBeforeFirstPage => {
                self.changes(changes, false);
                self.deliver_page()?;
                self.drain_events()?;
                while self.deliver_page()? {}
            }
        }
        self.drain_events()?;
        while self.deliver_page()? {}
        self.drain_events()?;
        // Every page is in: every row kept as a base is in range.
        for id in self.phone.promote(None)? {
            self.check_row(id)?;
        }
        self.check_whole()
    }
}

fn sweep(rows: usize, page_rows: usize, seeds: u64, changes: usize) {
    let mut failures = Vec::new();
    for seed in 0..seeds {
        let shape = SHAPES[(seed % SHAPES.len() as u64) as usize];
        let mut run = Run::new(seed + rows as u64 * 1_000_003, rows, page_rows, None);
        if let Err(error) = run.run(shape, changes) {
            failures.push(format!("rows={rows} seed={seed} shape={shape:?}: {error}"));
            if failures.len() >= 5 {
                break;
            }
        }
    }
    println!(
        "PROGRESSIVE-RULE | rows {rows} | page {page_rows} | seeds {seeds} | changes per run {changes} | failures {} |",
        failures.len()
    );
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

#[test]
fn sweep_301_rows() {
    sweep(301, 68, 3000, 400);
}

#[test]
fn sweep_600_rows() {
    sweep(600, 68, 3000, 800);
}

#[test]
fn sweep_1488_rows() {
    sweep(1488, 68, 1400, 2000);
}

#[test]
fn sweep_3550_rows() {
    sweep(3550, 68, 700, 4000);
}

/// A storm of thousands of changes before the second page, at every size.
#[test]
fn storm_of_thousands_before_the_second_page() {
    for rows in [301, 600, 1488, 3550] {
        for seed in 0..40 {
            let mut run = Run::new(seed + 77, rows, 68, None);
            run.run(Shape::StormBeforeSecondPage, 6000)
                .unwrap_or_else(|error| panic!("rows={rows} seed={seed}: {error}"));
        }
    }
}

/// Pages of one row and of the whole list: the seams are everywhere, or nowhere.
#[test]
fn page_sizes_at_the_extremes() {
    for page_rows in [1, 2, 7, 300, 10_000] {
        for seed in 0..120 {
            let shape = SHAPES[(seed % SHAPES.len() as u64) as usize];
            let mut run = Run::new(seed + 5, 320, page_rows, None);
            run.run(shape, 500)
                .unwrap_or_else(|error| panic!("page={page_rows} seed={seed} {shape:?}: {error}"));
        }
    }
}

/// Under tight bounds rows are tainted instead of shown stale: everything the phone holds is
/// still the Mac's, and only tainted rows are missing at the end.
#[test]
fn tight_bounds_taint_rows_and_never_show_a_stale_one() {
    let mut tainted_runs = 0;
    for seed in 0..600 {
        let shape = SHAPES[(seed % SHAPES.len() as u64) as usize];
        let mut run = Run::new(seed + 31, 600, 68, Some((24, 3)));
        run.run(shape, 1500).unwrap_or_else(|error| panic!("seed={seed} {shape:?}: {error}"));
        if !run.phone.rule.tainted().is_empty() {
            tainted_runs += 1;
        }
    }
    assert!(tainted_runs > 50, "the bounds were never reached ({tainted_runs} runs)");
}

fn page_row(workspace: u64, take: bool, replay: &[u64]) -> ProgressivePageRow {
    ProgressivePageRow { workspace, take, base: None, replay: replay.to_vec() }
}

#[test]
fn a_held_row_applies_and_a_close_tombstones_it() {
    let rule = ProgressiveList::new();
    assert_eq!(rule.page(vec![1, 2]), vec![page_row(1, true, &[]), page_row(2, true, &[])]);
    assert_eq!(rule.event(1, ProgressiveEvent::Nested, 10).action, ProgressiveAction::Apply);
    assert_eq!(rule.event(1, ProgressiveEvent::Closed, 11).action, ProgressiveAction::Apply);
    assert!(!rule.holds(1));
    // A page that names it again (a resumed read) does not bring it back, nor does a replayed event.
    assert_eq!(rule.page(vec![1]), vec![page_row(1, false, &[])]);
    assert_eq!(rule.event(1, ProgressiveEvent::Whole { in_range: true }, 12).action, ProgressiveAction::Drop);
}

#[test]
fn nested_events_for_a_row_not_held_wait_for_its_page() {
    let rule = ProgressiveList::new();
    assert_eq!(rule.event(7, ProgressiveEvent::Nested, 1).action, ProgressiveAction::Defer);
    assert_eq!(rule.event(7, ProgressiveEvent::Nested, 2).action, ProgressiveAction::Defer);
    assert_eq!(rule.stats().kept, 2);
    assert_eq!(rule.page(vec![7]), vec![page_row(7, true, &[1, 2])]);
    assert_eq!(rule.stats().kept, 0);
    assert_eq!(rule.event(7, ProgressiveEvent::Nested, 3).action, ProgressiveAction::Apply);
}

#[test]
fn a_whole_row_is_held_at_once_and_its_page_row_is_skipped() {
    let rule = ProgressiveList::new();
    assert_eq!(rule.event(5, ProgressiveEvent::Nested, 1).action, ProgressiveAction::Defer);
    let whole = rule.event(5, ProgressiveEvent::Whole { in_range: true }, 2);
    assert_eq!((whole.action, whole.freed), (ProgressiveAction::Apply, vec![1]));
    assert!(rule.holds(5));
    assert_eq!(rule.page(vec![5]), vec![page_row(5, false, &[])]);
}

#[test]
fn a_row_closed_before_its_page_never_shows() {
    let rule = ProgressiveList::new();
    assert_eq!(rule.event(9, ProgressiveEvent::Nested, 1).action, ProgressiveAction::Defer);
    let closed = rule.event(9, ProgressiveEvent::Closed, 2);
    assert_eq!((closed.action, closed.freed), (ProgressiveAction::Drop, vec![1]));
    assert_eq!(rule.event(9, ProgressiveEvent::Nested, 3).action, ProgressiveAction::Drop);
    assert_eq!(rule.page(vec![9]), vec![page_row(9, false, &[])]);
}

#[test]
fn a_row_added_and_closed_before_any_page_leaves_nothing() {
    let rule = ProgressiveList::new();
    assert_eq!(
        rule.event(40, ProgressiveEvent::Whole { in_range: true }, 1).action,
        ProgressiveAction::Apply
    );
    assert!(rule.holds(40));
    assert_eq!(rule.event(40, ProgressiveEvent::Closed, 2).action, ProgressiveAction::Apply);
    assert_eq!(rule.stats().held, 0);
}

#[test]
fn a_row_with_too_many_kept_events_is_tainted_until_a_whole_row_comes() {
    let rule = ProgressiveList::with_limits(100, 2);
    assert_eq!(rule.event(3, ProgressiveEvent::Nested, 1).action, ProgressiveAction::Defer);
    assert_eq!(rule.event(3, ProgressiveEvent::Nested, 2).action, ProgressiveAction::Defer);
    let over = rule.event(3, ProgressiveEvent::Nested, 3);
    assert_eq!((over.action, over.freed), (ProgressiveAction::Drop, vec![1, 2]));
    assert_eq!(rule.tainted(), vec![3]);
    assert_eq!(rule.page(vec![3]), vec![page_row(3, false, &[])]);
    assert_eq!(rule.event(3, ProgressiveEvent::Whole { in_range: true }, 4).action, ProgressiveAction::Apply);
    assert!(rule.tainted().is_empty());
}

#[test]
fn a_whole_row_out_of_range_waits_as_the_base_of_its_page_row() {
    let rule = ProgressiveList::new();
    assert_eq!(rule.event(8, ProgressiveEvent::Nested, 1).action, ProgressiveAction::Defer);
    let far = rule.event(8, ProgressiveEvent::Whole { in_range: false }, 2);
    assert_eq!((far.action, far.freed), (ProgressiveAction::Defer, vec![1]));
    assert_eq!(rule.event(8, ProgressiveEvent::Nested, 3).action, ProgressiveAction::Defer);
    assert!(!rule.holds(8));
    assert_eq!(rule.bases(), vec![8]);
    assert_eq!(
        rule.page(vec![8]),
        vec![ProgressivePageRow { workspace: 8, take: true, base: Some(2), replay: vec![3] }]
    );
    assert!(rule.bases().is_empty());
}

#[test]
fn a_new_row_out_of_range_is_promoted_when_the_pages_reach_its_place() {
    let rule = ProgressiveList::new();
    // Added far down: no page of the snapshot will ever bring it.
    assert_eq!(
        rule.event(900, ProgressiveEvent::Whole { in_range: false }, 1).action,
        ProgressiveAction::Defer
    );
    assert_eq!(rule.event(900, ProgressiveEvent::Nested, 2).action, ProgressiveAction::Defer);
    assert_eq!(
        rule.promote(vec![900, 901]),
        vec![
            ProgressivePageRow { workspace: 900, take: true, base: Some(1), replay: vec![2] },
            ProgressivePageRow { workspace: 901, take: false, base: None, replay: vec![] },
        ]
    );
    assert!(rule.holds(900));
    // Closed while it waited: nothing to promote.
    assert_eq!(
        rule.event(902, ProgressiveEvent::Whole { in_range: false }, 3).action,
        ProgressiveAction::Defer
    );
    assert_eq!(rule.event(902, ProgressiveEvent::Closed, 4).freed, vec![3]);
    assert_eq!(rule.promote(vec![902]), vec![page_row(902, false, &[])]);
}
