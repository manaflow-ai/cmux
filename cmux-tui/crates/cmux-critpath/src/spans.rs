//! Generic JSONL span files as [`Graph`]s.
//!
//! One JSON object per line:
//! `{"run":"pr#1","id":"mac","name":"mac","cat":"ci:mac","state":"tool","start":0,"end":120,"follows":["push"]}`
//!
//! `start` and `end` are ms (or `start_s` / `end_s` in seconds). `run` defaults to `"run"`, `cat`
//! to `name`, `state` to `wait`, `follows` to `[]` (roots). `state` is ours, model, tool or wait.
//! A span that follows one the file never defines keeps its own start.

use crate::{Graph, Node, State};
use serde_json::Value;
use std::cmp::Reverse;
use std::collections::{BTreeMap, BinaryHeap, HashMap};

#[inline]
fn ms_pair(v: &Value, key_ms: &str, key_s: &str) -> Option<i64> {
    if let Some(x) = v.get(key_ms).and_then(Value::as_f64) {
        return Some(x as i64);
    }
    v.get(key_s).and_then(Value::as_f64).map(|s| (s * 1000.0) as i64)
}

struct ParsedSpan {
    start: i64,
    end: i64,
    value: Value,
}

/// The runs of a span file, in the order each run first appears. Lines that are not spans are
/// counted in the second value, never guessed.
pub fn parse(text: &str) -> (Vec<Graph>, usize) {
    let mut runs: BTreeMap<String, Vec<ParsedSpan>> = BTreeMap::new();
    let mut order = Vec::new();
    let mut bad = 0;
    for line in text.lines().filter(|l| !l.trim().is_empty()) {
        let Ok(v) = serde_json::from_str::<Value>(line) else {
            bad += 1;
            continue;
        };
        let (Some(start), Some(end)) =
            (ms_pair(&v, "start", "start_s"), ms_pair(&v, "end", "end_s"))
        else {
            bad += 1;
            continue;
        };
        let run = v.get("run").and_then(Value::as_str).unwrap_or("run");
        if let Some(list) = runs.get_mut(run) {
            list.push(ParsedSpan { start, end, value: v });
        } else {
            let owned = run.to_string();
            order.push(owned.clone());
            runs.insert(owned, vec![ParsedSpan { start, end, value: v }]);
        }
    }
    let graphs = order
        .into_iter()
        .map(|run| {
            let mut spans = runs.remove(&run).unwrap_or_default();
            spans.sort_by_key(|s| (s.start, s.end));
            build(run, spans)
        })
        .collect();
    (graphs, bad)
}

fn build(label: String, spans: Vec<ParsedSpan>) -> Graph {
    let n = spans.len();
    let mut g = Graph { label, nodes: Vec::with_capacity(n) };
    if n == 0 {
        return g;
    }

    // Assign each distinct known span id a dense integer id (0..num_ids).
    let mut id_table: HashMap<&str, usize> = HashMap::with_capacity(n);
    let mut span_id: Vec<Option<usize>> = Vec::with_capacity(n);
    for s in &spans {
        let id_num = s.value.get("id").and_then(Value::as_str).map(|id_str| {
            let next_id = id_table.len();
            *id_table.entry(id_str).or_insert(next_id)
        });
        span_id.push(id_num);
    }
    let num_ids = id_table.len();

    // Pre-resolve every span's known `follows` edges once in O(N + E).
    let mut follows_by_span: Vec<Vec<usize>> = Vec::with_capacity(n);
    let mut dependents: Vec<Vec<usize>> = vec![Vec::new(); num_ids];
    let mut in_deg: Vec<usize> = vec![0; n];
    for (idx, s) in spans.iter().enumerate() {
        let mut known_follows = Vec::new();
        if let Some(arr) = s.value.get("follows").and_then(Value::as_array) {
            for item in arr {
                if let Some(f) = item.as_str()
                    && let Some(&dep_id) = id_table.get(f)
                {
                    if !known_follows.contains(&dep_id) {
                        if let Some(dep_list) = dependents.get_mut(dep_id) {
                            dep_list.push(idx);
                        }
                        if let Some(deg) = in_deg.get_mut(idx) {
                            *deg = deg.saturating_add(1);
                        }
                    }
                    known_follows.push(dep_id);
                }
            }
        }
        follows_by_span.push(known_follows);
    }

    // Wave-by-wave Kahn's algorithm preserves the exact placement order of repeated
    // forward passes (`0..n`) in O((N + E) log N) instead of O(N^2).
    let mut current_pass: BinaryHeap<Reverse<usize>> = BinaryHeap::new();
    let mut next_pass: BinaryHeap<Reverse<usize>> = BinaryHeap::new();
    for (idx, &deg) in in_deg.iter().enumerate() {
        if deg == 0 {
            current_pass.push(Reverse(idx));
        }
    }

    let mut placed = vec![false; n];
    let mut id_node_index: Vec<Option<usize>> = vec![None; num_ids];
    let mut id_released = vec![false; num_ids];

    while !current_pass.is_empty() {
        while let Some(Reverse(idx)) = current_pass.pop() {
            let Some(s) = spans.get(idx) else { continue };
            let id_str = s.value.get("id").and_then(Value::as_str);
            let name = s.value.get("name").and_then(Value::as_str).or(id_str).unwrap_or("span");
            let deps = follows_by_span
                .get(idx)
                .map(|fl| {
                    fl.iter()
                        .filter_map(|&dep_id| id_node_index.get(dep_id).copied().flatten())
                        .collect()
                })
                .unwrap_or_default();
            let node = Node {
                name: name.to_string(),
                cat: s.value.get("cat").and_then(Value::as_str).unwrap_or(name).to_string(),
                state: State::parse(s.value.get("state").and_then(Value::as_str).unwrap_or("wait")),
                start: s.start,
                end: s.end,
                deps,
            };
            let at = g.push(node);
            if let Some(p) = placed.get_mut(idx) {
                *p = true;
            }
            if let Some(id_num) = span_id.get(idx).copied().flatten() {
                if let Some(slot) = id_node_index.get_mut(id_num) {
                    *slot = Some(at);
                }
                if !id_released.get(id_num).copied().unwrap_or(true) {
                    if let Some(flag) = id_released.get_mut(id_num) {
                        *flag = true;
                    }
                    if let Some(deps_of_id) = dependents.get(id_num) {
                        for &dep_span in deps_of_id {
                            if let Some(deg) = in_deg.get_mut(dep_span)
                                && *deg > 0
                            {
                                *deg -= 1;
                                if *deg == 0 {
                                    if dep_span > idx {
                                        current_pass.push(Reverse(dep_span));
                                    } else {
                                        next_pass.push(Reverse(dep_span));
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        std::mem::swap(&mut current_pass, &mut next_pass);
    }

    // A cycle of follows: what is left goes in as roots, so nothing is dropped.
    for (s, is_placed) in spans.iter().zip(&placed) {
        if !*is_placed {
            let name = s.value.get("name").and_then(Value::as_str).unwrap_or("span");
            g.push(Node {
                name: name.to_string(),
                cat: s.value.get("cat").and_then(Value::as_str).unwrap_or(name).to_string(),
                state: State::parse(s.value.get("state").and_then(Value::as_str).unwrap_or("wait")),
                start: s.start,
                end: s.end,
                deps: Vec::new(),
            });
        }
    }
    g
}
