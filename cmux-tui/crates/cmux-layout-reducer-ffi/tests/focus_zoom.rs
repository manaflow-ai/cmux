//! A zoomed screen through the C topology (`cmux_focus_set_topology`): a column with
//! `reserved = 1` is not a column of the layout but the screen's panes that exist and are not
//! shown. The focus history keeps them; they are never a focus target. A topology whose columns
//! all have `reserved = 0` (what the app sends today) decodes to the same state as before. The
//! rules themselves are tested in cmux-focus-core's zoomed_panes.rs; these prove the C structs
//! carry them.

use cmux_focus_core::state::FocusState;
use cmux_focus_core::topology::{Kind, Topology};
use cmux_layout_reducer_ffi::focus::{
    CmuxFocusColumn, CmuxFocusEvent, CmuxFocusPane, CmuxFocusReply, CmuxFocusStr, CmuxFocusTab,
    CmuxFocusTopology, Focus, cmux_focus_free, cmux_focus_import_json, cmux_focus_new,
    cmux_focus_recent_panes, cmux_focus_send, cmux_focus_set_topology,
    cmux_focus_topology_features,
};
use serde_json::Value;

/// A C topology and the arrays and string bytes it points into.
#[derive(Default)]
struct Wire {
    bytes: Vec<u8>,
    panes: Vec<CmuxFocusPane>,
    tabs: Vec<CmuxFocusTab>,
    columns: Vec<CmuxFocusColumn>,
    column_panes: Vec<CmuxFocusStr>,
    siblings: Vec<CmuxFocusStr>,
    workspace: Option<CmuxFocusStr>,
    screens: u32,
}

fn kind_code(kind: Kind) -> u32 {
    match kind {
        Kind::Terminal => 0,
        Kind::Browser => 1,
        Kind::Agent => 2,
        Kind::Page => 3,
        Kind::Conversation => 4,
        Kind::Other => 5,
    }
}

impl Wire {
    fn put(&mut self, text: &str) -> CmuxFocusStr {
        let offset = self.bytes.len() as u32;
        self.bytes.extend_from_slice(text.as_bytes());
        CmuxFocusStr { offset, len: text.len() as u32 }
    }

    fn put_opt(&mut self, text: Option<&str>) -> CmuxFocusStr {
        text.map_or(CmuxFocusStr::ABSENT, |text| self.put(text))
    }

    /// `topology` as the app encodes it, every column with `reserved = 0`.
    fn of(topology: &Topology) -> Wire {
        let mut wire = Wire::default();
        wire.workspace = Some(wire.put_opt(topology.workspace.as_deref()));
        for pane in &topology.panes {
            let tab_start = wire.tabs.len() as u32;
            for tab in &pane.tabs {
                let (id, surface) = (wire.put(&tab.id), wire.put_opt(tab.surface.as_deref()));
                wire.tabs.push(CmuxFocusTab {
                    id,
                    surface,
                    kind: kind_code(tab.kind),
                    reserved: 0,
                });
            }
            let (id, selected) = (wire.put(&pane.id), wire.put_opt(pane.selected.as_deref()));
            let tab_count = wire.tabs.len() as u32 - tab_start;
            wire.panes.push(CmuxFocusPane { id, selected, tab_start, tab_count });
        }
        for (screen, columns) in topology.screens.iter().enumerate() {
            for column in columns {
                let panes: Vec<&str> = column.panes.iter().map(String::as_str).collect();
                let siblings: Vec<Option<&str>> = column
                    .panes
                    .iter()
                    .map(|p| column.siblings.get(p).map(String::as_str))
                    .collect();
                wire.column(&column.id, screen as u32, &panes, &siblings, 0);
            }
        }
        wire.screens = topology.screens.len() as u32;
        wire
    }

    fn column(
        &mut self,
        id: &str,
        screen: u32,
        panes: &[&str],
        siblings: &[Option<&str>],
        flag: u32,
    ) {
        let pane_start = self.column_panes.len() as u32;
        for (pane, sibling) in panes.iter().zip(siblings) {
            let (pane, sibling) = (self.put(pane), self.put(sibling.unwrap_or("")));
            self.column_panes.push(pane);
            self.siblings.push(sibling);
        }
        let id = self.put(id);
        let pane_count = panes.len() as u32;
        self.columns.push(CmuxFocusColumn { id, screen, pane_start, pane_count, reserved: flag });
    }

    /// Adds a column flagged `reserved` (1: screen `screen`'s hidden panes).
    fn flagged(mut self, id: &str, screen: u32, panes: &[&str], reserved: u32) -> Wire {
        self.column(id, screen, panes, &vec![None; panes.len()], reserved);
        self
    }

    fn send_to(&self, focus: *mut Focus) -> &CmuxFocusReply {
        let topology = CmuxFocusTopology {
            workspace: self.workspace.unwrap_or(CmuxFocusStr::ABSENT),
            panes: self.panes.as_ptr(),
            tabs: self.tabs.as_ptr(),
            columns: self.columns.as_ptr(),
            column_panes: self.column_panes.as_ptr(),
            pane_count: self.panes.len() as u32,
            tab_count: self.tabs.len() as u32,
            column_count: self.columns.len() as u32,
            column_pane_count: self.column_panes.len() as u32,
            screen_count: self.screens,
            reserved: 0,
            column_siblings: self.siblings.as_ptr(),
        };
        unsafe {
            &*cmux_focus_set_topology(focus, &topology, self.bytes.as_ptr(), self.bytes.len())
        }
    }
}

fn pane(id: &str) -> Value {
    serde_json::json!({"id": id, "tabs": [{"id": format!("{id}-t"), "kind": "terminal"}], "selected": format!("{id}-t")})
}

/// Panes `shown`, one column each, of workspace `w`.
fn shown(panes: &[&str]) -> Topology {
    shown_in("w", panes)
}

/// Panes `shown`, one column each, of `workspace`.
fn shown_in(workspace: &str, panes: &[&str]) -> Topology {
    let columns: Vec<Value> = panes
        .iter()
        .map(|id| serde_json::json!({"id": format!("col-{id}"), "panes": [id]}))
        .collect();
    let listed: Vec<Value> = panes.iter().map(|id| pane(id)).collect();
    serde_json::from_value(
        serde_json::json!({"workspace": workspace, "panes": listed, "screens": [columns]}),
    )
    .unwrap()
}

/// `zoomed` shown alone; `hidden` sent as its screen's flagged column, whose id is the screen's
/// first real column's id with `#hidden` (no real column shares it).
fn zoomed(zoomed: &str, hidden: &[&str]) -> Wire {
    Wire::of(&shown(&[zoomed])).flagged(&format!("col-{zoomed}#hidden"), 0, hidden, 1)
}

/// Workspace `w` with two screens, one column per pane: `first` and `second`. With `zoom`
/// (screen, pane), that screen shows only that pane, and its other panes go in its flagged
/// column, as the app encodes a zoom.
fn two_screens(first: &[&str], second: &[&str], zoom: Option<(u32, &str)>) -> Wire {
    let all = [first, second];
    let shown_on = |screen: usize| -> Vec<&str> {
        match zoom {
            Some((zoomed, pane)) if zoomed as usize == screen => vec![pane],
            _ => all[screen].to_vec(),
        }
    };
    let screens: Vec<Value> = (0..2)
        .map(|screen| {
            let columns = shown_on(screen)
                .iter()
                .map(|id| serde_json::json!({"id": format!("col-{id}"), "panes": [id]}))
                .collect();
            Value::Array(columns)
        })
        .collect();
    let listed: Vec<Value> = (0..2).flat_map(shown_on).map(pane).collect();
    let topology: Topology = serde_json::from_value(
        serde_json::json!({"workspace": "w", "panes": listed, "screens": screens}),
    )
    .unwrap();
    let wire = Wire::of(&topology);
    match zoom {
        Some((screen, zoomed)) => {
            let hidden: Vec<&str> =
                all[screen as usize].iter().copied().filter(|p| *p != zoomed).collect();
            wire.flagged(&format!("col-{zoomed}#hidden"), screen, &hidden, 1)
        }
        None => wire,
    }
}

struct Handle(*mut Focus);

impl Drop for Handle {
    fn drop(&mut self) {
        unsafe { cmux_focus_free(self.0) }
    }
}

impl Handle {
    fn new() -> Handle {
        Handle(cmux_focus_new())
    }

    fn state(&self) -> &FocusState {
        unsafe { &*self.0 }.state()
    }

    fn focused(&self) -> Option<&str> {
        self.state().pane.as_deref()
    }

    /// `kind` 0 FocusPane (keyboard), 1 SelectTab (CLI) of `pane`'s one tab.
    fn event(&self, kind: u8, pane: &str) -> &CmuxFocusReply {
        let mut bytes = pane.as_bytes().to_vec();
        let a = CmuxFocusStr { offset: 0, len: pane.len() as u32 };
        bytes.extend_from_slice(format!("{pane}-t").as_bytes());
        let b = CmuxFocusStr { offset: pane.len() as u32, len: pane.len() as u32 + 2 };
        let event = CmuxFocusEvent {
            kind,
            source: if kind == 0 { 1 } else { 2 },
            target: 0,
            target_keyboard: 0,
            value: 0,
            reserved: [0; 3],
            list_count: 0,
            reserved2: 0,
            generation: 0,
            a,
            b: if kind == 0 { CmuxFocusStr::ABSENT } else { b },
            c: CmuxFocusStr::ABSENT,
            list: std::ptr::null(),
        };
        unsafe { &*cmux_focus_send(self.0, &event, bytes.as_ptr(), bytes.len()) }
    }

    /// `cmux_focus_recent_panes`: the shown workspace's list, or `workspace`'s.
    fn recent(&self, workspace: Option<&str>) -> Vec<String> {
        let name = workspace.unwrap_or("");
        let list = unsafe {
            &*cmux_focus_recent_panes(
                self.0,
                name.as_ptr(),
                name.len(),
                u8::from(workspace.is_some()),
            )
        };
        let items = unsafe { std::slice::from_raw_parts(list.items, list.count as usize) };
        let bytes = unsafe { std::slice::from_raw_parts(list.bytes, list.bytes_len as usize) };
        let text = |s: &CmuxFocusStr| {
            let range = s.offset as usize..(s.offset + s.len) as usize;
            String::from_utf8(bytes[range].to_vec()).unwrap()
        };
        items.iter().map(text).collect()
    }

    fn walked(walk: &[&str]) -> Handle {
        let handle = Handle::new();
        Wire::of(&shown(&["a", "b", "c", "d"])).send_to(handle.0);
        for pane in walk {
            handle.event(0, pane);
        }
        handle
    }
}

const WALK: [&str; 7] = ["c", "b", "a", "b", "c", "d", "c"];

/// V3 and b1 through the C topology: the walk, C zoomed, then the close of C goes to D.
#[test]
fn a_zoomed_pane_closes_to_the_pane_used_last() {
    let handle = Handle::walked(&WALK);
    assert_eq!(zoomed("c", &["a", "b", "d"]).send_to(handle.0).ok, 1);
    assert_eq!(handle.focused(), Some("c"));
    assert_eq!(
        handle.state().full_history(),
        ["c", "d", "b", "a"],
        "the zoom dropped hidden panes"
    );
    Wire::of(&shown(&["a", "b", "d"])).send_to(handle.0);
    assert_eq!(handle.focused(), Some("d"));
}

/// What the app reads (`cmux_focus_recent_panes`, the shown workspace and by its name): during a
/// zoom no hidden pane; after the unzoom the order the keys made, which the history kept.
#[test]
fn the_recent_list_names_no_hidden_pane_and_gets_its_order_back() {
    let handle = Handle::walked(&WALK);
    zoomed("c", &["a", "b", "d"]).send_to(handle.0);
    assert_eq!(handle.recent(None), ["c"], "the app's list names a hidden pane");
    assert_eq!(handle.recent(Some("w")), ["c"], "the list by name names a hidden pane");
    Wire::of(&shown(&["a", "b", "c", "d"])).send_to(handle.0);
    assert_eq!(handle.recent(None), ["c", "d", "b", "a"], "the unzoom lost the order");
}

/// b2: zoom, unzoom, close.
#[test]
fn a_pane_closes_to_the_pane_used_last_after_a_zoom_and_an_unzoom() {
    let handle = Handle::walked(&WALK);
    zoomed("c", &["a", "b", "d"]).send_to(handle.0);
    Wire::of(&shown(&["a", "b", "c", "d"])).send_to(handle.0);
    Wire::of(&shown(&["a", "b", "d"])).send_to(handle.0);
    assert_eq!(handle.focused(), Some("d"));
}

/// b3: a hidden pane closes during the zoom: it leaves the history; the zoomed pane keeps the focus.
#[test]
fn a_hidden_pane_that_closes_leaves_the_history() {
    let handle = Handle::walked(&["a", "c", "b"]);
    zoomed("b", &["a", "c", "d"]).send_to(handle.0);
    zoomed("b", &["a", "d"]).send_to(handle.0);
    assert_eq!(handle.focused(), Some("b"));
    assert_eq!(handle.state().full_history(), ["b", "a"]);
}

/// Two screens: S1 holds A B C D, S2 holds X. The keys visit A B D X C, C is zoomed, then Cmd-W
/// closes C. The successor is on C's own screen while it has a pane left (close-focus.md, Zoom):
/// D, the pane of S1 used last, not X.
#[test]
fn a_zoomed_pane_closes_to_a_pane_of_its_own_screen() {
    let handle = Handle::new();
    two_screens(&["a", "b", "c", "d"], &["x"], None).send_to(handle.0);
    for pane in ["a", "b", "d", "x", "c"] {
        handle.event(0, pane);
    }
    assert_eq!(two_screens(&["a", "b", "c", "d"], &["x"], Some((0, "c"))).send_to(handle.0).ok, 1);
    assert_eq!(handle.focused(), Some("c"));
    assert_eq!(handle.state().full_history(), ["c", "x", "d", "b", "a"]);
    two_screens(&["a", "b", "d"], &["x"], None).send_to(handle.0);
    assert_eq!(handle.focused(), Some("d"), "the close left the zoomed pane's screen");
}

/// The zoom moves from C to D with no unzoom between: the focus goes to D, on the same screen,
/// and the close of D (the screen unzoomed) goes to C, the pane of that screen used last.
#[test]
fn a_zoom_that_moves_to_another_pane_keeps_the_focus_on_its_screen() {
    let handle = Handle::new();
    two_screens(&["a", "b", "c", "d"], &["x"], None).send_to(handle.0);
    for pane in ["a", "b", "d", "x", "c"] {
        handle.event(0, pane);
    }
    two_screens(&["a", "b", "c", "d"], &["x"], Some((0, "c"))).send_to(handle.0);
    two_screens(&["a", "b", "c", "d"], &["x"], Some((0, "d"))).send_to(handle.0);
    assert_eq!(handle.focused(), Some("d"), "the moved zoom left its screen");
    two_screens(&["a", "b", "c"], &["x"], None).send_to(handle.0);
    assert_eq!(handle.focused(), Some("c"), "the close left the zoomed pane's screen");
}

/// The same hidden panes in another order are the same topology: the reply says nothing changed.
#[test]
fn the_same_hidden_panes_in_another_order_change_nothing() {
    let handle = Handle::walked(&WALK);
    zoomed("c", &["a", "b", "d"]).send_to(handle.0);
    let reordered = zoomed("c", &["d", "a", "b"]);
    let reply = reordered.send_to(handle.0);
    assert_eq!((reply.ok, reply.changed), (1, 0), "another order of the hidden panes is a change");
}

/// The window leaves workspace W while W is zoomed: W's list by name names no pane its last
/// topology hid. Back on W after the unzoom, the list has its old order again.
#[test]
fn a_workspace_left_zoomed_lists_no_hidden_pane_by_name() {
    let handle = Handle::walked(&WALK);
    zoomed("c", &["a", "b", "d"]).send_to(handle.0);
    Wire::of(&shown_in("v", &["p", "q"])).send_to(handle.0);
    assert_eq!(handle.recent(Some("w")), ["c"], "the list by name names a hidden pane");
    Wire::of(&shown(&["a", "b", "c", "d"])).send_to(handle.0);
    assert_eq!(handle.recent(Some("w")), ["c", "d", "b", "a"], "the unzoom lost the order");
}

/// A hidden pane is no focus target: FocusPane is ignored, SelectTab is remembered only.
#[test]
fn a_hidden_pane_is_not_a_focus_target() {
    let handle = Handle::walked(&["d", "b"]);
    zoomed("b", &["a", "c", "d"]).send_to(handle.0);
    handle.event(0, "d");
    assert_eq!(handle.focused(), Some("b"), "a focus request reached a hidden pane");
    let reply = handle.event(1, "d");
    assert_eq!(handle.focused(), Some("b"), "a tab selection moved the focus to a hidden pane");
    assert_eq!(reply.effect_count, 1, "only the remembered selection");
}

/// A floating pane (listed, in no column) is a focus target as before.
#[test]
fn a_floating_pane_is_still_a_focus_target() {
    let handle = Handle::new();
    let floating: Topology = serde_json::from_value(serde_json::json!({"workspace": "w",
        "panes": [pane("a"), pane("f")], "screens": [[{"id": "col-a", "panes": ["a"]}]]}))
    .unwrap();
    Wire::of(&floating).send_to(handle.0);
    handle.event(0, "f");
    assert_eq!(handle.focused(), Some("f"));
}

/// The library announces the hidden columns: bit 0 of `cmux_focus_topology_features`, which the
/// app reads before it sends a flagged column.
#[test]
fn the_library_announces_hidden_columns() {
    assert_eq!(cmux_focus_topology_features() & 1, 1, "bit 0, CMUX_FOCUS_TOPOLOGY_HIDDEN_COLUMNS");
}

/// The decode refuses a `reserved` other than 0 or 1, a hidden pane that is also listed or
/// in a column (listed or not), and a pane hidden two times.
#[test]
fn a_flagged_column_that_breaks_the_encoding_is_refused() {
    let cases = [
        ("reserved 2", zoomed("c", &[]).flagged("x", 0, &["a"], 2)),
        ("hidden and listed", zoomed("c", &["c"])),
        ("hidden two times", zoomed("c", &["a"]).flagged("again", 0, &["a"], 1)),
        ("hidden on no screen", Wire::of(&shown(&["c"])).flagged("screen", 4, &["a"], 1)),
        ("hidden and in a column, not listed", {
            let mut wire = Wire::of(&shown(&["c"]));
            wire.column("col-a", 0, &["a"], &[None], 0);
            wire.flagged("col-c#hidden", 0, &["a"], 1)
        }),
    ];
    for (case, wire) in cases {
        let handle = Handle::walked(&["a"]);
        assert_eq!(wire.send_to(handle.0).ok, 0, "{case}");
        assert_eq!(handle.focused(), Some("a"), "{case}: the state changed");
    }
    // The control: the same column without the flagged one decodes.
    let mut wire = Wire::of(&shown(&["c"]));
    wire.column("col-a", 0, &["a"], &[None], 0);
    let handle = Handle::walked(&["a"]);
    assert_eq!(wire.send_to(handle.0).ok, 1, "a column pane that is not listed");
}

/// The recorded focus corpus (tests/focus/corpus.json), every topology sent through the C topology
/// with every column at `reserved = 0` (what the app sends today) and every other event sent as
/// it is: each step's state is the one the corpus recorded (compared as focus_rules.rs's replay
/// does), and the same as the JSON topology's path gives.
#[test]
fn reserved_zero_everywhere_gives_the_recorded_states() {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/focus/corpus.json");
    let corpus: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    // The recorder wrote sets (browser focus mode) in hash order.
    let normalize = |mut state: Value| {
        if let Some(Value::Array(tabs)) = state.get_mut("browserFocusMode") {
            tabs.sort_by(|a, b| a.as_str().cmp(&b.as_str()));
        }
        state
    };
    let mut checked = 0;
    for sequence in corpus["sequences"].as_array().unwrap() {
        let seed = &sequence["seed"];
        let mut expected = sequence["initial"].as_object().unwrap().clone();
        let initial = serde_json::to_vec(&sequence["initial"]).unwrap();
        let (c_path, rust_path) = (Handle::new(), Handle::new());
        for handle in [&c_path, &rust_path] {
            assert_eq!(
                unsafe { cmux_focus_import_json(handle.0, initial.as_ptr(), initial.len()) },
                0
            );
        }
        for (index, step) in sequence["steps"].as_array().unwrap().iter().enumerate() {
            let event = &step["event"];
            match event.get("topology") {
                Some(topology) => {
                    let topology: Topology =
                        serde_json::from_value(topology["_0"].clone()).unwrap();
                    assert_eq!(Wire::of(&topology).send_to(c_path.0).ok, 1);
                    unsafe { &mut *rust_path.0 }.set_topology(topology);
                    checked += 1;
                }
                None => {
                    let decoded = serde_json::from_value(event.clone()).unwrap();
                    for handle in [&c_path, &rust_path] {
                        unsafe { &mut *handle.0 }.send(&decoded);
                    }
                }
            }
            for (key, value) in step["state"].as_object().unwrap() {
                match value {
                    Value::Null => {
                        expected.remove(key);
                    }
                    Value::String(marker) if marker == "=event" => {
                        expected.insert(key.clone(), event["topology"]["_0"].clone());
                    }
                    _ => {
                        expected.insert(key.clone(), value.clone());
                    }
                }
            }
            let got = c_path.state().export();
            assert_eq!(
                normalize(got.clone()),
                normalize(Value::Object(expected.clone())),
                "seed {seed} step {index}: the C path's state after {event}"
            );
            assert_eq!(got, rust_path.state().export(), "seed {seed} step {index}: C and JSON");
        }
    }
    assert!(checked >= 300, "only {checked} topologies");
}
