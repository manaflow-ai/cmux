#![allow(clippy::needless_update)]

use super::*;
use crate::sidebar_layout_engine::{Content, Request, RollUp, respond};
use serde_json::{Value, json};
use std::time::Instant;

const VECTORS: &str = include_str!("../../../../schemas/sidebar-layout-engine/vectors.json");

/// The request's places in order, as the Swift reader numbers them.
struct Lists {
    sections: Vec<SectionId>,
    workspaces: Vec<String>,
    groups: Vec<String>,
    items: Vec<String>,
}

fn lists(request: &MakeRequest) -> Lists {
    let mut l = Lists {
        sections: request.sections.iter().map(|s| s.id()).collect(),
        workspaces: Vec::new(),
        groups: Vec::new(),
        items: Vec::new(),
    };
    for section in &request.sections {
        for node in &section.nodes {
            match node {
                Node::Workspace(ws) => l.workspaces.push(ws.id.clone()),
                Node::Group(g) => {
                    l.groups.push(g.id.clone());
                    l.workspaces.extend(g.workspaces.iter().map(|w| w.id.clone()));
                    l.items.extend(g.items.iter().map(|e| e.item.id.clone()));
                }
                Node::Item(it) => l.items.push(it.id.clone()),
            }
        }
    }
    l
}

fn int(n: Number) -> i64 {
    match n {
        Number::Int(i) => i,
        Number::Float(f) => panic!("{f} is not an integer"),
    }
}

fn float(n: Number) -> f64 {
    match n {
        Number::Int(i) => i as f64,
        Number::Float(f) => f,
    }
}

fn index(n: i64) -> usize {
    usize::try_from(n).expect("a place")
}

/// The packed rows read back into `Row`s, the way the Swift reader does.
fn unpack(request: &MakeRequest, packed: &Packed) -> Layout {
    let l = lists(request);
    let section = |n: i64| if n < 0 { SectionId::Pinned } else { l.sections[index(n)].clone() };
    let group = |n: i64| (n >= 0).then(|| l.groups[index(n)].clone());
    let string = |n: i64| (n >= 0).then(|| packed.strings[index(n)].clone());
    // struct-literal-ok on the next line: the reader decodes every field of a fold, so a field the pack lacks fails here.
    #[rustfmt::skip]
    let fold = |f: &[i64]| FoldId { // struct-literal-ok: a reader of every field
        section: section(f[0]),
        group: group(f[1]),
        kind: [
            FoldKind::Done,
            FoldKind::Settled,
            FoldKind::Automatic,
            FoldKind::Archived,
            FoldKind::Projects,
        ][index(f[2])],
        folder: string(f[3]),
    };
    let mut rows = Vec::new();
    let mut at = 0;
    for _ in 0..packed.row_count {
        let f: Vec<i64> = (0..ROW_FIELDS)
            .map(|i| match i {
                5 | 6 => 0,
                _ => int(packed.rows[at + i]),
            })
            .collect();
        let a = f[Field::A as usize];
        let key = match f[Field::Kind as usize] {
            0 => Key::Section(section(a)),
            1 => Key::Group(group(a).expect("group")),
            2 => Key::Workspace(l.workspaces[index(a)].clone()),
            3 => Key::EmptySection(section(a)),
            4 => Key::EmptyGroup(group(a).expect("group")),
            5 => Key::Folder(section(a), string(f[Field::B as usize]).expect("folder")),
            6 => Key::Status(
                [
                    StatusSection::NeedsYou,
                    StatusSection::Done,
                    StatusSection::Failed,
                    StatusSection::CiFailing,
                    StatusSection::Working,
                    StatusSection::Idle,
                ][index(a)],
            ),
            7 => Key::Item(l.items[index(a)].clone()),
            8 => match section(a) {
                SectionId::Custom(doc) => Key::Block(doc),
                other => panic!("block of {other:?}"),
            },
            9 => Key::DoneFold(fold(&f[1..5])),
            10 => Key::ShowMore(fold(&f[1..5])),
            11 => Key::ListHeader(if a == 1 { ListHeader::Recents } else { ListHeader::Projects }),
            other => panic!("kind {other}"),
        };
        let flags = f[Field::Flags as usize];
        let roll_up = (flags & HAS_ROLL_UP != 0).then(|| {
            let r: Vec<usize> =
                (0..5).map(|i| index(int(packed.rows[at + ROW_FIELDS + i]))).collect();
            RollUp {
                blocked: r[0],
                failed: r[1],
                running: r[2],
                unread: r[3],
                total: r[4],
                ..Default::default()
            }
        });
        let content = (flags & HAS_CONTENT != 0).then(|| Content {
            tree_depth: index(f[Field::TreeDepth as usize]),
            tree_fold: match f[Field::TreeFold as usize] {
                0 => None,
                1 => Some(TreeFold::Expanded),
                _ => Some(TreeFold::Collapsed),
            },
            roll_up,
        });
        rows.push(Row {
            key,
            y: float(packed.rows[at + Field::Y as usize]),
            height: float(packed.rows[at + Field::Height as usize]),
            section: section(f[Field::Section as usize]),
            group: group(f[Field::Group as usize]),
            sibling_index: index(f[Field::SiblingIndex as usize]),
            parent_index: (f[Field::ParentIndex as usize] >= 0)
                .then(|| index(f[Field::ParentIndex as usize])),
            is_last_in_group: flags & IS_LAST_IN_GROUP != 0,
            is_collapsed: flags & IS_COLLAPSED != 0,
            child_count: index(f[Field::ChildCount as usize]),
            group_color: string(f[Field::GroupColor as usize]),
            titles_projects: flags & TITLES_PROJECTS != 0,
            depth: index(f[Field::Depth as usize]),
            stands_for_group: flags & STANDS_FOR_GROUP != 0,
            content,
        });
        at += ROW_FIELDS + if roll_up.is_some() { 5 } else { 0 };
    }
    assert_eq!(at, packed.rows.len(), "every number is read");
    Layout {
        rows,
        total_height: packed.total_height,
        gap_y: packed.gap_y,
        gap_height: packed.gap_height,
        gap_shift: packed.gap_shift,
        row_spacing: packed.row_spacing,
        pinned_chats_y: packed.pinned_chats_y,
        earlier_chats_y: packed.earlier_chats_y,
    }
}

fn packed_reply(request: &MakeRequest) -> Packed {
    let request = Request::MakePacked(Box::new(request.clone()));
    let wire = serde_json::to_vec(&respond(&request)).expect("reply");
    // Read as `Packed`, not `Reply`: the untagged `Reply` would take an empty packed reply for an empty layout.
    serde_json::from_slice(&wire).expect("a packed reply")
}

#[test]
fn every_vector_packs_to_the_layout_make_answers() {
    let doc: Value = serde_json::from_str(VECTORS).expect("vectors");
    let cases = doc["cases"].as_array().expect("cases");
    assert!(!cases.is_empty());
    for (index, case) in cases.iter().enumerate() {
        let request: MakeRequest = serde_json::from_value(case.clone()).expect("request");
        let packed = packed_reply(&request);
        let expected = make(&request.sections, &request.metrics, &request.options);
        assert_eq!(unpack(&request, &packed), expected, "case {index}");
    }
}

#[test]
fn integers_go_out_as_integers_and_coordinates_as_numbers() {
    let request: MakeRequest = serde_json::from_value(json!({
        "sections": [{"kind": {"machine": {"id": "local", "kind": "local"}}, "nodes": [
            {"workspace": {"id": "a", "title": "a", "height": 28.0}},
            {"group": {"id": "g", "name": "g", "color": "blue", "workspaces": [
                {"id": "b", "title": "b", "height": 28.0}
            ]}}
        ]}],
        "metrics": {
            "topPadding": 8.0, "bottomPadding": 12.0, "sectionHeaderHeight": 28.0, "sectionSpacing": 12.0,
            "rowHeight": 28.0, "rowHeightWithSubtitle": 44.0, "rowSpacing": 2.0, "emptySectionHeight": 28.0
        }
    }))
    .expect("request");
    let wire = serde_json::to_value(respond(&Request::MakePacked(Box::new(request.clone()))))
        .expect("reply");
    let rows = wire["rows"].as_array().expect("rows");
    assert!(rows[Field::Kind as usize].is_i64());
    assert_eq!(wire["strings"], json!(["blue"]));
    assert_eq!(
        unpack(&request, &packed_reply(&request)),
        make(&request.sections, &request.metrics, &request.options)
    );
}

fn scale_request(count: usize) -> MakeRequest {
    let groups: Vec<Value> = (0..count / 10)
        .map(|g| {
            let members: Vec<Value> = (0..9)
                .map(|i| json!({"id": format!("ws_{g}_{i}"), "title": format!("w{i}"), "height": 28.0, "done": i % 3 == 0}))
                .collect();
            json!({"group": {"id": format!("g{g}"), "name": format!("g{g}"), "color": "blue", "workspaces": members}})
        })
        .collect();
    let mut nodes: Vec<Value> = (0..count / 10)
        .map(|i| json!({"workspace": {"id": format!("loose_{i}"), "title": "l", "height": 28.0}}))
        .collect();
    nodes.extend(groups);
    serde_json::from_value(json!({
        "sections": [{"kind": {"machine": {"id": "local", "kind": "local"}}, "nodes": nodes}],
        "metrics": {
            "topPadding": 8.0, "bottomPadding": 12.0, "sectionHeaderHeight": 28.0, "sectionSpacing": 12.0,
            "rowHeight": 28.0, "rowHeightWithSubtitle": 44.0, "rowSpacing": 2.0, "emptySectionHeight": 28.0
        },
        "options": {"foldsDone": true}
    }))
    .expect("request")
}

/// 10,000 workspaces: the request read, the layout made and packed, the reply written, as the FFI does it.
/// `cargo test --release -p cmux-layout-reducer ten_thousand -- --nocapture` prints the time.
#[test]
fn ten_thousand_workspaces_pack_in_one_pass() {
    let request = scale_request(10_000);
    let wire = serde_json::to_vec(&json!({"rule": "make_packed", "sections": request.sections, "metrics": request.metrics, "options": request.options}))
        .expect("request");
    let start = Instant::now();
    let rounds = 5;
    let mut bytes = 0;
    for _ in 0..rounds {
        let request: Request = serde_json::from_slice(&wire).expect("request");
        bytes = serde_json::to_vec(&respond(&request)).expect("reply").len();
    }
    let each = start.elapsed() / rounds;
    let phase = Instant::now();
    let parsed: Request = serde_json::from_slice(&wire).expect("request");
    let read = phase.elapsed();
    let phase = Instant::now();
    let layout = make(&request.sections, &request.metrics, &request.options);
    let made = phase.elapsed();
    let phase = Instant::now();
    let packed = pack(&request, &layout).expect("packed");
    let packing = phase.elapsed();
    let phase = Instant::now();
    let _ = serde_json::to_vec(&packed).expect("reply");
    let written = phase.elapsed();
    drop(parsed);
    println!(
        "10k workspaces: request {} B, reply {bytes} B, {each:?} per call (read {read:?}, make {made:?}, pack {packing:?}, write {written:?}), {} rows",
        wire.len(),
        layout.rows.len()
    );
    let packed = packed_reply(&request);
    assert_eq!(
        unpack(&request, &packed),
        make(&request.sections, &request.metrics, &request.options)
    );
}
