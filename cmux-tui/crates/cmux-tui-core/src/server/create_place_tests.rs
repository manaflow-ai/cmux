//! `workspace-create-place-v1`: a create that carries the row its window shows
//! is placed once, where it rests.
//!
//! The daemon placed a new workspace by its own active workspace, which
//! follows the last create or focus of any client, and the app then moved the
//! row to where the pressed row asks (user, 2026-12-09: a new workspace belongs
//! right after the focused row, not blindly at the top of its group). Three
//! things came of the two writes:
//! 1. a create from a group other than the last create's was written into the
//!    last create's group, then moved;
//! 2. a create from a loose row after a create in a group stayed in that group:
//!    the app sent no move for a place it took for the daemon's own;
//! 3. After Current was two writes every time.
//!
//! Each test sends the create the app sends, with `place`, and reads the
//! sidebar document: one revision, and the row where the app's own rule puts it
//! (`NewWorkspaceDefaultSlot`), so no second write is owed. This daemon's
//! active workspace and its own setting say something else in each.

use std::cell::{Cell, RefCell};

use cmux_layout_reducer::sidebar_doc::{Doc, Item, WorkspaceRef, machine_section_id};

use super::super::*;
use crate::server::remote_relay::MuxRemoteRelayTestExt;
use crate::user_settings::NewWorkspacePlacement;

/// A workspace of the fixture, or one a test made.
struct Row {
    name: String,
    id: String,
    key: String,
}

/// Home, the groups One (`m1`, `m2`) and Two (`n1`, `n2`), and the loose rows
/// `a` and `b`.
struct Rows {
    mux: Arc<Mux>,
    rows: RefCell<Vec<Row>>,
    /// Each group's name and document item.
    groups: Vec<(String, String)>,
    made: Cell<u8>,
}

/// Where a list takes a new row.
#[derive(Clone, Copy)]
enum At<'a> {
    First,
    After(&'a str),
    /// After the last row that is no group: the old order's end, before
    /// trailing groups.
    Last,
}

/// `list` with the row `name` at `at`.
fn with(list: &[String], at: At<'_>, name: &str) -> Vec<String> {
    let mut list = list.to_vec();
    let index = match at {
        At::First => 0,
        At::After(row) => list.iter().position(|listed| listed == row).expect("the row") + 1,
        At::Last => list
            .iter()
            .rposition(|listed| !["One", "Two"].contains(&listed.as_str()))
            .map_or(list.len(), |last| last + 1),
    };
    list.insert(index, name.to_string());
    list
}

/// What a create carries: the row its window shows and the person's setting.
fn place(current: Option<&str>, placement: &str) -> Value {
    json!({"current": current, "placement": placement})
}

/// A setting of this daemon's own that is not `placement`.
fn other_than(placement: &str) -> NewWorkspacePlacement {
    match placement {
        "bottom" => NewWorkspacePlacement::Top,
        _ => NewWorkspacePlacement::Bottom,
    }
}

fn run(mux: &Arc<Mux>, request: Value) -> anyhow::Result<Value> {
    let command: Command = serde_json::from_value(request)?;
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new(QueuedSink { outbound, control: None });
    handle_command(mux, mux.local_test_client(0), command, &writer)
}

/// One committed `cmux.protocol/2` mutation; its value.
fn resource(mux: &Arc<Mux>, operation: &str, mut params: Value, key: &str) -> Value {
    params["machine"] = json!("current");
    params["session"] = json!("current");
    let envelope = json!({
        "protocol": "cmux.protocol/2",
        "type": "request",
        "id": format!("{operation}-test"),
        "operation": operation,
        "params": params,
        "idempotency_key": key,
    });
    let response = crate::resource_router::handle_resource_message(mux, &envelope.to_string())
        .unwrap_or_else(|error| panic!("{operation} failed: {error:?}"));
    assert_eq!(response["ok"], true, "{operation} failed: {response}");
    response["result"]["value"].clone()
}

fn document<T>(mux: &Arc<Mux>, read: impl FnOnce(&Doc, &str) -> T) -> T {
    mux.read_registry_state(|connection| {
        let local = crate::state::values::local_registry_id(connection)?;
        crate::state::sidebar_doc_store::with_doc(connection, |doc| Ok(read(doc, &local)))
    })
    .unwrap()
}

impl Rows {
    fn new(session: &str) -> Self {
        let mux = Mux::new_for_test(session, crate::SurfaceOptions::default());
        let home = mux.state_ensure_home().unwrap().workspace_id;
        let home = Row { name: "home".into(), id: home, key: String::new() };
        let mut rows =
            Rows { mux, rows: RefCell::new(vec![home]), groups: Vec::new(), made: Cell::new(0) };
        // In the order made, so the fixture reads top to bottom.
        let bottom = NewWorkspacePlacement::Bottom.set_for_test();
        for name in ["a", "b", "m1", "m2", "n1", "n2"] {
            rows.create(name, None).unwrap();
        }
        drop(bottom);
        for (group, members) in [("One", ["m1", "m2"]), ("Two", ["n1", "n2"])] {
            let made = resource(&rows.mux, "workspace_group.create", json!({"name": group}), group);
            let id = made["id"].as_str().expect("the group's id").to_string();
            for member in members {
                let placed = json!({"workspace": rows.id(member), "group": id});
                resource(&rows.mux, "workspace.place", placed, &format!("{member}-in-{group}"));
            }
            let item = rows.item_of(members[0], |item| item.parent.clone());
            rows.groups.push((group.to_string(), item.expect("the member is in its group")));
        }
        rows
    }

    /// A key no workspace of this fixture has yet.
    fn next_key(&self) -> String {
        self.made.set(self.made.get() + 1);
        format!("018f6e21-7b70-7e70-8000-0000000000{:02x}", self.made.get())
    }

    /// Lists the live workspace `key` under `name`.
    fn adopt(&self, name: &str, key: &str) {
        let id = self
            .mux
            .read_registry_state(|connection| {
                crate::state::values::workspace_public_id_for_key(connection, key)
            })
            .unwrap()
            .expect("the new workspace is live");
        self.rows.borrow_mut().push(Row { name: name.into(), id, key: key.into() });
    }

    /// The raw `create-workspace` of the app, with `place` when it carries one.
    fn create(&self, name: &str, place: Option<Value>) -> anyhow::Result<()> {
        let key = self.next_key();
        let mut request = json!({"cmd": "create-workspace", "key": key, "name": name});
        if let Some(place) = place {
            request["place"] = place;
        }
        run(&self.mux, request)?;
        self.adopt(name, &key);
        Ok(())
    }

    /// Makes `name` by a create that carries `place`; the sidebar writes it
    /// took, as revisions of the document.
    fn carried(&self, name: &str, place: Value) -> u64 {
        let before = self.revision();
        self.create(name, Some(place))
            .unwrap_or_else(|error| panic!("the create of {name} was refused: {error:#}"));
        self.revision() - before
    }

    fn revision(&self) -> u64 {
        document(&self.mux, |doc, _| doc.revision)
    }

    fn id(&self, name: &str) -> String {
        self.rows.borrow().iter().find(|row| row.name == name).expect("a row's name").id.clone()
    }

    fn key(&self, name: &str) -> String {
        self.rows.borrow().iter().find(|row| row.name == name).expect("a row's name").key.clone()
    }

    /// The document item of group `name`.
    fn group(&self, name: &str) -> String {
        self.groups.iter().find(|(group, _)| group == name).expect("a group's name").1.clone()
    }

    /// `read` of the document item of workspace `name`.
    fn item_of<T>(&self, name: &str, read: impl FnOnce(&Item) -> T) -> T {
        let id = self.id(name);
        document(&self.mux, |doc, local| {
            read(
                doc.workspace_item(&WorkspaceRef::new(local, &id))
                    .expect("the workspace has a sidebar item"),
            )
        })
    }

    /// The rows of group `group` (none: this machine's top level) in document
    /// order, each by its name.
    fn list(&self, group: Option<&str>) -> Vec<String> {
        let parent = group.map(|name| self.group(name));
        let listed: Vec<(Option<String>, String)> = document(&self.mux, |doc, local| {
            let section = machine_section_id(local);
            doc.list(&section, parent.as_deref())
                .map(|item| {
                    (item.body.workspace().map(|r| r.workspace_id.clone()), item.id.clone())
                })
                .collect()
        });
        let rows = self.rows.borrow();
        listed
            .into_iter()
            .map(|(workspace, item)| match workspace {
                Some(id) => {
                    rows.iter().find(|row| row.id == id).map_or(id.clone(), |row| row.name.clone())
                }
                None => self
                    .groups
                    .iter()
                    .find(|(_, group)| *group == item)
                    .map_or(item.clone(), |(name, _)| name.clone()),
            })
            .collect()
    }

    /// The top level and each group's rows.
    fn lists(&self) -> [Vec<String>; 3] {
        [self.list(None), self.list(Some("One")), self.list(Some("Two"))]
    }

    /// Makes `name` this daemon's active workspace, as a click in any client
    /// or the last create does.
    fn focus(&self, name: &str) {
        let key = format!("focus-{name}-{}", self.next_key());
        resource(&self.mux, "workspace.focus", json!({"workspace": self.id(name)}), &key);
    }

    /// One `sidebar.apply` op (`pin`, `archive`) on `items`.
    fn sidebar(&self, op: &str, items: &[String]) {
        let ops = json!({"ops": [{"op": op, "items": items}]});
        resource(&self.mux, "sidebar.apply", ops, &format!("{op}-{}", self.next_key()));
    }

    /// Moves group `name` to the head of the top level: right below Home, or
    /// (`first`) above it, the list's first item.
    fn lead(&self, name: &str, first: bool) {
        let (home, section) = self.item_of("home", |item| (item.id.clone(), item.section.clone()));
        let mut to = json!({"section": section});
        if first {
            to["index"] = json!(0);
        } else {
            to["after"] = json!(home);
        }
        let ops = json!({"ops": [{"op": "move", "items": [self.group(name)], "to": to}]});
        resource(&self.mux, "sidebar.apply", ops, &format!("lead-{}", self.next_key()));
    }

    /// Moves group `name` right below the top-level row `row`.
    fn put_after(&self, name: &str, row: &str) {
        let (after, section) = self.item_of(row, |item| (item.id.clone(), item.section.clone()));
        let to = json!({"section": section, "after": after});
        let ops = json!({"ops": [{"op": "move", "items": [self.group(name)], "to": to}]});
        resource(&self.mux, "sidebar.apply", ops, &format!("put-{}", self.next_key()));
    }
}

#[test]
fn the_daemon_says_it_places_a_create_by_the_carried_row() {
    assert!(advertised_capabilities(false).contains(&"workspace-create-place-v1"));
}

/// (1) A create from a group other than the last create's is one write, in
/// its own group. It was written first into the group of the create before
/// it, where this daemon's active workspace is, and then moved.
#[test]
fn a_create_from_another_group_than_the_last_creates_is_one_write_in_its_own_group() {
    let rows = Rows::new("create-place-other-group");
    let _own = NewWorkspacePlacement::Top.set_for_test();
    let [_, one, two] = rows.lists();
    rows.focus("m1");
    assert_eq!(rows.carried("x1", place(Some(&rows.id("m1")), "top")), 1);
    assert_eq!(rows.list(Some("One")), with(&one, At::First, "x1"));
    // The window now shows a row of Two; the last create was in One.
    let writes = rows.carried("x2", place(Some(&rows.id("n1")), "top"));
    println!("CREATE-PLACE other-group writes={writes} {:?}", rows.lists());
    assert_eq!(
        rows.list(Some("Two")),
        with(&two, At::First, "x2"),
        "a create from a row of Two was not written into Two"
    );
    assert_eq!(
        rows.list(Some("One")),
        with(&one, At::First, "x1"),
        "it was written into the group of the create before it"
    );
    assert_eq!(writes, 1, "sidebar writes of the create");
}

/// Two windows, one in each group: each window's new workspaces stay in its
/// own group, one write each, however the windows take turns.
#[test]
fn two_windows_in_two_groups_each_create_into_their_own_group() {
    let rows = Rows::new("create-place-two-windows");
    let _own = NewWorkspacePlacement::Top.set_for_test();
    let [_, one, two] = rows.lists();
    // By key, as the app names a workspace.
    let (first, second) = (rows.key("m1"), rows.key("n1"));
    for (name, shown) in [("x1", &first), ("x2", &second), ("x3", &first), ("x4", &second)] {
        assert_eq!(rows.carried(name, place(Some(shown), "top")), 1, "{name}: sidebar writes");
    }
    println!("CREATE-PLACE two-windows {:?}", rows.lists());
    assert_eq!(rows.list(Some("One")), with(&with(&one, At::First, "x1"), At::First, "x3"));
    assert_eq!(rows.list(Some("Two")), with(&with(&two, At::First, "x2"), At::First, "x4"));
}

/// (2) A create from a loose row after a create in a group rests at the top
/// level, by the setting. It stayed in that group.
#[test]
fn a_create_from_a_loose_row_after_a_create_in_a_group_rests_at_the_top_level() {
    let cases =
        [("top", At::After("home")), ("after_current", At::After("a")), ("bottom", At::Last)];
    for (placement, at) in cases {
        let rows = Rows::new(&format!("create-place-loose-{placement}"));
        let _own = NewWorkspacePlacement::Top.set_for_test();
        rows.focus("m1");
        rows.carried("x1", place(Some(&rows.id("m1")), "top"));
        let [top, one, _] = rows.lists();
        let writes = rows.carried("x2", place(Some(&rows.id("a")), placement));
        println!("CREATE-PLACE loose-after-group {placement} writes={writes} {:?}", rows.lists());
        assert_eq!(rows.list(None), with(&top, at, "x2"), "{placement}: the top level");
        assert_eq!(
            rows.list(Some("One")),
            one,
            "{placement}: it went into the last create's group"
        );
        assert_eq!(writes, 1, "{placement}: sidebar writes of the create");
    }
}

/// (2) in the arrangement it was seen in, in a build without this rule: a
/// group leads the list (right below Home, or as the list's first item), the
/// window shows the loose row right under it, and this daemon's active
/// workspace is a member of that group. A create that carries the loose row
/// stays out of the group, at the setting's place of the top level: under
/// `top` above the group's header.
///
/// The create that carries nothing is the control and no rule: it reads what
/// this daemon does today for a caller that sends no place (it places by its
/// own active workspace, so first in the group), which is what was seen.
#[test]
fn a_create_from_a_loose_row_under_a_leading_group_stays_out_of_that_group() {
    for (first, head) in [(false, At::After("home")), (true, At::First)] {
        for (placement, at) in
            [("top", head), ("after_current", At::After("a")), ("bottom", At::Last)]
        {
            let what =
                format!("{placement}, the group {}", if first { "first" } else { "below Home" });
            let rows = Rows::new(&format!("create-place-leading-group-{placement}-{first}"));
            let _own = NewWorkspacePlacement::Top.set_for_test();
            rows.lead("One", first);
            // Two out from between One and the loose row: below `a`.
            rows.put_after("Two", "a");
            let led = rows.list(None);
            let group = led.iter().position(|row| row == "One").expect("the group");
            assert_eq!(group, usize::from(!first), "{what}: the group does not lead the list");
            assert_eq!(led[group + 1 + usize::from(first)], "a", "{what}: the loose row under it");
            // The last create: in One, which now holds this daemon's active workspace.
            rows.focus("m1");
            rows.carried("y", place(Some(&rows.id("m1")), "top"));
            let one = rows.list(Some("One"));
            // The control, no rule: today's place for a caller that sends no place.
            rows.create("u", None).unwrap();
            let one = with(&one, At::First, "u");
            assert_eq!(
                rows.list(Some("One")),
                one,
                "{what}: the control: what the daemon does today for a caller that sends no place"
            );
            let top = rows.list(None);
            let writes = rows.carried("x", place(Some(&rows.id("a")), placement));
            println!("CREATE-PLACE leading-group {what} writes={writes} {:?}", rows.lists());
            assert_eq!(rows.list(Some("One")), one, "{what}: it went into the group above the row");
            assert_eq!(rows.list(None), with(&top, at, "x"), "{what}: the top level");
            assert_eq!(writes, 1, "{what}: sidebar writes of the create");
        }
    }
}

/// (3) After Current is one write: right after the row the window shows, in
/// that row's group.
#[test]
fn after_current_is_one_write_right_after_the_carried_row() {
    let rows = Rows::new("create-place-after-current");
    let _own = NewWorkspacePlacement::Top.set_for_test();
    rows.focus("n1");
    let [_, one, two] = rows.lists();
    let shown = one[0].clone();
    let writes = rows.carried("x", place(Some(&rows.id(&shown)), "after_current"));
    println!("CREATE-PLACE after-current writes={writes} {:?}", rows.lists());
    let after_x = with(&one, At::After(&shown), "x");
    assert_eq!(rows.list(Some("One")), after_x, "not right after the row the window shows");
    assert_eq!(writes, 1, "sidebar writes of the create");
    // The window shows the new row; the next one goes right after it.
    assert_eq!(rows.carried("y", place(Some(&rows.id("x")), "after_current")), 1);
    assert_eq!(rows.list(Some("One")), with(&after_x, At::After("x"), "y"));
    assert_eq!(rows.list(Some("Two")), two, "the group of this daemon's active workspace changed");
}

/// The place of one create for each setting and each kind of row a window
/// shows: a member of a group, a loose row, Home, none (a top page). Each is
/// where the app's rule puts it, in one write.
#[test]
fn the_carried_row_and_setting_place_a_create_once_where_it_rests() {
    use At::{After, First, Last};
    // The row the window shows, the setting, the list the new row joins (0 the
    // top level, 1 One), and where in it.
    let cases = [
        (Some("m1"), "top", 1, First),
        (Some("m1"), "after_current", 1, After("m1")),
        (Some("m2"), "after_current", 1, After("m2")),
        (Some("m1"), "bottom", 1, Last),
        (Some("a"), "top", 0, After("home")),
        (Some("a"), "after_current", 0, After("a")),
        (Some("a"), "bottom", 0, Last),
        (Some("home"), "top", 0, After("home")),
        (Some("home"), "after_current", 0, After("home")),
        (Some("home"), "bottom", 0, Last),
        (None, "top", 0, After("home")),
        (None, "after_current", 0, After("home")),
        (None, "bottom", 0, Last),
    ];
    for (index, (shown, placement, list, at)) in cases.into_iter().enumerate() {
        let rows = Rows::new(&format!("create-place-table-{index}"));
        // Another client's last focus, and a setting of this daemon's own that
        // is not the carried one.
        rows.focus("n1");
        let _own = other_than(placement).set_for_test();
        let mut expected = rows.lists();
        expected[list] = with(&expected[list], at, "x");
        let shown_id = shown.map(|name| rows.id(name));
        let writes = rows.carried("x", place(shown_id.as_deref(), placement));
        let what = format!("{placement} from {shown:?}");
        println!("CREATE-PLACE {what} writes={writes} {:?}", rows.lists());
        assert_eq!(rows.lists(), expected, "{what}");
        assert_eq!(writes, 1, "{what}: sidebar writes of the create");
    }
}

/// A create that says its window shows no workspace goes to the top level by
/// the setting, whatever this daemon's active workspace is: `current` absent
/// or null.
#[test]
fn a_create_that_carries_no_row_goes_to_the_top_level() {
    let places =
        [json!({"placement": "top"}), json!({"current": null, "placement": "after_current"})];
    for (index, place) in places.into_iter().enumerate() {
        let rows = Rows::new(&format!("create-place-none-{index}"));
        let _own = NewWorkspacePlacement::Bottom.set_for_test();
        rows.focus("m1");
        let [top, one, _] = rows.lists();
        let writes = rows.carried("x", place);
        println!("CREATE-PLACE none {index} writes={writes} {:?}", rows.lists());
        assert_eq!(rows.list(None), with(&top, At::After("home"), "x"), "{index}: the top level");
        assert_eq!(rows.list(Some("One")), one, "{index}: it went into the active row's group");
        assert_eq!(writes, 1, "{index}: sidebar writes of the create");
    }
}

/// A place that names no setting takes this daemon's.
#[test]
fn a_place_without_a_setting_takes_the_daemons() {
    let rows = Rows::new("create-place-own-setting");
    let _own = NewWorkspacePlacement::AfterCurrent.set_for_test();
    rows.focus("m1");
    let two = rows.list(Some("Two"));
    let shown = two[0].clone();
    assert_eq!(rows.carried("x", json!({"current": rows.id(&shown)})), 1);
    assert_eq!(rows.list(Some("Two")), with(&two, At::After(&shown), "x"));
}

/// Top inside a group is below the group's pinned members, and After Current
/// of a pinned member is too: the document keeps the two runs apart, as it
/// did for the app's move.
#[test]
fn a_create_into_a_group_stays_below_its_pinned_members() {
    let rows = Rows::new("create-place-pinned");
    let _own = NewWorkspacePlacement::Bottom.set_for_test();
    rows.focus("n1");
    let one = rows.list(Some("One"));
    let (plain, pinned) = (one[0].as_str(), one[1].as_str());
    rows.sidebar("pin", &[rows.item_of(pinned, |item| item.id.clone())]);
    assert_eq!(rows.list(Some("One")), [pinned, plain], "the pinned member lists first");
    assert_eq!(rows.carried("x", place(Some(&rows.id(plain)), "top")), 1);
    assert_eq!(rows.list(Some("One")), [pinned, "x", plain], "top is below the pinned run");
    assert_eq!(rows.carried("y", place(Some(&rows.id(pinned)), "after_current")), 1);
    println!("CREATE-PLACE pinned {:?}", rows.lists());
    assert_eq!(rows.list(Some("One")), [pinned, "y", "x", plain], "right below the pinned row");
}

/// A carried row that is gone (closed between the press and the create, or
/// never a workspace of this daemon) is no row: the setting's top-level
/// place, and no refusal.
#[test]
fn a_carried_row_that_is_gone_is_no_row_and_no_refusal() {
    let cases =
        [("top", At::After("home")), ("after_current", At::After("home")), ("bottom", At::Last)];
    for (placement, at) in cases {
        let rows = Rows::new(&format!("create-place-gone-{placement}"));
        let _own = other_than(placement).set_for_test();
        rows.focus("m1");
        let closed = rows.key("b");
        run(&rows.mux, json!({"cmd": "close-workspace", "key": closed, "end_terminals": true}))
            .unwrap();
        let [top, one, _] = rows.lists();
        assert_eq!(rows.carried("x", place(Some(&closed), placement)), 1, "{placement}: writes");
        let after_closed = with(&top, at, "x");
        assert_eq!(rows.list(None), after_closed, "{placement}: from a closed row");
        let unknown = "018f6e21-7b70-7e70-8000-0000000000ff";
        assert_eq!(rows.carried("y", place(Some(unknown), placement)), 1, "{placement}: writes");
        println!("CREATE-PLACE gone {placement} {:?}", rows.lists());
        assert_eq!(rows.list(None), with(&after_closed, at, "y"), "{placement}: an unknown row");
        assert_eq!(rows.list(Some("One")), one, "{placement}: it went into the active row's group");
    }
}

/// A create from a member of an archived group: the place of a create that
/// carries nothing from that row, in as many writes. Which place that is
/// belongs to the archive rule, not to this one. (`bottom` is left out: by
/// this rule it is the group's end, by the archive rule the top level's.)
#[test]
fn a_create_from_a_member_of_an_archived_group_is_placed_as_an_uncarried_one() {
    for placement in ["top", "after_current"] {
        let setting = NewWorkspacePlacement::from_wire(placement).expect("a setting");
        let made = |carried: bool| {
            let rows = Rows::new(&format!("create-place-archived-{placement}-{carried}"));
            rows.sidebar("archive", &[rows.group("One")]);
            rows.focus("m1");
            if carried {
                rows.focus("n1");
            }
            let _own = if carried { other_than(placement) } else { setting }.set_for_test();
            let before = rows.revision();
            rows.create("x", carried.then(|| place(Some(&rows.id("m1")), placement))).unwrap();
            (rows.revision() - before, rows.lists())
        };
        let (uncarried, carried) = (made(false), made(true));
        println!("CREATE-PLACE archived {placement} uncarried={uncarried:?} carried={carried:?}");
        assert_eq!(carried, uncarried, "{placement}");
    }
}

/// Seen in a build with the archive rule and without this one: a create from a
/// member of an archived group, after a create in another group, was drawn at
/// the top level and then written into that other group, where this daemon's
/// active workspace was, and the list jumped to it. The carried row decides
/// here too: one write, and nothing joins the last create's group. Where the
/// row rests is the archive rule's (the test above).
#[test]
fn a_create_from_an_archived_groups_member_never_joins_the_last_creates_group() {
    for placement in ["top", "after_current", "bottom"] {
        let rows = Rows::new(&format!("create-place-archived-last-create-{placement}"));
        rows.sidebar("archive", &[rows.group("One")]);
        let _own = NewWorkspacePlacement::Top.set_for_test();
        // The last create: in Two, which now holds this daemon's active workspace.
        rows.focus("n1");
        rows.carried("y", place(Some(&rows.id("n1")), "top"));
        let two = rows.list(Some("Two"));
        let writes = rows.carried("x", place(Some(&rows.id("m1")), placement));
        let lists = rows.lists();
        println!("CREATE-PLACE archived-after-other-group {placement} writes={writes} {lists:?}");
        assert_eq!(
            rows.list(Some("Two")),
            two,
            "{placement}: it went into the last create's group"
        );
        assert_eq!(writes, 1, "{placement}: sidebar writes of the create");
    }
}

/// A create that carries nothing is placed as before, by this daemon's active
/// workspace: the terminal app and every other client keep "first in my
/// current group".
#[test]
fn a_create_that_carries_nothing_is_placed_by_the_daemons_active_workspace() {
    let rows = Rows::new("create-place-uncarried");
    let _own = NewWorkspacePlacement::Top.set_for_test();
    rows.focus("m1");
    let one = rows.list(Some("One"));
    let before = rows.revision();
    rows.create("x", None).unwrap();
    assert_eq!(rows.list(Some("One")), with(&one, At::First, "x"));
    assert_eq!(rows.revision() - before, 1, "sidebar writes of the create");
}

/// `create-terminal {create_workspace}` makes a terminal workspace in one
/// request: the workspace it makes takes the same place.
#[test]
fn a_terminal_that_makes_its_workspace_carries_the_place_too() {
    let rows = Rows::new("create-place-terminal");
    let _own = NewWorkspacePlacement::Bottom.set_for_test();
    rows.focus("m1");
    let (lists, key) = (rows.lists(), rows.next_key());
    let request = json!({
        "cmd": "create-terminal", "key": key, "create_workspace": true, "workspace_name": "shell",
        "terminal_id": "018f6e217b704e7080000000000000c2", "cols": 80, "rows": 24,
        "origin": "cmux-next", "mutation_id": "terminal-workspace-place",
        "place": place(Some(&rows.id("n1")), "top"),
    });
    run(&rows.mux, request).unwrap_or_else(|error| panic!("create-terminal refused: {error:#}"));
    rows.adopt("shell", &key);
    println!("CREATE-PLACE terminal {:?}", rows.lists());
    let [top, one, two] = lists;
    assert_eq!(rows.lists(), [top, one, with(&two, At::First, "shell")]);
    rows.mux.shutdown();
}

/// A setting that is none is a bad request, and nothing is made.
#[test]
fn a_place_with_an_unknown_setting_is_refused() {
    let rows = Rows::new("create-place-refused");
    let before = rows.lists();
    let error = rows
        .create("x", Some(json!({"placement": "sideways"})))
        .expect_err("a place with an unknown setting was taken");
    assert!(format!("{error:#}").contains("place.placement"), "{error:#}");
    assert_eq!(rows.lists(), before, "a refused create made a workspace");
}
