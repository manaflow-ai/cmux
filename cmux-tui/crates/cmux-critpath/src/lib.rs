//! Critical path, drag and speed-of-light gaps from our own trace streams (RFD "Speed of light").
//!
//! The ideas are borrowed (the critical path method's *drag*, Brendan Gregg's off-CPU and wakeup
//! analysis, Rewind's `rewind time`, Nvidia's speed-of-light habit); the code and the data are ours.
//!
//! A run is a [`Graph`]: nodes in causal order (every dependency has a lower index), each with its
//! own `[start, end]` and the nodes it *follows from* (the ones whose end let it start: the waker).
//! The analysis replays the run as a schedule in which a node starts when its last dependency ends
//! plus the wait it really had (its *gap*), so a change to one node's duration moves everything
//! after it, as it would have in the real run:
//!
//! - **critical path**: from the node that ends last, back through the latest-ending dependency
//!   each time; its length is the run's elapsed time;
//! - **drag** of a category (or of one node): how much sooner the run ends when every node of it
//!   takes no time. Drag is never more than the category's time on the path, and less when a
//!   parallel branch takes over (two tool calls in one assistant message);
//! - **state** of each node (ours, model, tool, wait), so the path's off-CPU share falls out.
//!
//! Inputs today: acpmux's per-session event logs ([`acpmux`]), and any JSONL span file
//! ([`spans`]) so landing, CI and nightly timelines feed the same analysis.

pub mod acpmux;
mod json_scan;
pub mod spans;

use std::collections::{BTreeMap, BinaryHeap, HashMap};

/// Who was doing the work in a node: what a flame graph colors it by.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum State {
    /// Our own code computing (acpmux, glaeda-gh, a tool we wrote).
    Ours,
    /// A model vendor generating: off our CPU, on theirs.
    Model,
    /// A tool the agent ran (a shell command, a subagent).
    Tool,
    /// Nobody working: a queue, a stall, a wait for a wake.
    Wait,
}

impl State {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Ours => "ours",
            Self::Model => "model",
            Self::Tool => "tool",
            Self::Wait => "wait",
        }
    }

    pub fn parse(text: &str) -> Self {
        match text {
            "ours" | "on" | "cpu" => Self::Ours,
            "model" => Self::Model,
            "tool" => Self::Tool,
            _ => Self::Wait,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Node {
    /// What this step was (a tool call's command, a stage's name).
    pub name: String,
    /// What it is grouped by for drag: `tool:Bash:cargo`, `acpmux:prompt-write`.
    pub cat: String,
    pub state: State,
    /// Milliseconds (any epoch, the same for one graph).
    pub start: i64,
    pub end: i64,
    /// Indexes of the nodes it follows from; every one is lower than this node's own.
    pub deps: Vec<usize>,
}

impl Node {
    pub fn dur(&self) -> i64 {
        (self.end - self.start).max(0)
    }
}

/// One run: a turn, a delivery, a landing.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Graph {
    /// Which run (a session and turn, a PR).
    pub label: String,
    pub nodes: Vec<Node>,
}

/// One stretch of the critical path.
#[derive(Clone, Debug, PartialEq)]
pub struct Segment {
    pub node: usize,
    /// The wait before the node started after its waker ended (0 when it started at once).
    pub gap: i64,
    pub dur: i64,
}

struct PreparedReplay<'a> {
    gaps: &'a [i64],
    origin: i64,
    full_ends: &'a [i64],
    full: i64,
    path: &'a [Segment],
}

struct ReplayBase<'a> {
    gaps: &'a [i64],
    full_ends: &'a [i64],
    prefix_max: &'a [i64],
    origin: i64,
}

impl Graph {
    pub fn push(&mut self, node: Node) -> usize {
        debug_assert!(node.deps.iter().all(|&d| d < self.nodes.len()));
        self.nodes.push(node);
        self.nodes.len() - 1
    }

    /// The wait each node had after its last dependency ended (a root: none).
    fn gaps(&self) -> Vec<i64> {
        self.nodes
            .iter()
            .map(|n| match n.deps.iter().filter_map(|&d| self.nodes.get(d)).map(|p| p.end).max() {
                Some(ready) => (n.start - ready).max(0),
                None => 0,
            })
            .collect()
    }

    fn replay_into(
        &self,
        gaps: &[i64],
        origin: i64,
        ends: &mut Vec<i64>,
        zero: impl Fn(usize, &Node) -> bool,
    ) -> i64 {
        ends.clear();
        ends.reserve(self.nodes.len());
        let mut last = origin;
        for ((i, n), &gap) in self.nodes.iter().enumerate().zip(gaps) {
            // Every dependency is lower than `i` (`push` checks it), so its end is already in.
            let begin = match n.deps.iter().filter_map(|&d| ends.get(d)).max() {
                Some(&ready) => ready + gap,
                None => n.start,
            };
            let end = begin + if zero(i, n) { 0 } else { n.dur() };
            ends.push(end);
            last = last.max(end);
        }
        last
    }

    /// Replays only from `start_at..` assuming `base.full_ends[..start_at]` and `base.prefix_max` are unchanged.
    fn replay_from(
        &self,
        base: &ReplayBase<'_>,
        start_at: usize,
        ends: &mut Vec<i64>,
        zero: impl Fn(usize, &Node) -> bool,
    ) -> i64 {
        ends.clear();
        let copy_len = start_at.min(base.full_ends.len());
        if let Some(prefix) = base.full_ends.get(..copy_len) {
            ends.extend_from_slice(prefix);
        }
        let mut last = if copy_len > 0 {
            base.prefix_max.get(copy_len - 1).copied().unwrap_or(base.origin).max(base.origin)
        } else {
            base.origin
        };
        let tail_nodes = self.nodes.get(copy_len..).unwrap_or_default();
        let tail_gaps = base.gaps.get(copy_len..).unwrap_or_default();
        for ((offset, n), &gap) in tail_nodes.iter().enumerate().zip(tail_gaps) {
            let i = copy_len.saturating_add(offset);
            let mut ready = i64::MIN;
            for &d in &n.deps {
                if let Some(&e) = ends.get(d)
                    && e > ready
                {
                    ready = e;
                }
            }
            let begin = if ready == i64::MIN { n.start } else { ready + gap };
            let end = begin + if zero(i, n) { 0 } else { n.dur() };
            ends.push(end);
            last = last.max(end);
        }
        last
    }

    /// Exact single-node drag `full - makespan_with(|i, _| i == u)` for every node `u` in `0..N`
    /// in `O((N + E) log E)` via forward/backward longest paths + flat-CSR bypass-edge sweep line.
    fn all_node_drags(&self, gaps: &[i64], full_ends: &[i64], origin: i64, full: i64) -> Vec<i64> {
        let n = self.nodes.len();
        if n == 0 {
            return Vec::new();
        }
        let mut is_root = vec![true; n];
        let mut bwd_after = vec![0i64; n];
        let mut out_deg = vec![0usize; n];
        let mut total_crossing = 0usize;
        for j in (0..n).rev() {
            let Some(node) = self.nodes.get(j) else { continue };
            let gap = gaps.get(j).copied().unwrap_or(0);
            let tail = gap + node.dur() + bwd_after.get(j).copied().unwrap_or(0);
            let mut has_valid_dep = false;
            for &d in &node.deps {
                if d < j {
                    has_valid_dep = true;
                    if let Some(slot) = bwd_after.get_mut(d) {
                        *slot = (*slot).max(tail);
                    }
                    if j > d + 1
                        && let Some(cnt) = out_deg.get_mut(d)
                    {
                        *cnt += 1;
                        total_crossing += 1;
                    }
                }
            }
            if has_valid_dep && let Some(flag) = is_root.get_mut(j) {
                *flag = false;
            }
        }
        // Flat CSR for crossing edges `d -> j` (`j > d + 1`): skip completely when none exist.
        let mut out_start = Vec::new();
        let mut out_edges = Vec::new();
        if total_crossing > 0 {
            out_start.resize(n + 1, 0);
            let mut acc = 0usize;
            for (i, &deg) in out_deg.iter().enumerate() {
                if let Some(slot) = out_start.get_mut(i) {
                    *slot = acc;
                }
                acc += deg;
            }
            if let Some(slot) = out_start.get_mut(n) {
                *slot = acc;
            }
            let mut cursor = out_start.clone();
            out_edges.resize(total_crossing, (0i64, 0usize));
            for (j, node) in self.nodes.iter().enumerate() {
                let gap = gaps.get(j).copied().unwrap_or(0);
                let tail = gap + node.dur() + bwd_after.get(j).copied().unwrap_or(0);
                for &d in &node.deps {
                    if j > d + 1
                        && let Some(from_end) = full_ends.get(d).copied()
                        && let Some(pos) = cursor.get_mut(d)
                    {
                        if let Some(edge_slot) = out_edges.get_mut(*pos) {
                            *edge_slot = (from_end + tail, j);
                        }
                        *pos += 1;
                    }
                }
            }
        }
        // Suffix max of root-started path ends strictly after `u`.
        let mut suffix_root_after = vec![i64::MIN; n];
        let mut run_root = i64::MIN;
        for u in (0..n).rev() {
            if let Some(slot) = suffix_root_after.get_mut(u) {
                *slot = run_root;
            }
            if is_root.get(u).copied().unwrap_or(false)
                && let Some(node) = self.nodes.get(u)
            {
                let root_end = node.start + node.dur() + bwd_after.get(u).copied().unwrap_or(0);
                run_root = run_root.max(root_end);
            }
        }
        // Sweep `u = 0..n` tracking crossing edges `(a -> b)` with `a < u < b`.
        let mut heap: BinaryHeap<(i64, usize)> = BinaryHeap::new();
        let mut prefix_end = i64::MIN;
        let mut drags = Vec::with_capacity(n);
        for u in 0..n {
            while heap.peek().is_some_and(|&(_, b)| b <= u) {
                heap.pop();
            }
            let cross = heap.peek().map_or(i64::MIN, |&(val, _)| val);
            let dur = self.nodes.get(u).map_or(0, Node::dur);
            let fwd = full_ends.get(u).copied().unwrap_or(origin);
            let bwd = bwd_after.get(u).copied().unwrap_or(0);
            let thru_u = fwd - dur + bwd;
            let suffix = suffix_root_after.get(u).copied().unwrap_or(i64::MIN);
            let without_u = origin.max(thru_u).max(prefix_end).max(suffix).max(cross);
            drags.push(full - without_u);
            prefix_end = prefix_end.max(fwd);
            let start = out_start.get(u).copied().unwrap_or(0);
            let end = out_start.get(u + 1).copied().unwrap_or(start);
            if let Some(edges) = out_edges.get(start..end) {
                for &edge in edges {
                    heap.push(edge);
                }
            }
        }
        drags
    }

    fn critical_path_with_gaps(&self, gaps: &[i64]) -> Vec<Segment> {
        let end_of = |i: usize| self.nodes.get(i).map_or(i64::MIN, |n| n.end);
        let Some(mut at) = (0..self.nodes.len()).max_by_key(|&i| (end_of(i), i)) else {
            return Vec::new();
        };
        let mut path = Vec::new();
        while let Some(n) = self.nodes.get(at) {
            path.push(Segment { node: at, gap: gaps.get(at).copied().unwrap_or(0), dur: n.dur() });
            match n.deps.iter().copied().max_by_key(|&d| (end_of(d), d)) {
                Some(waker) => at = waker,
                None => break,
            }
        }
        path.reverse();
        path
    }

    fn drag_by_cat_for_each(
        &self,
        prep: &PreparedReplay<'_>,
        sorted: bool,
        mut emit: impl FnMut(&str, i64, i64),
    ) {
        let PreparedReplay { gaps, origin, full_ends, full, path } = *prep;
        let mut cat_to_id: HashMap<&str, usize> = HashMap::with_capacity(path.len().min(32));
        let mut cats: Vec<(&str, i64)> = Vec::with_capacity(path.len().min(32));
        for seg in path {
            if let Some(n) = self.nodes.get(seg.node) {
                let key = n.cat.as_str();
                if let Some(&cid) = cat_to_id.get(key) {
                    if let Some(slot) = cats.get_mut(cid) {
                        slot.1 = slot.1.saturating_add(seg.dur);
                    }
                } else {
                    let cid = cats.len();
                    cat_to_id.insert(key, cid);
                    cats.push((key, seg.dur));
                }
            }
        }
        if cats.is_empty() {
            return;
        }
        let mut counts = vec![0usize; cats.len()];
        let mut first_idx = vec![usize::MAX; cats.len()];
        let mut node_cat = vec![usize::MAX; self.nodes.len()];
        for (i, n) in self.nodes.iter().enumerate() {
            if let Some(&cid) = cat_to_id.get(n.cat.as_str()) {
                if let Some(slot) = node_cat.get_mut(i) {
                    *slot = cid;
                }
                if let Some(c) = counts.get_mut(cid) {
                    *c = c.saturating_add(1);
                }
                if let Some(f) = first_idx.get_mut(cid)
                    && *f == usize::MAX
                {
                    *f = i;
                }
            }
        }
        let singleton_count = counts.iter().filter(|&&c| c == 1).count();
        let single_drags = if singleton_count >= 2 {
            self.all_node_drags(gaps, full_ends, origin, full)
        } else {
            Vec::new()
        };
        let needs_replay =
            counts.iter().any(|&c| c != 1) || (singleton_count < 2 && singleton_count > 0);
        let mut prefix_max = if needs_replay {
            let mut pm = Vec::with_capacity(full_ends.len());
            let mut run = origin;
            for &e in full_ends {
                run = run.max(e);
                pm.push(run);
            }
            pm
        } else {
            Vec::new()
        };
        let base = ReplayBase { gaps, full_ends, prefix_max: &prefix_max, origin };
        let mut scratch_ends =
            if needs_replay { Vec::with_capacity(self.nodes.len()) } else { Vec::new() };
        if sorted {
            let mut order: Vec<usize> = (0..cats.len()).collect();
            order.sort_unstable_by(|&a, &b| {
                let ca = cats.get(a).map_or("", |x| x.0);
                let cb = cats.get(b).map_or("", |x| x.0);
                ca.cmp(cb)
            });
            for cid in order {
                let Some(&(cat, path_ms)) = cats.get(cid) else { continue };
                let count = counts.get(cid).copied().unwrap_or(0);
                let first = first_idx.get(cid).copied().unwrap_or(0);
                let drag = if count == 1 && !single_drags.is_empty() {
                    single_drags.get(first).copied().unwrap_or(0)
                } else {
                    let without = self.replay_from(&base, first, &mut scratch_ends, |i, _| {
                        node_cat.get(i).copied() == Some(cid)
                    });
                    full.saturating_sub(without)
                };
                emit(cat, drag, path_ms);
            }
        } else {
            for (cid, &(cat, path_ms)) in cats.iter().enumerate() {
                let count = counts.get(cid).copied().unwrap_or(0);
                let first = first_idx.get(cid).copied().unwrap_or(0);
                let drag = if count == 1 && !single_drags.is_empty() {
                    single_drags.get(first).copied().unwrap_or(0)
                } else {
                    let without = self.replay_from(&base, first, &mut scratch_ends, |i, _| {
                        node_cat.get(i).copied() == Some(cid)
                    });
                    full.saturating_sub(without)
                };
                emit(cat, drag, path_ms);
            }
        }
        let _ = &mut prefix_max;
    }

    fn drag_by_cat_prepared(
        &self,
        gaps: &[i64],
        origin: i64,
        full_ends: &[i64],
        full: i64,
        path: &[Segment],
    ) -> Vec<(String, i64, i64)> {
        let mut out = Vec::new();
        self.drag_by_cat_for_each(
            &PreparedReplay { gaps, origin, full_ends, full, path },
            true,
            |cat, drag, path_ms| {
                out.push((cat.to_string(), drag, path_ms));
            },
        );
        out
    }

    /// The run's end when the nodes `zero` says are taken to cost nothing. Roots keep their real
    /// start (an arrival from outside the run); every other node starts when its last dependency
    /// ends plus its own gap.
    pub fn makespan_with(&self, zero: impl Fn(usize, &Node) -> bool) -> i64 {
        let gaps = self.gaps();
        let origin = self.origin();
        let mut ends = Vec::with_capacity(self.nodes.len());
        self.replay_into(&gaps, origin, &mut ends, zero)
    }

    pub fn origin(&self) -> i64 {
        self.nodes.iter().map(|n| n.start).min().unwrap_or(0)
    }

    /// Elapsed time of the run as recorded: first start to last end.
    pub fn elapsed(&self) -> i64 {
        self.makespan_with(|_, _| false) - self.origin()
    }

    /// The critical path, first segment first.
    pub fn critical_path(&self) -> Vec<Segment> {
        let end_of = |i: usize| self.nodes.get(i).map_or(i64::MIN, |n| n.end);
        let Some(mut at) = (0..self.nodes.len()).max_by_key(|&i| (end_of(i), i)) else {
            return Vec::new();
        };
        let mut path = Vec::with_capacity(self.nodes.len().min(32));
        while let Some(n) = self.nodes.get(at) {
            let mut best_waker: Option<(i64, usize)> = None;
            for &d in &n.deps {
                if let Some(p) = self.nodes.get(d) {
                    let cand = (p.end, d);
                    if best_waker.is_none_or(|cur| cand > cur) {
                        best_waker = Some(cand);
                    }
                }
            }
            let gap = match best_waker {
                Some((ready, _)) => (n.start - ready).max(0),
                None => 0,
            };
            path.push(Segment { node: at, gap, dur: n.dur() });
            match best_waker {
                Some((_, waker)) => at = waker,
                None => break,
            }
        }
        path.reverse();
        path
    }

    /// Drag of every category with time on the critical path: (category, drag ms, path ms).
    pub fn drag_by_cat(&self) -> Vec<(String, i64, i64)> {
        if self.nodes.is_empty() {
            return Vec::new();
        }
        let gaps = self.gaps();
        let origin = self.origin();
        let mut full_ends = Vec::with_capacity(self.nodes.len());
        let full = self.replay_into(&gaps, origin, &mut full_ends, |_, _| false);
        let path = self.critical_path_with_gaps(&gaps);
        self.drag_by_cat_prepared(&gaps, origin, &full_ends, full, &path)
    }

    /// Drag of each node on the critical path, longest first: (node, drag ms).
    pub fn drag_by_node(&self) -> Vec<(usize, i64)> {
        if self.nodes.is_empty() {
            return Vec::new();
        }
        let gaps = self.gaps();
        let origin = self.origin();
        let mut full_ends = Vec::with_capacity(self.nodes.len());
        let full = self.replay_into(&gaps, origin, &mut full_ends, |_, _| false);
        let all_drags = self.all_node_drags(&gaps, &full_ends, origin, full);
        let mut out: Vec<(usize, i64)> = self
            .critical_path_with_gaps(&gaps)
            .into_iter()
            .map(|seg| (seg.node, all_drags.get(seg.node).copied().unwrap_or(0)))
            .collect();
        out.sort_unstable_by_key(|&(i, d)| (-d, i));
        out
    }

    /// Path time per state, and the wait gaps (which are always `Wait`).
    pub fn path_by_state(&self) -> BTreeMap<State, i64> {
        let mut out = BTreeMap::new();
        for seg in self.critical_path() {
            if let Some(n) = self.nodes.get(seg.node) {
                *out.entry(n.state).or_default() += seg.dur;
            }
            *out.entry(State::Wait).or_default() += seg.gap;
        }
        out
    }
}

/// Totals over many runs (every turn of a day): what would shorten them all.
#[derive(Clone, Debug, Default)]
pub struct Rollup {
    pub runs: usize,
    pub elapsed_ms: i64,
    /// category -> (drag ms summed over runs, path ms summed over runs, runs it was on the path)
    pub cats: BTreeMap<String, (i64, i64, usize)>,
    pub states: BTreeMap<State, i64>,
}

impl Rollup {
    pub fn add(&mut self, g: &Graph) {
        if g.nodes.is_empty() {
            return;
        }
        self.runs += 1;
        let gaps = g.gaps();
        let origin = g.origin();
        let mut full_ends = Vec::with_capacity(g.nodes.len());
        let full = g.replay_into(&gaps, origin, &mut full_ends, |_, _| false);
        self.elapsed_ms += full - origin;
        let path = g.critical_path_with_gaps(&gaps);
        g.drag_by_cat_for_each(
            &PreparedReplay { gaps: &gaps, origin, full_ends: &full_ends, full, path: &path },
            false,
            |cat, drag, path_ms| {
                if let Some(e) = self.cats.get_mut(cat) {
                    e.0 = e.0.saturating_add(drag);
                    e.1 = e.1.saturating_add(path_ms);
                    e.2 = e.2.saturating_add(1);
                } else {
                    self.cats.insert(cat.to_string(), (drag, path_ms, 1));
                }
            },
        );
        for seg in &path {
            if let Some(n) = g.nodes.get(seg.node) {
                *self.states.entry(n.state).or_default() += seg.dur;
            }
            *self.states.entry(State::Wait).or_default() += seg.gap;
        }
    }

    /// Categories by drag, largest first.
    pub fn top(&self) -> Vec<(&str, i64, i64, usize)> {
        let mut v: Vec<_> = self.cats.iter().map(|(c, &(d, p, n))| (c.as_str(), d, p, n)).collect();
        v.sort_unstable_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(b.0)));
        v
    }
}

/// Percentiles of a sample, nearest rank: (p50, p90, p99, max).
pub fn quantiles(values: &mut [i64]) -> (i64, i64, i64, i64) {
    if values.is_empty() {
        return (0, 0, 0, 0);
    }
    values.sort_unstable();
    let last = values.len() - 1;
    let at =
        |q: f64| values.get(((q * values.len() as f64) as usize).min(last)).copied().unwrap_or(0);
    (at(0.5), at(0.9), at(0.99), values.last().copied().unwrap_or(0))
}

/// Chrome/Perfetto trace-event JSON (ui.perfetto.dev opens it): one track per graph, a slice per
/// node, and a flow arrow from each waker to the node it woke. The event-time view.
pub fn perfetto(graphs: &[Graph]) -> serde_json::Value {
    use serde_json::json;
    let est: usize = graphs
        .iter()
        .map(|g| {
            let deps: usize = g.nodes.iter().map(|n| n.deps.len()).sum();
            g.nodes.len().saturating_add(deps.saturating_mul(2)).saturating_add(1)
        })
        .sum();
    let mut events = Vec::with_capacity(est);
    let mut flow = 0u64;
    let mut on_path: Vec<bool> = Vec::new();
    for (tid, g) in graphs.iter().enumerate() {
        events.push(json!({"ph": "M", "name": "thread_name", "pid": 1, "tid": tid, "args": {"name": g.label}}));
        on_path.clear();
        on_path.resize(g.nodes.len(), false);
        for seg in g.critical_path() {
            if let Some(slot) = on_path.get_mut(seg.node) {
                *slot = true;
            }
        }
        for (i, n) in g.nodes.iter().enumerate() {
            let critical = on_path.get(i).copied().unwrap_or(false);
            events.push(json!({
                "ph": "X", "pid": 1, "tid": tid, "name": n.name, "cat": n.cat,
                "ts": n.start * 1000, "dur": n.dur() * 1000,
                "args": {"state": n.state.as_str(), "critical": critical},
            }));
            for &d in &n.deps {
                let Some(from) = g.nodes.get(d) else { continue };
                flow = flow.saturating_add(1);
                events.push(json!({"ph": "s", "id": flow, "pid": 1, "tid": tid, "ts": from.end * 1000, "name": "wake", "cat": "wake"}));
                events.push(json!({"ph": "f", "bp": "e", "id": flow, "pid": 1, "tid": tid, "ts": n.start * 1000, "name": "wake", "cat": "wake"}));
            }
        }
    }
    json!({"traceEvents": events, "displayTimeUnit": "ms"})
}

/// Folded stacks of the critical paths (flamegraph.pl, speedscope, inferno): `run;state;cat;name ms`,
/// waits as `wait;<what it waited for>`. The aggregate view: where path time goes, summed.
pub fn folded(graphs: &[Graph], by_run: bool) -> String {
    use std::fmt::Write as _;

    let mut stacks: BTreeMap<String, i64> = BTreeMap::new();
    let mut key_buf = String::with_capacity(160);
    for g in graphs {
        key_buf.clear();
        if by_run {
            sanitize_into(&mut key_buf, &g.label);
            key_buf.push(';');
        }
        let head_len = key_buf.len();
        for seg in g.critical_path() {
            let Some(n) = g.nodes.get(seg.node) else { continue };
            if seg.gap > 0 {
                key_buf.truncate(head_len);
                key_buf.push_str("wait;until:");
                sanitize_into(&mut key_buf, &n.cat);
                if let Some(slot) = stacks.get_mut(key_buf.as_str()) {
                    *slot = slot.saturating_add(seg.gap);
                } else {
                    stacks.insert(key_buf.clone(), seg.gap);
                }
            }
            if seg.dur > 0 {
                key_buf.truncate(head_len);
                key_buf.push_str(n.state.as_str());
                key_buf.push(';');
                sanitize_into(&mut key_buf, &n.cat);
                key_buf.push(';');
                sanitize_into(&mut key_buf, &n.name);
                if let Some(slot) = stacks.get_mut(key_buf.as_str()) {
                    *slot = slot.saturating_add(seg.dur);
                } else {
                    stacks.insert(key_buf.clone(), seg.dur);
                }
            }
        }
    }
    let est_bytes: usize = stacks.keys().map(|k| k.len().saturating_add(16)).sum();
    let mut out = String::with_capacity(est_bytes);
    for (k, v) in stacks {
        out.push_str(&k);
        out.push(' ');
        let _ = writeln!(&mut out, "{v}");
    }
    out
}

/// `v[key]` without the panic lint: a missing key (or a `v` that is not an object) reads as null.
pub fn field<'a>(v: &'a serde_json::Value, key: &str) -> &'a serde_json::Value {
    static NULL: serde_json::Value = serde_json::Value::Null;
    v.get(key).unwrap_or(&NULL)
}

fn sanitize_into(out: &mut String, text: &str) {
    if text.is_ascii() {
        let slice = text.as_bytes();
        let take = slice.len().min(80);
        if let Some(head) = slice.get(..take) {
            if !head.iter().any(|&b| matches!(b, b';' | b'\n' | b' '))
                && let Some(s) = text.get(..take)
            {
                out.push_str(s);
                return;
            }
            for &b in head {
                out.push(if matches!(b, b';' | b'\n' | b' ') { '_' } else { char::from(b) });
            }
        }
        return;
    }
    for c in text.chars().take(80) {
        out.push(if c == ';' || c == '\n' || c == ' ' { '_' } else { c });
    }
}

#[cfg(test)]
mod tests;
