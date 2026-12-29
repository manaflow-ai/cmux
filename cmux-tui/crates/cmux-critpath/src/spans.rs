//! Generic JSONL span files as [`Graph`]s.
//!
//! One JSON object per line:
//! `{"run":"pr#1","id":"mac","name":"mac","cat":"ci:mac","state":"tool","start":0,"end":120,"follows":["push"]}`
//!
//! `start` and `end` are ms (or `start_s` / `end_s` in seconds). `run` defaults to `"run"`, `cat`
//! to `name`, `state` to `wait`, `follows` to `[]` (roots). `state` is ours, model, tool or wait.
//! A span that follows one the file never defines keeps its own start.

use crate::json_scan::Scanner;
use crate::{Graph, Node, State};
use serde_json::Value;
use std::borrow::Cow;
use std::cmp::Reverse;
use std::collections::{BinaryHeap, HashMap};

#[inline]
fn ms_pair(v: &Value, key_ms: &str, key_s: &str) -> Option<i64> {
    if let Some(x) = v.get(key_ms).and_then(Value::as_f64) {
        return Some(x as i64);
    }
    v.get(key_s).and_then(Value::as_f64).map(|s| (s * 1000.0) as i64)
}

struct ParsedSpan<'a> {
    start: i64,
    end: i64,
    id: Option<Cow<'a, str>>,
    name: Option<Cow<'a, str>>,
    cat: Option<Cow<'a, str>>,
    state: State,
    follows: Vec<Cow<'a, str>>,
}

struct RawSpan<'a> {
    run: Option<Cow<'a, str>>,
    span: ParsedSpan<'a>,
}

fn parse_span_value_fallback(line: &str) -> Option<RawSpan<'static>> {
    let v = serde_json::from_str::<Value>(line).ok()?;
    let start = ms_pair(&v, "start", "start_s")?;
    let end = ms_pair(&v, "end", "end_s")?;
    let run = v.get("run").and_then(Value::as_str).map(|s| Cow::Owned(s.to_string()));
    let id = v.get("id").and_then(Value::as_str).map(|s| Cow::Owned(s.to_string()));
    let name = v.get("name").and_then(Value::as_str).map(|s| Cow::Owned(s.to_string()));
    let cat = v.get("cat").and_then(Value::as_str).map(|s| Cow::Owned(s.to_string()));
    let state = State::parse(v.get("state").and_then(Value::as_str).unwrap_or("wait"));
    let mut follows = Vec::new();
    if let Some(arr) = v.get("follows").and_then(Value::as_array) {
        follows.reserve(arr.len());
        for item in arr {
            if let Some(f) = item.as_str() {
                follows.push(Cow::Owned(f.to_string()));
            }
        }
    }
    Some(RawSpan { run, span: ParsedSpan { start, end, id, name, cat, state, follows } })
}

fn parse_span_line<'a>(line: &'a str) -> Option<RawSpan<'a>> {
    let mut sc = Scanner::new(line);
    sc.skip_ws();
    if sc.peek() != Some(b'{') {
        return None;
    }
    let mut run: Option<Cow<'a, str>> = None;
    let mut id: Option<Cow<'a, str>> = None;
    let mut name: Option<Cow<'a, str>> = None;
    let mut cat: Option<Cow<'a, str>> = None;
    let mut state = State::Wait;
    let mut start_ms: Option<i64> = None;
    let mut start_s: Option<i64> = None;
    let mut end_ms: Option<i64> = None;
    let mut end_s: Option<i64> = None;
    let mut follows: Vec<Cow<'a, str>> = Vec::new();

    let ok = sc.scan_object(0, |s, key| match key.as_ref() {
        "run" => match s.parse_opt_str(1) {
            Ok(v) => {
                run = v;
                true
            }
            Err(()) => false,
        },
        "id" => match s.parse_opt_str(1) {
            Ok(v) => {
                id = v;
                true
            }
            Err(()) => false,
        },
        "name" => match s.parse_opt_str(1) {
            Ok(v) => {
                name = v;
                true
            }
            Err(()) => false,
        },
        "cat" => match s.parse_opt_str(1) {
            Ok(v) => {
                cat = v;
                true
            }
            Err(()) => false,
        },
        "state" => match s.parse_opt_str(1) {
            Ok(v) => {
                state = v.as_deref().map_or(State::Wait, State::parse);
                true
            }
            Err(()) => false,
        },
        "start" => match s.parse_opt_ms(false, 1) {
            Ok(v) => {
                start_ms = v;
                true
            }
            Err(()) => false,
        },
        "start_s" => match s.parse_opt_ms(true, 1) {
            Ok(v) => {
                start_s = v;
                true
            }
            Err(()) => false,
        },
        "end" => match s.parse_opt_ms(false, 1) {
            Ok(v) => {
                end_ms = v;
                true
            }
            Err(()) => false,
        },
        "end_s" => match s.parse_opt_ms(true, 1) {
            Ok(v) => {
                end_s = v;
                true
            }
            Err(()) => false,
        },
        "follows" => {
            follows.clear();
            s.skip_ws();
            if s.peek() == Some(b'[') {
                s.scan_array(1, |arr| match arr.parse_opt_str(2) {
                    Ok(Some(item)) => {
                        follows.push(item);
                        true
                    }
                    Ok(None) => true,
                    Err(()) => false,
                })
            } else {
                s.skip_value(1)
            }
        }
        _ => s.skip_value(1),
    });

    if !ok || !sc.is_eof() {
        return parse_span_value_fallback(line);
    }
    let start = start_ms.or(start_s)?;
    let end = end_ms.or(end_s)?;
    Some(RawSpan { run, span: ParsedSpan { start, end, id, name, cat, state, follows } })
}

/// The runs of a span file, in the order each run first appears. Lines that are not spans are
/// counted in the second value, never guessed.
pub fn parse(text: &str) -> (Vec<Graph>, usize) {
    let mut run_groups: Vec<(String, Vec<ParsedSpan<'_>>)> = Vec::new();
    let mut run_index: HashMap<Cow<'_, str>, usize> = HashMap::new();
    let mut last_run_idx: Option<usize> = None;
    let mut bad = 0usize;

    for line in text.lines() {
        if line.trim().is_empty() {
            continue;
        }
        let Some(raw) = parse_span_line(line) else {
            bad = bad.saturating_add(1);
            continue;
        };
        let run_cow = raw.run.unwrap_or(Cow::Borrowed("run"));
        if let Some(idx) = last_run_idx
            && let Some(group) = run_groups.get_mut(idx)
            && group.0 == run_cow.as_ref()
        {
            group.1.push(raw.span);
            continue;
        }
        if let Some(&idx) = run_index.get(run_cow.as_ref()) {
            if let Some(group) = run_groups.get_mut(idx) {
                group.1.push(raw.span);
            }
            last_run_idx = Some(idx);
        } else {
            let idx = run_groups.len();
            let owned = run_cow.as_ref().to_string();
            run_index.insert(run_cow, idx);
            run_groups.push((owned, vec![raw.span]));
            last_run_idx = Some(idx);
        }
    }

    let graphs = run_groups
        .into_iter()
        .map(|(run, mut spans)| {
            spans.sort_by_key(|s| (s.start, s.end));
            build(run, spans)
        })
        .collect();
    (graphs, bad)
}

fn build(label: String, mut spans: Vec<ParsedSpan<'_>>) -> Graph {
    let n = spans.len();
    let mut g = Graph { label, nodes: Vec::with_capacity(n) };
    if n == 0 {
        return g;
    }

    // Assign each distinct known span id a dense integer id (0..num_ids).
    let mut id_table: HashMap<&str, usize> = HashMap::with_capacity(n);
    let mut span_id: Vec<Option<usize>> = Vec::with_capacity(n);
    for s in &spans {
        let id_num = s.id.as_deref().map(|id_str| {
            let next_id = id_table.len();
            *id_table.entry(id_str).or_insert(next_id)
        });
        span_id.push(id_num);
    }
    let num_ids = id_table.len();

    // Pre-resolve every span's known `follows` edges into flat arrays + CSR dependents in O(N + E).
    let mut follows_flat: Vec<usize> = Vec::with_capacity(n);
    let mut follows_ranges: Vec<(usize, usize)> = Vec::with_capacity(n);
    let mut dep_counts: Vec<usize> = vec![0; num_ids];
    let mut in_deg: Vec<usize> = vec![0; n];
    let mut seen_mark: Vec<usize> = vec![usize::MAX; num_ids];
    let mut total_dep_edges = 0usize;

    for (idx, s) in spans.iter().enumerate() {
        let start = follows_flat.len();
        for f in &s.follows {
            if let Some(&dep_id) = id_table.get(f.as_ref()) {
                if seen_mark.get(dep_id).copied() != Some(idx) {
                    if let Some(mark) = seen_mark.get_mut(dep_id) {
                        *mark = idx;
                    }
                    if let Some(cnt) = dep_counts.get_mut(dep_id) {
                        *cnt = cnt.saturating_add(1);
                    }
                    if let Some(deg) = in_deg.get_mut(idx) {
                        *deg = deg.saturating_add(1);
                    }
                    total_dep_edges = total_dep_edges.saturating_add(1);
                }
                follows_flat.push(dep_id);
            }
        }
        follows_ranges.push((start, follows_flat.len()));
    }
    drop(id_table);

    // Build flat CSR for dependents (dep_id -> span indices waiting on dep_id).
    let mut dep_start: Vec<usize> = vec![0; num_ids.saturating_add(1)];
    let mut acc = 0usize;
    for (id_num, &cnt) in dep_counts.iter().enumerate() {
        if let Some(slot) = dep_start.get_mut(id_num) {
            *slot = acc;
        }
        acc = acc.saturating_add(cnt);
    }
    if let Some(slot) = dep_start.get_mut(num_ids) {
        *slot = acc;
    }
    let mut dep_cursor = dep_start.clone();
    let mut dep_edges: Vec<usize> = vec![0; total_dep_edges];
    seen_mark.fill(usize::MAX);
    for (idx, &(f_start, f_end)) in follows_ranges.iter().enumerate() {
        if let Some(fl) = follows_flat.get(f_start..f_end) {
            for &dep_id in fl {
                if seen_mark.get(dep_id).copied() != Some(idx) {
                    if let Some(mark) = seen_mark.get_mut(dep_id) {
                        *mark = idx;
                    }
                    if let Some(pos) = dep_cursor.get_mut(dep_id) {
                        if let Some(edge) = dep_edges.get_mut(*pos) {
                            *edge = idx;
                        }
                        *pos = pos.saturating_add(1);
                    }
                }
            }
        }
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
            let Some(s) = spans.get_mut(idx) else { continue };
            let name = match s.name.take().or_else(|| s.id.take()) {
                Some(v) => v.into_owned(),
                None => "span".to_string(),
            };
            let cat = match s.cat.take() {
                Some(v) => v.into_owned(),
                None => name.clone(),
            };
            let deps = follows_ranges
                .get(idx)
                .and_then(|&(a, b)| follows_flat.get(a..b))
                .map(|fl| {
                    let mut v = Vec::with_capacity(fl.len());
                    for &dep_id in fl {
                        if let Some(node_i) = id_node_index.get(dep_id).copied().flatten() {
                            v.push(node_i);
                        }
                    }
                    v
                })
                .unwrap_or_default();
            let node = Node { name, cat, state: s.state, start: s.start, end: s.end, deps };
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
                    let lo = dep_start.get(id_num).copied().unwrap_or(0);
                    let hi = dep_start.get(id_num.saturating_add(1)).copied().unwrap_or(lo);
                    if let Some(deps_of_id) = dep_edges.get(lo..hi) {
                        for &dep_span in deps_of_id {
                            if let Some(deg) = in_deg.get_mut(dep_span)
                                && *deg > 0
                            {
                                *deg = deg.saturating_sub(1);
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
    for (s, is_placed) in spans.iter_mut().zip(&placed) {
        if !*is_placed {
            let name = match s.name.take() {
                Some(v) => v.into_owned(),
                None => "span".to_string(),
            };
            let cat = match s.cat.take() {
                Some(v) => v.into_owned(),
                None => name.clone(),
            };
            g.push(Node {
                name,
                cat,
                state: s.state,
                start: s.start,
                end: s.end,
                deps: Vec::new(),
            });
        }
    }
    g
}
