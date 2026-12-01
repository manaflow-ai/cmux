#![allow(clippy::needless_update)] // literals end in `..Default::default()` (check_test_struct_literals)
use super::*;

fn style() -> SplitStyle {
    SplitStyle {
        minimum_pane_size: Size { width: 120., height: 80. },
        divider_thickness: 1.,
        divider_hit_thickness: 9.,
        ..Default::default()
    }
}

fn leaf(pane: &str) -> Node {
    Node::Leaf { pane: pane.into() }
}

fn split(id: &str, axis: Axis, ratio: f64, a: Node, b: Node) -> Node {
    Node::Split { split: id.into(), axis, ratio, a: Box::new(a), b: Box::new(b) }
}

#[test]
fn minimum_size_adds_same_axis_and_takes_max_across() {
    let tree = split(
        "s1",
        Axis::Horizontal,
        0.5,
        leaf("a"),
        split("s2", Axis::Vertical, 0.5, leaf("b"), leaf("c")),
    );
    assert_eq!(minimum_size(&tree, &style()), Size { width: 241., height: 161. });
}

#[test]
fn first_extent_rounds_and_keeps_minimums() {
    assert_eq!(first_extent(0.5, 999., 120., 120., 2.), 499.5);
    assert_eq!(first_extent(0.05, 999., 120., 120., 2.), 120.);
    assert_eq!(first_extent(0.95, 999., 120., 120., 2.), 879.);
    // Too small for both: shared by the minimums.
    assert_eq!(first_extent(0.9, 100., 120., 40., 2.), 75.);
}

#[test]
fn layout_places_panes_and_divider() {
    let tree = split("s1", Axis::Horizontal, 0.5, leaf("a"), leaf("b"));
    let out = layout(&tree, Rect::new(0., 0., 1001., 600.), &style(), 2.);
    assert_eq!(
        (out.panes[0].pane.as_str(), out.panes[0].frame),
        ("a", Rect::new(0., 0., 500., 600.))
    );
    assert_eq!(
        (out.panes[1].pane.as_str(), out.panes[1].frame),
        ("b", Rect::new(501., 0., 500., 600.))
    );
    let d = &out.dividers[0];
    assert_eq!(d.frame, Rect::new(500., 0., 1., 600.));
    assert_eq!(d.hit_frame, Rect::new(496., 0., 9., 600.));
    assert_eq!((d.minimum_a, d.minimum_b), (120., 120.));
}

#[test]
fn ratio_for_pointer_clamps_and_snaps() {
    let mut r = PointerRatio {
        pointer: 250.,
        grab_offset: 0.,
        container: Rect::new(0., 0., 1001., 600.),
        axis: SplitAxis::Horizontal,
        style: style(),
        minimum_a: None,
        minimum_b: None,
        snaps: vec![],
        snap_distance: 0.,
        ..Default::default()
    };
    assert_eq!(ratio_for_pointer(&r), 0.25);
    r.pointer = 10.;
    assert_eq!(ratio_for_pointer(&r), 0.12);
    r.pointer = 490.;
    r.snaps = vec![0.5];
    r.snap_distance = 12.;
    assert_eq!(ratio_for_pointer(&r), 0.5);
    r.container = Rect::new(0., 0., 1., 600.);
    assert_eq!(ratio_for_pointer(&r), 0.5);
}

#[test]
fn even_shares_lets_big_minimums_keep_theirs() {
    assert_eq!(even_shares(300., &[10., 10., 10.]), vec![100., 100., 100.]);
    assert_eq!(even_shares(300., &[200., 10., 10.]), vec![200., 50., 50.]);
}

#[test]
fn even_row_heights_sum_to_1000() {
    let rows: Vec<EvenRow> =
        ["r1", "r2", "r3"].iter().map(|id| EvenRow { id: (*id).into(), root: leaf(id) }).collect();
    let heights = even_row_heights(&rows, None, &style()).unwrap();
    assert_eq!(heights.iter().map(|(_, h)| h).sum::<i64>(), 1000);
    assert_eq!(heights[0].1, 334);
    let rows11: Vec<EvenRow> =
        (0..11).map(|i| EvenRow { id: i.to_string(), root: leaf("p") }).collect();
    assert!(even_row_heights(&rows11, None, &style()).is_none());
}

#[test]
fn push_resize_widens_the_column() {
    let tree = split("s1", Axis::Horizontal, 0.5, leaf("a"), leaf("b"));
    let start = PushStart {
        split: "s1".into(),
        column: "c".into(),
        docked: false,
        trees: vec![tree],
        column_width: 1001.,
        dividers: vec![PushDivider {
            id: "s1".into(),
            frame: Rect::new(500., 0., 1., 600.),
            container: Rect::new(0., 0., 1001., 600.),
            minimum_a: 120.,
            ..Default::default()
        }],
        viewport: 2000.,
        gap: 8.,
        divider_thickness: 1.,
        ..Default::default()
    };
    let push = PushResize::start(&start).unwrap();
    assert_eq!(push.ancestors[0].leading, 500.);
    assert_eq!(push.ancestors[0].available, 1000.);
    let targets = push.targets(100.);
    assert_eq!(targets[1], DragValue::Ratio { split: "s1".into(), ratio: 600. / 1100. });
    let mut docked = start;
    docked.docked = true;
    assert!(PushResize::start(&docked).is_none());
}

#[test]
fn wire_serves_split_ops() {
    use crate::geometry::wire::call;
    use serde_json::json;
    let style = json!({"minimumPaneSize": {"width": 120., "height": 80.}, "dividerThickness": 1., "dividerHitThickness": 9.});
    let tree = json!({"split": "s1", "axis": "horizontal", "ratio": 0.5, "a": {"pane": "a"}, "b": {"pane": "b"}});
    let out = call(
        "layout_geometry_split_layout",
        json!({"node": tree, "rect": {"x": 0., "y": 0., "w": 1001., "h": 600.}, "style": style}),
    )
    .unwrap();
    assert_eq!(out["panes"][1]["frame"]["x"], json!(501.));
    assert_eq!(out["dividers"][0]["hitFrame"]["w"], json!(9.));
    let min = call("layout_geometry_split_minimum", json!({"node": tree, "style": style})).unwrap();
    assert_eq!(min, json!({"width": 241., "height": 80.}));
    let ratio = call(
        "layout_geometry_split_ratio",
        json!({"pointer": 250., "container": {"x": 0., "y": 0., "w": 1001., "h": 600.}, "axis": "horizontal", "style": style}),
    )
    .unwrap();
    assert_eq!(ratio, json!(0.25));
    let rows = call(
        "layout_geometry_even_row_heights",
        json!({"rows": [{"id": "r1", "root": {"pane": "a"}}, {"id": "r2", "root": {"pane": "b"}}], "stack": null, "style": style}),
    )
    .unwrap();
    assert_eq!(rows, json!([["r1", 500], ["r2", 500]]));
}

/// The columns look's stacked column (Swift `SplitGeometryRustParityTests`): two panes in 863 pt put
/// the divider on y 431 and the lower pane on 432, as the Swift math did.
#[test]
fn stacked_column_edges_match_swift() {
    let style = SplitStyle {
        minimum_pane_size: Size { width: 100., height: 80. },
        divider_thickness: 1.,
        ..Default::default()
    };
    let tree = split("s", Axis::Vertical, 0.5, leaf("a"), leaf("b"));
    let out = layout(&tree, Rect::new(271., 0., 404., 863.), &style, 2.);
    assert_eq!(out.panes[0].frame, Rect::new(271., 0., 404., 431.));
    assert_eq!(out.panes[1].frame, Rect::new(271., 432., 404., 431.));
    assert_eq!(out.dividers[0].frame, Rect::new(271., 431., 404., 1.));
    let three = split(
        "s",
        Axis::Vertical,
        1. / 3.,
        leaf("a"),
        split("t", Axis::Vertical, 0.5, leaf("b"), leaf("c")),
    );
    let out = layout(&three, Rect::new(0., 0.5, 400., 862.5), &style, 2.);
    let frames: Vec<Rect> = out.panes.iter().map(|p| p.frame).collect();
    assert_eq!(
        frames,
        vec![
            Rect::new(0., 0.5, 400., 287.),
            Rect::new(0., 288.5, 400., 287.),
            Rect::new(0., 576.5, 400., 286.5),
        ]
    );
    assert_eq!(minimum_size(&three, &style), Size { width: 100., height: 242. });
}
