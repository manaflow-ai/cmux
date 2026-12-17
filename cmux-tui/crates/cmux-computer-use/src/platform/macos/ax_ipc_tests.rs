use super::*;
use std::cell::Cell;

fn ax_point(x: f64, y: f64) -> Cf {
    let p = CGPoint { x, y };
    // SAFETY: `p` lives through `AXValueCreate`, which copies it (+1).
    Cf::created(unsafe { AXValueCreate(AX_VALUE_CGPOINT, (&raw const p).cast()) })
        .expect("CGPoint AXValue")
}

fn ax_size(width: f64, height: f64) -> Cf {
    let s = CGSize { width, height };
    // SAFETY: `s` lives through `AXValueCreate`, which copies it (+1).
    Cf::created(unsafe { AXValueCreate(AX_VALUE_CGSIZE, (&raw const s).cast()) })
        .expect("CGSize AXValue")
}

#[test]
fn frame_batch_uses_both_values_without_fallback_reads() {
    let slots = vec![Ok(Some(ax_point(12.0, 34.0))), Ok(Some(ax_size(560.0, 420.0)))];
    let actual = frame_from_batch(
        Ok(slots),
        || panic!("unexpected AXPosition fallback read"),
        || panic!("unexpected AXSize fallback read"),
    );
    assert_eq!(actual, Some(Rect { x: 12.0, y: 34.0, width: 560.0, height: 420.0 }));
}

#[test]
fn frame_batch_stops_on_explicitly_absent_slot_without_fallback() {
    let actual = frame_from_batch(
        Ok(vec![Ok(None), Ok(Some(ax_size(100.0, 50.0)))]),
        || panic!("unexpected AXPosition fallback read"),
        || panic!("unexpected AXSize fallback read"),
    );
    assert_eq!(actual, None);

    let actual = frame_from_batch(
        Ok(vec![Ok(Some(ax_point(10.0, 20.0))), Ok(None)]),
        || panic!("unexpected AXPosition fallback read"),
        || panic!("unexpected AXSize fallback read"),
    );
    assert_eq!(actual, None);
}

#[test]
fn frame_batch_falls_back_only_for_failed_short_or_mistyped_slots() {
    let slots = vec![Ok(Some(ax_point(5.0, 6.0))), Err(AX_CANNOT_COMPLETE)];
    let actual = frame_from_batch(
        Ok(slots),
        || panic!("unexpected AXPosition fallback read"),
        || Some(ax_size(80.0, 40.0)),
    );
    assert_eq!(actual, Some(Rect { x: 5.0, y: 6.0, width: 80.0, height: 40.0 }));

    // Mistyped position slot (a CFString instead of AXValue CGPoint) falls back.
    let slots = vec![Ok(Some(Cf::string("bad").expect("string"))), Ok(Some(ax_size(30.0, 20.0)))];
    let actual = frame_from_batch(
        Ok(slots),
        || Some(ax_point(1.0, 2.0)),
        || panic!("unexpected AXSize fallback read"),
    );
    assert_eq!(actual, Some(Rect { x: 1.0, y: 2.0, width: 30.0, height: 20.0 }));

    // Whole batch failed: falls back to both single-attribute reads.
    let actual = frame_from_batch(
        Err(AX_ATTRIBUTE_UNSUPPORTED),
        || Some(ax_point(7.0, 8.0)),
        || Some(ax_size(90.0, 100.0)),
    );
    assert_eq!(actual, Some(Rect { x: 7.0, y: 8.0, width: 90.0, height: 100.0 }));
}

#[test]
fn select_window_by_id_reads_role_only_on_matching_window_and_skips_rest() {
    let elements: Vec<(u32, &str)> = (1..=25).map(|i| (i, "AXWindow")).collect();
    let wid_calls = Cell::new(0usize);
    let role_calls = Cell::new(0usize);
    let found = select_window_by_id(
        elements,
        10,
        |e| {
            wid_calls.set(wid_calls.get() + 1);
            Some(e.0)
        },
        |e| {
            role_calls.set(role_calls.get() + 1);
            Some(e.1.to_string())
        },
    );
    assert_eq!(found, WindowById::Window((10, "AXWindow")));
    assert_eq!(wid_calls.get(), 10, "stops scanning once target AXWindow is found");
    assert_eq!(role_calls.get(), 1, "reads AXRole only for the matching window id");
}

#[test]
fn select_window_by_id_skips_non_window_before_real_window_and_keeps_editor_hint() {
    // Safari Start Page: AXImage precedes AXWindow with the same CGWindowID.
    let role_calls = Cell::new(0usize);
    let found = select_window_by_id(
        vec![(1, "AXWindow"), (42, "AXImage"), (42, "AXWindow"), (99, "AXWindow")],
        42,
        |e| Some(e.0),
        |e| {
            role_calls.set(role_calls.get() + 1);
            Some(e.1.to_string())
        },
    );
    assert_eq!(found, WindowById::Window((42, "AXWindow")));
    assert_eq!(role_calls.get(), 2);

    // Finder inline rename editor: no AXWindow with id 77, returns Editor with others.
    let found = select_window_by_id(
        vec![(10, "AXWindow"), (77, "AXTextField"), (20, "AXWindow")],
        77,
        |e| Some(e.0),
        |e| Some(e.1.to_string()),
    );
    assert_eq!(
        found,
        WindowById::Editor {
            role: "AXTextField".into(),
            others: vec![(10, "AXWindow"), (20, "AXWindow")],
        }
    );
}

#[derive(Clone)]
struct FakeMenuNode {
    role: &'static str,
    title: &'static str,
    children: Vec<FakeMenuNode>,
}

fn fake_menu_bar() -> FakeMenuNode {
    let menu_item =
        |title: &'static str| FakeMenuNode { role: "AXMenuItem", title, children: Vec::new() };
    let submenu = |title: &'static str, items: Vec<&'static str>| FakeMenuNode {
        role: "AXMenuItem",
        title,
        children: vec![FakeMenuNode {
            role: "AXMenu",
            title: "",
            children: items.into_iter().map(menu_item).collect(),
        }],
    };
    let top = |title: &'static str, items: Vec<FakeMenuNode>| FakeMenuNode {
        role: "AXMenuBarItem",
        title,
        children: vec![FakeMenuNode { role: "AXMenu", title: "", children: items }],
    };
    FakeMenuNode {
        role: "AXMenuBar",
        title: "",
        children: vec![
            // top_index 0: Apple menu (Recent Items submenu)
            top("Apple", vec![menu_item("About"), submenu("Recent Items", vec!["AppA", "AppB"])]),
            // top_index 1: App menu (Services submenu)
            top("Demo", vec![menu_item("Settings"), submenu("Services", vec!["Notes", "Mail"])]),
            // top_index 2: File menu (Open With submenu -> depth 2, top_index 2)
            top(
                "File",
                vec![
                    menu_item("New"),
                    menu_item("Open"),
                    submenu("Open With", vec!["Safari", "BlockedApp"]),
                    menu_item("Close"),
                ],
            ),
        ],
    }
}

#[test]
fn menu_bar_walk_skips_sibling_title_reads_unless_launch_list_needs_them() {
    let bar = fake_menu_bar();

    // 1. With denies_any == false: zero sibling AXTitle reads, full order preserved.
    let sibling_reads = Cell::new(0usize);
    let described_calls = Cell::new(0usize);
    let (root, nodes, truncated) = walk_menu_bar_with(
        bar.clone(),
        600,
        MENU_DEPTH,
        false,
        0,
        |n, index, _depth| {
            described_calls.set(described_calls.get() + 1);
            let el = Element {
                id: format!("1.{index}"),
                role: roles::role_name(n.role, None),
                name: n.title.to_string(),
                ..Element::default()
            };
            let raw = RawNode { role: Some(n.role.to_string()), title: Some(n.title.to_string()) };
            Ok::<_, AXError>((el, n.children.clone(), raw))
        },
        |n| {
            sibling_reads.set(sibling_reads.get() + 1);
            n.title.to_string()
        },
        &|_| false,
    )
    .expect("walk")
    .expect("root");
    assert!(!truncated);
    assert_eq!(sibling_reads.get(), 0, "no sibling AXTitle reads when denies_any is false");
    assert_eq!(described_calls.get(), nodes.len());
    // Verify original child order was preserved (push + reverse).
    let top_names: Vec<&str> = root.children.iter().map(|c| c.name.as_str()).collect();
    assert_eq!(top_names, vec!["Apple", "Demo", "File"]);
    let file_items: Vec<&str> =
        root.children[2].children[0].children.iter().map(|c| c.name.as_str()).collect();
    assert_eq!(file_items, vec!["New", "Open", "Open With", "Close"]);

    // 2. With denies_any == true: only File -> Open With submenu (top_index 2, depth 2)
    // reads sibling titles (2 items); Apple/App menus and all top-level menus skip them.
    let sibling_reads = Cell::new(0usize);
    let saw_open_with_siblings = Cell::new(false);
    let (root, _, _) = walk_menu_bar_with(
        bar,
        600,
        MENU_DEPTH,
        true,
        0,
        |n, index, _depth| {
            let el = Element {
                id: format!("1.{index}"),
                role: roles::role_name(n.role, None),
                name: n.title.to_string(),
                ..Element::default()
            };
            let raw = RawNode { role: Some(n.role.to_string()), title: Some(n.title.to_string()) };
            Ok::<_, AXError>((el, n.children.clone(), raw))
        },
        |n| {
            sibling_reads.set(sibling_reads.get() + 1);
            n.title.to_string()
        },
        &|ctx| {
            if ctx.title == "BlockedApp" {
                assert_eq!(ctx.siblings, &["Safari".to_string(), "BlockedApp".to_string()]);
                saw_open_with_siblings.set(true);
                return true;
            }
            false
        },
    )
    .expect("walk")
    .expect("root");
    assert_eq!(
        sibling_reads.get(),
        2,
        "reads siblings only for depth>=2 submenus outside Apple/App menus"
    );
    assert!(saw_open_with_siblings.get());
    // BlockedApp must be omitted from File -> Open With.
    let open_with_items: Vec<&str> = root.children[2].children[0].children[2].children[0]
        .children
        .iter()
        .map(|c| c.name.as_str())
        .collect();
    assert_eq!(open_with_items, vec!["Safari"]);
}

#[test]
fn menu_bar_and_window_lookup_before_after_benchmark() {
    // Same-harness IPC count & timing comparison on a realistic 600-node
    // macOS menu bar and a 25-window app lookup.
    let mut tops = Vec::new();
    for t in 0..8 {
        let mut items = Vec::new();
        for i in 0..20 {
            let children = if i % 5 == 0 {
                vec![FakeMenuNode {
                    role: "AXMenu",
                    title: "",
                    children: (0..10)
                        .map(|_| FakeMenuNode {
                            role: "AXMenuItem",
                            title: "Item",
                            children: Vec::new(),
                        })
                        .collect(),
                }]
            } else {
                Vec::new()
            };
            items.push(FakeMenuNode { role: "AXMenuItem", title: "Cmd", children });
        }
        tops.push(FakeMenuNode {
            role: "AXMenuBarItem",
            title: if t == 0 { "Apple" } else { "Menu" },
            children: vec![FakeMenuNode { role: "AXMenu", title: "", children: items }],
        });
    }
    let bar = FakeMenuNode { role: "AXMenuBar", title: "", children: tops };

    // Baseline (old) menu bar IPC model: describe_raw (1 batch + 1 actions = 2)
    // + redundant AXRole (1) + redundant AXTitle on AXMenuItem (1)
    // + unconditional sibling AXTitle on every AXMenu child (1).
    let old_ipcs = Cell::new(0usize);
    let (old_slots, _) = roles::breadth_first(bar.clone(), MENU_NODES, MENU_DEPTH, |n, _| {
        old_ipcs.set(old_ipcs.get() + 2); // describe_raw: CopyMultiple + CopyActionNames
        old_ipcs.set(old_ipcs.get() + 1); // redundant n.ax.string("AXRole")
        if n.role == "AXMenuItem" {
            old_ipcs.set(old_ipcs.get() + 1); // redundant n.ax.string("AXTitle")
        }
        if n.role == "AXMenu" {
            old_ipcs.set(old_ipcs.get() + n.children.len()); // unconditional sibling AXTitle
        }
        Some(n.children.clone())
    });

    // New menu bar walk (denies_any = false, the default policy).
    let new_ipcs_no_deny = Cell::new(0usize);
    let (_, new_nodes, _) = walk_menu_bar_with(
        bar.clone(),
        MENU_NODES,
        MENU_DEPTH,
        false,
        0,
        |n, index, _depth| {
            new_ipcs_no_deny.set(new_ipcs_no_deny.get() + 2);
            Ok::<_, AXError>((
                Element { id: format!("1.{index}"), name: n.title.into(), ..Element::default() },
                n.children.clone(),
                RawNode { role: Some(n.role.into()), title: Some(n.title.into()) },
            ))
        },
        |n| {
            new_ipcs_no_deny.set(new_ipcs_no_deny.get() + 1);
            n.title.into()
        },
        &|_| false,
    )
    .unwrap()
    .unwrap();

    // New menu bar walk (denies_any = true).
    let new_ipcs_with_deny = Cell::new(0usize);
    let _ = walk_menu_bar_with(
        bar.clone(),
        MENU_NODES,
        MENU_DEPTH,
        true,
        0,
        |n, index, _depth| {
            new_ipcs_with_deny.set(new_ipcs_with_deny.get() + 2);
            Ok::<_, AXError>((
                Element { id: format!("1.{index}"), name: n.title.into(), ..Element::default() },
                n.children.clone(),
                RawNode { role: Some(n.role.into()), title: Some(n.title.into()) },
            ))
        },
        |n| {
            new_ipcs_with_deny.set(new_ipcs_with_deny.get() + 1);
            n.title.into()
        },
        &|_| false,
    )
    .unwrap()
    .unwrap();

    assert_eq!(old_slots.len(), new_nodes.len());
    assert!(new_ipcs_no_deny.get() < old_ipcs.get());
    assert!(new_ipcs_with_deny.get() < old_ipcs.get());

    // Same-harness CPU timing for tree assembly + walk over 200 iterations.
    let iters = 200;
    let t0 = std::time::Instant::now();
    for _ in 0..iters {
        let mut described: Vec<Element> = Vec::new();
        let (slots, _) = roles::breadth_first(bar.clone(), MENU_NODES, MENU_DEPTH, |n, i| {
            described.push(Element {
                id: format!("1.{i}"),
                name: n.title.into(),
                ..Element::default()
            });
            Some(n.children.clone())
        });
        let parents: Vec<Option<usize>> = slots.iter().map(|s| s.parent).collect();
        while described.len() > 1 {
            let i = described.len() - 1;
            let el = described.pop().unwrap();
            if let Some(p) = parents[i] {
                described[p].children.insert(0, el);
            }
        }
        std::hint::black_box(described);
    }
    let old_cpu = t0.elapsed();

    let t1 = std::time::Instant::now();
    for _ in 0..iters {
        let res = walk_menu_bar_with(
            bar.clone(),
            MENU_NODES,
            MENU_DEPTH,
            false,
            0,
            |n, index, _depth| {
                Ok::<_, AXError>((
                    Element {
                        id: format!("1.{index}"),
                        name: n.title.into(),
                        ..Element::default()
                    },
                    n.children.clone(),
                    RawNode { role: Some(n.role.into()), title: Some(n.title.into()) },
                ))
            },
            |n| n.title.into(),
            &|_| false,
        )
        .unwrap();
        std::hint::black_box(res);
    }
    let new_cpu = t1.elapsed();

    // 25-window find_window IPC counts (target at index 12):
    // Old: 25 AXRole + 13 window_id (needs_patient_read) + 13 window_id (find) = 51 IPCs.
    // New: 13 window_id + 1 AXRole = 14 IPCs.
    let windows: Vec<(u32, &str)> = (1..=25).map(|i| (i, "AXWindow")).collect();
    let new_win_ipcs = Cell::new(0usize);
    let _ = select_window_by_id(
        windows,
        13,
        |e| {
            new_win_ipcs.set(new_win_ipcs.get() + 1);
            Some(e.0)
        },
        |e| {
            new_win_ipcs.set(new_win_ipcs.get() + 1);
            Some(e.1.to_string())
        },
    );
    assert_eq!(new_win_ipcs.get(), 14);
    eprintln!(
        "BENCH menu_bar({} nodes): old_ipcs={} -> new_ipcs(no_deny)={} (-{:.1}%), new_ipcs(deny)={} (-{:.1}%); cpu({} iters): old={:?} new={:?}; find_window(25 wins, idx 12): old_ipcs=51 -> new_ipcs={} (-{:.1}%); Ax::frame: old_ipcs=2 -> new_ipcs=1 (-50.0%)",
        new_nodes.len(),
        old_ipcs.get(),
        new_ipcs_no_deny.get(),
        100.0 * (old_ipcs.get() - new_ipcs_no_deny.get()) as f64 / old_ipcs.get() as f64,
        new_ipcs_with_deny.get(),
        100.0 * (old_ipcs.get() - new_ipcs_with_deny.get()) as f64 / old_ipcs.get() as f64,
        iters,
        old_cpu,
        new_cpu,
        new_win_ipcs.get(),
        100.0 * (51 - new_win_ipcs.get()) as f64 / 51.0,
    );
}
