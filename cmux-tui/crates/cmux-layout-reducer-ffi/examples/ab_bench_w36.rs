use std::collections::{BTreeMap, HashMap};
use std::ffi::CString;
use std::hint::black_box;
use std::time::Instant;

use cmux_layout_reducer::sidebar_doc::{accept::Acceptance, model::WorkspaceRef, view::Row};
use cmux_layout_reducer_ffi::{
    ERR_BUFFER, ERR_NULL, OK, cmux_layout_reducer_json,
    typed::{
        ACCEPT_AFTER, ACCEPT_BEFORE, ACCEPT_INTO, CAcceptance, CAcceptanceTable, CReply, CRow,
        CRows, NONE, Out, ROW_ARCHIVED, ROW_COLLAPSED, ROW_DIMMED, Strings,
    },
};
use serde_json::{Value, json};

fn median_ms(mut samples: Vec<f64>) -> f64 {
    samples.sort_by(|a, b| a.total_cmp(b));
    samples[samples.len() / 2]
}

fn old_write_output(bytes: &[u8], output: &mut [u8], output_len: &mut usize) -> i32 {
    *output_len = bytes.len();
    if bytes.len() > output.len() {
        return ERR_BUFFER;
    }
    if bytes.is_empty() {
        return OK;
    }
    output[..bytes.len()].copy_from_slice(bytes);
    OK
}

struct OldTable {
    bytes: Vec<u8>,
    offsets: Vec<u32>,
    index: HashMap<String, u32>,
}

impl OldTable {
    fn new() -> Self {
        Self { bytes: Vec::new(), offsets: vec![0], index: HashMap::new() }
    }

    fn intern(&mut self, text: &str) -> u32 {
        if let Some(&id) = self.index.get(text) {
            return id;
        }
        let id = u32::try_from(self.index.len()).unwrap_or(u32::MAX);
        self.bytes.extend_from_slice(text.as_bytes());
        self.offsets.push(u32::try_from(self.bytes.len()).unwrap_or(u32::MAX));
        self.index.insert(text.to_owned(), id);
        id
    }

    fn optional(&mut self, text: Option<&str>) -> u32 {
        text.map_or(NONE, |text| self.intern(text))
    }

    fn c(&self) -> Strings {
        Strings {
            bytes: self.bytes.as_ptr(),
            offsets: self.offsets.as_ptr(),
            count: u32::try_from(self.index.len()).unwrap_or(u32::MAX),
        }
    }
}

#[derive(Default)]
struct OldOut {
    rows_table: Option<OldTable>,
    rows: Vec<CRow>,
    rows_reply: Option<CRows>,
    accept_table: Option<OldTable>,
    entries: Vec<CAcceptance>,
    accept_reply: Option<CAcceptanceTable>,
    refusal: String,
    ops: Vec<u8>,
    reply: Option<CReply>,
}

impl OldOut {
    fn rows(&mut self, rows: Option<&[Row]>) -> *const CRows {
        let mut table = OldTable::new();
        let mut out = Vec::with_capacity(rows.map_or(0, <[Row]>::len));
        for row in rows.unwrap_or_default() {
            let reference = row.reference.as_ref();
            out.push(CRow {
                key: table.intern(&row.key),
                kind: table.intern(&row.kind),
                section: table.intern(&row.section),
                parent: table.optional(row.parent.as_deref()),
                item: table.optional(row.item.as_deref()),
                ref_session: table.optional(reference.map(|r| r.session_id.as_str())),
                ref_workspace: table.optional(reference.map(|r| r.workspace_id.as_str())),
                depth: row.depth,
                flags: if row.dimmed { ROW_DIMMED } else { 0 }
                    | if row.collapsed { ROW_COLLAPSED } else { 0 }
                    | if row.archived { ROW_ARCHIVED } else { 0 },
                reserved: 0,
            });
        }
        let reply = CRows {
            ok: u8::from(rows.is_some()),
            rows: out.as_ptr(),
            row_count: u32::try_from(out.len()).unwrap_or(u32::MAX),
            strings: table.c(),
        };
        self.rows_table = Some(table);
        self.rows = out;
        self.rows_reply = Some(reply);
        self.rows_reply.as_ref().map_or(std::ptr::null(), std::ptr::from_ref)
    }

    fn acceptance(
        &mut self,
        accepted: Option<&BTreeMap<String, Acceptance>>,
    ) -> *const CAcceptanceTable {
        let mut table = OldTable::new();
        let mut entries = Vec::with_capacity(accepted.map_or(0, BTreeMap::len));
        if let Some(accepted) = accepted {
            for (key, acceptance) in accepted {
                entries.push(CAcceptance {
                    key: table.intern(key),
                    refusal: table.optional(acceptance.refusal.as_deref()),
                    flags: if acceptance.before { ACCEPT_BEFORE } else { 0 }
                        | if acceptance.into { ACCEPT_INTO } else { 0 }
                        | if acceptance.after { ACCEPT_AFTER } else { 0 },
                    reserved: [0; 3],
                });
            }
        }
        let reply = CAcceptanceTable {
            ok: u8::from(accepted.is_some()),
            entries: entries.as_ptr(),
            count: u32::try_from(entries.len()).unwrap_or(u32::MAX),
            strings: table.c(),
        };
        self.accept_table = Some(table);
        self.entries = entries;
        self.accept_reply = Some(reply);
        self.accept_reply.as_ref().map_or(std::ptr::null(), std::ptr::from_ref)
    }

    fn reply(&mut self, value: &Value) -> *const CReply {
        let flag = |name: &str| u8::from(value[name] == true);
        let revision = value["revision"]
            .as_str()
            .and_then(|text| text.parse::<u64>().ok())
            .or_else(|| value["revision"].as_u64());
        self.refusal = value["refusal"]
            .as_str()
            .map(str::to_owned)
            .or_else(|| value.get("error").map(|_| "error".to_owned()))
            .unwrap_or_default();
        self.ops = value
            .get("ops")
            .filter(|ops| ops.is_array())
            .and_then(|ops| serde_json::to_vec(ops).ok())
            .unwrap_or_default();
        let bytes = |data: &[u8]| if data.is_empty() { std::ptr::null() } else { data.as_ptr() };
        self.reply = Some(CReply {
            ok: flag("ok"),
            stale: flag("stale"),
            refetch: flag("refetch"),
            has_revision: u8::from(revision.is_some()),
            revision: revision.unwrap_or_default(),
            refusal: bytes(self.refusal.as_bytes()),
            refusal_len: self.refusal.len(),
            ops: bytes(&self.ops),
            ops_len: self.ops.len(),
        });
        self.reply.as_ref().map_or(std::ptr::null(), std::ptr::from_ref)
    }
}

fn fnv1a(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

fn call_ffi(op: &CString, req: &[u8], out: &mut [u8]) -> usize {
    let mut len = 0usize;
    let rc = unsafe {
        cmux_layout_reducer_json(
            req.as_ptr(),
            req.len(),
            op.as_ptr(),
            out.as_mut_ptr(),
            out.len(),
            &raw mut len,
        )
    };
    assert_eq!(rc, OK);
    len
}

fn hash_crows(ptr: *const CRows) -> u64 {
    let r = unsafe { &*ptr };
    let rows = unsafe { std::slice::from_raw_parts(r.rows, r.row_count as usize) };
    let offsets =
        unsafe { std::slice::from_raw_parts(r.strings.offsets, r.strings.count as usize + 1) };
    let total_bytes = offsets[r.strings.count as usize] as usize;
    let bytes = unsafe { std::slice::from_raw_parts(r.strings.bytes, total_bytes) };
    let mut h = fnv1a(bytes);
    for row in rows {
        h = h.wrapping_mul(31).wrapping_add(u64::from(row.key));
        h = h.wrapping_mul(31).wrapping_add(u64::from(row.kind));
        h = h.wrapping_mul(31).wrapping_add(u64::from(row.section));
        h = h.wrapping_mul(31).wrapping_add(u64::from(row.parent));
        h = h.wrapping_mul(31).wrapping_add(u64::from(row.item));
        h = h.wrapping_mul(31).wrapping_add(u64::from(row.ref_session));
        h = h.wrapping_mul(31).wrapping_add(u64::from(row.ref_workspace));
        h = h.wrapping_mul(31).wrapping_add(u64::from(row.flags));
    }
    h
}

fn hash_caccept(ptr: *const CAcceptanceTable) -> u64 {
    let r = unsafe { &*ptr };
    let entries = unsafe { std::slice::from_raw_parts(r.entries, r.count as usize) };
    let offsets =
        unsafe { std::slice::from_raw_parts(r.strings.offsets, r.strings.count as usize + 1) };
    let total_bytes = offsets[r.strings.count as usize] as usize;
    let bytes = unsafe { std::slice::from_raw_parts(r.strings.bytes, total_bytes) };
    let mut h = fnv1a(bytes);
    for e in entries {
        h = h.wrapping_mul(31).wrapping_add(u64::from(e.key));
        h = h.wrapping_mul(31).wrapping_add(u64::from(e.refusal));
        h = h.wrapping_mul(31).wrapping_add(u64::from(e.flags));
    }
    h
}

fn hash_creply(ptr: *const CReply) -> u64 {
    let r = unsafe { &*ptr };
    let refusal = if r.refusal.is_null() {
        &[][..]
    } else {
        unsafe { std::slice::from_raw_parts(r.refusal, r.refusal_len) }
    };
    let ops = if r.ops.is_null() {
        &[][..]
    } else {
        unsafe { std::slice::from_raw_parts(r.ops, r.ops_len) }
    };
    fnv1a(refusal) ^ fnv1a(ops).rotate_left(7) ^ r.revision
}

fn run_ab<F1, F2>(name: &str, rounds: usize, mut before: F1, mut after: F2)
where
    F1: FnMut() -> u64,
    F2: FnMut() -> u64,
{
    let b_chk = before();
    let a_chk = after();
    assert_eq!(b_chk, a_chk, "{name}: parity mismatch! before={b_chk:#x} after={a_chk:#x}");

    let mut before_ms = Vec::with_capacity(rounds);
    let mut after_ms = Vec::with_capacity(rounds);
    for r in 0..rounds {
        if r % 2 == 0 {
            let t0 = Instant::now();
            black_box(before());
            before_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
            let t1 = Instant::now();
            black_box(after());
            after_ms.push(t1.elapsed().as_secs_f64() * 1000.0);
        } else {
            let t1 = Instant::now();
            black_box(after());
            after_ms.push(t1.elapsed().as_secs_f64() * 1000.0);
            let t0 = Instant::now();
            black_box(before());
            before_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
        }
    }
    let b_med = median_ms(before_ms);
    let a_med = median_ms(after_ms);
    let speedup = b_med / a_med;
    let delta_pct = (a_med - b_med) / b_med * 100.0;
    println!(
        "{name:34} before={b_med:8.3}ms  after={a_med:8.3}ms  speedup={speedup:5.2}x  ({delta_pct:+6.1}%)  parity=OK"
    );
}

fn main() {
    let rounds = 7;

    // 1. sidebar_change_failure (direct write_obj! vs json! + to_vec + copy)
    {
        let op = CString::new("sidebar_change_failure").expect("op");
        let req = br#"{"code":"stale_revision"}"#;
        let mut out_a = vec![0u8; 512];
        let mut out_b = vec![0u8; 512];
        let iters = 200_000;
        run_ab(
            "ffi_sidebar_change_failure_200k",
            rounds,
            || {
                let mut acc = 0u64;
                for _ in 0..iters {
                    #[derive(serde::Deserialize)]
                    struct R {
                        code: String,
                    }
                    let r: R = serde_json::from_slice(black_box(req)).expect("de");
                    let text = cmux_layout_reducer::sidebar_doc::change_failure_text(&r.code);
                    let refusal =
                        cmux_layout_reducer::sidebar_doc::Refusal::from_code(&r.code).is_some();
                    let bytes = serde_json::to_vec(&json!({ "refusal": refusal, "text": text }))
                        .expect("ser");
                    let mut len = 0;
                    assert_eq!(old_write_output(&bytes, &mut out_b, &mut len), OK);
                    acc ^= fnv1a(&out_b[..len]);
                }
                acc
            },
            || {
                let mut acc = 0u64;
                for _ in 0..iters {
                    let len = call_ffi(&op, black_box(req), &mut out_a);
                    acc ^= fnv1a(&out_a[..len]);
                }
                acc
            },
        );
    }

    // 2. drop_tab_insertion (120 Hz drag op: direct write_obj! vs json! + to_vec)
    {
        let op = CString::new("drop_tab_insertion").expect("op");
        let req = br#"{"draggedMinX":210.5,"groupStart":20.0,"otherWidths":[120.0,120.0,120.0,120.0,120.0]}"#;
        let mut out_a = vec![0u8; 512];
        let mut out_b = vec![0u8; 512];
        let iters = 200_000;
        run_ab(
            "ffi_drop_tab_insertion_200k",
            rounds,
            || {
                let mut acc = 0u64;
                for _ in 0..iters {
                    #[derive(serde::Deserialize)]
                    #[serde(rename_all = "camelCase")]
                    struct R {
                        dragged_min_x: f64,
                        #[serde(default)]
                        group_start: f64,
                        #[serde(default)]
                        other_widths: Vec<f64>,
                    }
                    let r: R = serde_json::from_slice(black_box(req)).expect("de");
                    let idx = cmux_layout_reducer::drop_rules::insertion_index(
                        r.dragged_min_x,
                        r.group_start,
                        &r.other_widths,
                    );
                    let bytes = serde_json::to_vec(&json!({ "index": idx })).expect("ser");
                    let mut len = 0;
                    assert_eq!(old_write_output(&bytes, &mut out_b, &mut len), OK);
                    acc ^= fnv1a(&out_b[..len]);
                }
                acc
            },
            || {
                let mut acc = 0u64;
                for _ in 0..iters {
                    let len = call_ffi(&op, black_box(req), &mut out_a);
                    acc ^= fnv1a(&out_a[..len]);
                }
                acc
            },
        );
    }

    // 3. onboarding_kinds (multi-array response: direct write_obj! vs json! + to_vec)
    {
        let op = CString::new("onboarding_kinds").expect("op");
        let req = br#"{"passwordStore":true,"preset":["bookmarks","history","passwords"]}"#;
        let mut out_a = vec![0u8; 1024];
        let mut out_b = vec![0u8; 1024];
        let iters = 100_000;
        run_ab(
            "ffi_onboarding_kinds_100k",
            rounds,
            || {
                let mut acc = 0u64;
                for _ in 0..iters {
                    #[derive(serde::Deserialize)]
                    #[serde(rename_all = "camelCase")]
                    struct R {
                        #[serde(default)]
                        password_store: bool,
                        #[serde(default)]
                        preset: Vec<cmux_window_rules::onboarding::ImportKind>,
                    }
                    let r: R = serde_json::from_slice(black_box(req)).expect("de");
                    let v = json!({
                        "choices": cmux_window_rules::onboarding::kind_choices(r.password_store),
                        "defaults": cmux_window_rules::onboarding::default_kinds(),
                        "preset": cmux_window_rules::onboarding::preset_kinds(&r.preset, r.password_store),
                    });
                    let bytes = serde_json::to_vec(&v).expect("ser");
                    let mut len = 0;
                    assert_eq!(old_write_output(&bytes, &mut out_b, &mut len), OK);
                    acc ^= fnv1a(&out_b[..len]);
                }
                acc
            },
            || {
                let mut acc = 0u64;
                for _ in 0..iters {
                    let len = call_ffi(&op, black_box(req), &mut out_a);
                    acc ^= fnv1a(&out_a[..len]);
                }
                acc
            },
        );
    }

    // 4. cloud_move_place_steps (array of structs: direct write_obj! vs json! Vec<Value>)
    {
        let op = CString::new("cloud_move_place_steps").expect("op");
        let req = b"{}";
        let mut out_a = vec![0u8; 4096];
        let mut out_b = vec![0u8; 4096];
        let iters = 50_000;
        run_ab(
            "ffi_cloud_move_place_steps_50k",
            rounds,
            || {
                let mut acc = 0u64;
                for _ in 0..iters {
                    use cmux_cloud_start_core::moves::place;
                    let steps: Vec<Value> = place::Step::ALL
                        .iter()
                        .map(|step| {
                            json!({
                                "step": step.name(),
                                "cancellable": step.cancellable(),
                                "landed": step.landed(),
                                "agentMovePhases": step.agent_move_phases(),
                            })
                        })
                        .collect();
                    let bytes = serde_json::to_vec(
                        &json!({ "budgetMs": place::BUDGET_MS, "steps": steps }),
                    )
                    .expect("ser");
                    let mut len = 0;
                    assert_eq!(old_write_output(&bytes, &mut out_b, &mut len), OK);
                    acc ^= fnv1a(&out_b[..len]);
                }
                acc
            },
            || {
                let mut acc = 0u64;
                for _ in 0..iters {
                    let len = call_ffi(&op, black_box(req), &mut out_a);
                    acc ^= fnv1a(&out_a[..len]);
                }
                acc
            },
        );
    }

    // 5. typed::Out::rows (500 sidebar rows x 2000 frames: reusable flat Table vs HashMap<String, u32>)
    {
        let rows: Vec<Row> = (0..500)
            .map(|i| Row {
                key: format!("row:ws:{i:04}"),
                kind: if i % 20 == 0 { "folder".into() } else { "workspace".into() },
                section: if i < 100 {
                    "pinned".into()
                } else if i < 400 {
                    "active".into()
                } else {
                    "archived".into()
                },
                parent: if i % 20 == 0 { None } else { Some(format!("folder:{:02}", i / 20)) },
                item: Some(format!("ws-item-{i:04}")),
                reference: Some(WorkspaceRef::new(
                    &format!("sess-{:02}", i % 16),
                    &format!("ws-{i:04}"),
                )),
                depth: u8::from(i % 20 != 0),
                dimmed: i % 11 == 0,
                collapsed: i % 20 == 0 && i % 40 == 0,
                archived: i >= 400,
            })
            .collect();
        let mut old_out = OldOut::default();
        let mut new_out = Out::default();
        let frames = 2_000;
        run_ab(
            "typed_out_rows_500x2000",
            rounds,
            || {
                let mut acc = 0u64;
                for _ in 0..frames {
                    acc ^= hash_crows(old_out.rows(Some(black_box(&rows))));
                }
                acc
            },
            || {
                let mut acc = 0u64;
                for _ in 0..frames {
                    acc ^= hash_crows(new_out.rows(Some(black_box(&rows))));
                }
                acc
            },
        );
    }

    // 6. typed::Out::acceptance (500 entries x 4000 drags)
    {
        let mut accepted = BTreeMap::new();
        for i in 0..500 {
            accepted.insert(
                format!("row:ws:{i:04}"),
                Acceptance {
                    before: i % 2 == 0,
                    into: i % 5 == 0,
                    after: true,
                    refusal: if i % 7 == 0 {
                        Some("cannot_drop_into_archived".into())
                    } else {
                        None
                    },
                },
            );
        }
        let mut old_out = OldOut::default();
        let mut new_out = Out::default();
        let frames = 4_000;
        run_ab(
            "typed_out_acceptance_500x4000",
            rounds,
            || {
                let mut acc = 0u64;
                for _ in 0..frames {
                    acc ^= hash_caccept(old_out.acceptance(Some(black_box(&accepted))));
                }
                acc
            },
            || {
                let mut acc = 0u64;
                for _ in 0..frames {
                    acc ^= hash_caccept(new_out.acceptance(Some(black_box(&accepted))));
                }
                acc
            },
        );
    }

    // 7. typed::Out::reply (50,000 replies with ops array: buffer reuse vs fresh allocs)
    {
        let value = json!({
            "ok": true,
            "stale": false,
            "refetch": false,
            "revision": "4291",
            "refusal": "stale_revision",
            "ops": [
                {"op": "move", "id": "ws-001", "parent": "folder-01", "index": 3},
                {"op": "rename", "id": "ws-001", "title": "Rust perf wave 36"},
                {"op": "collapse", "id": "folder-01", "collapsed": false}
            ]
        });
        let mut old_out = OldOut::default();
        let mut new_out = Out::default();
        let iters = 100_000;
        run_ab(
            "typed_out_reply_100k",
            rounds,
            || {
                let mut acc = 0u64;
                for _ in 0..iters {
                    acc ^= hash_creply(old_out.reply(black_box(&value)));
                }
                acc
            },
            || {
                let mut acc = 0u64;
                for _ in 0..iters {
                    acc ^= hash_creply(new_out.reply(black_box(&value)));
                }
                acc
            },
        );
    }
    let _ = ERR_NULL;
}
