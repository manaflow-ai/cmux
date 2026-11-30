//! Parity tests for [`super::split_tree`], [`super::column_strip`] and [`super::row_stack`]: the Swift
//! `ColumnStripFitTests` cases and hand-checked frames from `SplitGeometry` and `RowStackGeometry`.

use super::column_strip;
use super::row_stack::{self, RowInput};
use super::split_tree::{self, PointerRatio, SplitStyle};
use super::wire;
use super::{Rect, Size, SplitAxis};
use crate::screen_layout::{Axis, Node};
use serde_json::json;

fn leaf(pane: &str) -> Node {
    Node::Leaf { pane: pane.into() }
}

fn split(id: &str, axis: Axis, ratio: f64, a: Node, b: Node) -> Node {
    Node::Split { split: id.into(), axis, ratio, a: Box::new(a), b: Box::new(b) }
}

// MARK: SplitGeometry

#[test]
fn single_leaf_fills_rect() {
    let rect = Rect::new(10., 20., 800., 600.);
    let layout = split_tree::layout(&leaf("p"), rect, &SplitStyle::default(), 2.);
    assert_eq!(layout.panes["p"], rect);
    assert!(layout.dividers.is_empty());
}

#[test]
fn horizontal_half_split() {
    let node = split("s", Axis::Horizontal, 0.5, leaf("a"), leaf("b"));
    let layout = split_tree::layout(&node, Rect::new(0., 0., 1001., 600.), &SplitStyle::default(), 2.);
    assert_eq!(layout.panes["a"], Rect::new(0., 0., 500., 600.));
    assert_eq!(layout.panes["b"], Rect::new(501., 0., 500., 600.));
    let d = &layout.dividers[0];
    assert_eq!(d.id, "s");
    assert_eq!(d.axis, SplitAxis::Horizontal);
    assert_eq!(d.frame, Rect::new(500., 0., 1., 600.));
    assert_eq!(d.minimum_a, 200.);
    assert_eq!(d.minimum_b, 200.);
    assert_eq!(d.container, Rect::new(0., 0., 1001., 600.));
    // The hit band centers on the line and spans the container.
    assert!((d.hit_frame.mid_x() - d.frame.mid_x()).abs() <= 0.5);
    assert_eq!(d.hit_frame.height(), 600.);
    assert!(d.hit_frame.width() >= 7.);
}

#[test]
fn vertical_split_clamps_to_minimums() {
    // Minimum pane height is 28 + 64 = 92; ratio 0.05 of 599 would be ~30.
    let node = split("s", Axis::Vertical, 0.05, leaf("a"), leaf("b"));
    let layout = split_tree::layout(&node, Rect::new(0., 0., 400., 600.), &SplitStyle::default(), 2.);
    assert_eq!(layout.panes["a"], Rect::new(0., 0., 400., 92.));
    assert_eq!(layout.panes["b"], Rect::new(0., 93., 400., 507.));
}

#[test]
fn too_small_shares_by_minimums() {
    // A is a chain of two panes (401 wide), B one pane (200): 300 available shares 401:200.
    let node = split(
        "outer",
        Axis::Horizontal,
        0.5,
        split("inner", Axis::Horizontal, 0.5, leaf("a"), leaf("b")),
        leaf("c"),
    );
    let style = SplitStyle::default();
    assert_eq!(split_tree::minimum_size(&node, &style), Size { width: 602., height: 92. });
    let extent = split_tree::first_extent(0.5, 300., 401., 200., 2.);
    assert_eq!(extent, (300. * 401. / 601. * 2.).round() / 2.);
    let layout = split_tree::layout(&node, Rect::new(0., 0., 301., 400.), &style, 2.);
    assert_eq!(layout.dividers[0].id, "outer");
    assert_eq!(layout.dividers[0].frame.min_x(), extent);
    assert_eq!(layout.dividers.len(), 2);
}

#[test]
fn first_extent_rounding_edges() {
    assert_eq!(split_tree::first_extent(0.5, 1000., 0., 0., 2.), 500.);
    assert_eq!(split_tree::first_extent(0.3333, 1000., 0., 0., 2.), 333.5);
    assert_eq!(split_tree::first_extent(0.3333, 1000., 0., 0., 1.), 333.);
    assert_eq!(split_tree::first_extent(0.9, 1000., 0., 200., 2.), 800.);
    assert_eq!(split_tree::first_extent(0.5, 0., 0., 0., 2.), 0.);
    assert_eq!(split_tree::first_extent(0.5, 100., 0., 0., 2.), 50.);
}

#[test]
fn ratio_for_pointer_clamps_and_snaps() {
    let base = PointerRatio {
        pointer: 500.,
        grab_offset: 0.,
        container: Rect::new(0., 0., 1001., 600.),
        axis: SplitAxis::Horizontal,
        style: SplitStyle::default(),
        minimum_a: None,
        minimum_b: None,
        snaps: vec![],
        snap_distance: 0.,
    };
    assert!((split_tree::ratio_for_pointer(&base) - 0.5).abs() < 1e-12);
    let far_left = PointerRatio { pointer: 10., ..base.clone() };
    assert!((split_tree::ratio_for_pointer(&far_left) - 0.2).abs() < 1e-12);
    let snapped = PointerRatio { pointer: 340., snaps: vec![0.5, 1. / 3.], snap_distance: 8., ..base.clone() };
    assert_eq!(split_tree::ratio_for_pointer(&snapped), 1. / 3.);
    let empty = PointerRatio { container: Rect::new(0., 0., 1., 600.), ..base.clone() };
    assert_eq!(split_tree::ratio_for_pointer(&empty), 0.5);
    let tiny = PointerRatio { minimum_a: Some(0.), minimum_b: Some(0.), pointer: 1., ..base };
    assert_eq!(split_tree::ratio_for_pointer(&tiny), split_tree::RATIO_MIN);
}

// MARK: ColumnStripGeometry (ColumnStripFitTests)

const VIEWPORTS: [f64; 6] = [600.5, 1000., 1200.25, 1279.75, 1437.5, 1919.75];

#[test]
fn equal_columns_fill_the_viewport() {
    for &vw in &VIEWPORTS {
        for scale in [1., 2.] {
            for n in 1..=6 {
                let widths = vec![1. / n as f64; n];
                let strip = column_strip::frames(&widths, Size { width: vw, height: 800. }, 8., scale, &[]);
                assert!((strip.content_width - vw).abs() < 0.001, "vw {vw} scale {scale} n {n}: {}", strip.content_width);
                assert!(column_strip::max_offset(strip.content_width, vw) < 0.001);
                let last = strip.frames.last().unwrap();
                assert!((last.max_x() - (vw - 8.)).abs() < 0.001);
            }
        }
    }
}

#[test]
fn two_full_columns_scroll() {
    for &vw in &VIEWPORTS {
        for scale in [1., 2.] {
            let strip = column_strip::frames(&[1., 1.], Size { width: vw, height: 800. }, 8., scale, &[]);
            let (a, b) = (strip.frames[0], strip.frames[1]);
            assert!((a.width() - b.width()).abs() <= 1., "vw {vw}: {} vs {}", a.width(), b.width());
            assert!(column_strip::max_offset(strip.content_width, vw) > vw / 2.);
        }
    }
}

#[test]
fn minimum_width_widens_and_stops_snapping() {
    let strip = column_strip::frames(&[0.1, 0.5], Size { width: 1000., height: 800. }, 8., 2., &[300., 0.]);
    assert_eq!(strip.frames[0].width(), 300.);
    assert_eq!(strip.frames[1].min_x(), 316.);
    // Ideal width of 0.5 is 488; widened, the second column keeps it instead of snapping to the edge.
    assert_eq!(strip.frames[1].width(), 488.);
    assert_eq!(strip.content_width, 812.);
    let capped = column_strip::frames(&[0.1], Size { width: 400., height: 800. }, 8., 2., &[1000.]);
    assert_eq!(capped.frames[0].width(), 384.);
}

#[test]
fn empty_strip_is_the_viewport() {
    let strip = column_strip::frames(&[], Size { width: 900., height: 800. }, 8., 2., &[]);
    assert!(strip.frames.is_empty());
    assert_eq!(strip.content_width, 900.);
    assert_eq!(column_strip::leading_column_index(&strip.frames, 0., 8.), None);
}

#[test]
fn width_round_trip() {
    for &vw in &VIEWPORTS {
        for f in [0.1, 0.25, 1. / 3., 0.5, 2. / 3., 1.] {
            let w = column_strip::pixel_width(f, vw, 8.);
            assert!((column_strip::fraction(w, vw, 8.) - f).abs() < 1e-9);
        }
    }
    assert_eq!(column_strip::fraction(5000., 1000., 8.), 1.);
    assert_eq!(column_strip::fraction(1., 1000., 8.), 0.1);
    assert_eq!(column_strip::fraction(100., 8., 8.), 0.5);
    assert_eq!(column_strip::pixel_width(0., 1000., 8.), 1.);
}

#[test]
fn snap_offsets_and_leading_column() {
    let strip = column_strip::frames(&[0.5, 0.5, 0.5], Size { width: 1000., height: 800. }, 8., 2., &[]);
    let max = column_strip::max_offset(strip.content_width, 1000.);
    let snaps = column_strip::snap_offsets(&strip.frames, strip.content_width, 1000., 8.);
    assert_eq!(snaps.first(), Some(&0.));
    assert_eq!(snaps.last(), Some(&max));
    assert!(snaps.windows(2).all(|w| w[1] - w[0] > 0.5));
    assert!(snaps.contains(&(strip.frames[1].min_x() - 8.)));
    assert_eq!(column_strip::leading_column_index(&strip.frames, 0., 8.), Some(0));
    assert_eq!(column_strip::leading_column_index(&strip.frames, strip.frames[1].min_x() - 8., 8.), Some(1));
    assert_eq!(column_strip::leading_column_index(&strip.frames, 1e6, 8.), Some(2));
    assert_eq!(column_strip::clamp(-5., strip.content_width, 1000.), 0.);
    assert_eq!(column_strip::clamp(1e6, strip.content_width, 1000.), max);
}

// MARK: RowStackGeometry

fn rows(heights: &[i64]) -> Vec<RowInput> {
    heights.iter().enumerate().map(|(i, &height)| RowInput { id: format!("r{i}"), height }).collect()
}

#[test]
fn rows_fill_the_column() {
    let frame = Rect::new(8., 8., 500., 808.);
    let stack = row_stack::compute(&rows(&[500, 500]), &[], frame, 8., false, 2.);
    assert_eq!(stack.rows[0].frame, Rect::new(8., 8., 500., 400.));
    assert_eq!(stack.rows[1].frame, Rect::new(8., 416., 500., 400.));
    assert_eq!(stack.content_height, 808.);
    assert!(!stack.scrolls());
    // Under 1000 the rows scale up to fill.
    let scaled = row_stack::compute(&rows(&[250, 250]), &[], frame, 8., false, 2.);
    assert_eq!(scaled.rows, stack.rows);
}

#[test]
fn rows_over_1000_scroll_unless_fits() {
    let frame = Rect::new(0., 0., 500., 992.);
    let stack = row_stack::compute(&rows(&[600, 600]), &[], frame, 8., false, 2.);
    assert_eq!(stack.rows[0].frame.height(), 592.);
    assert_eq!(stack.content_height, 592. * 2. + 8.);
    assert!(stack.scrolls());
    assert_eq!(stack.max_offset(), stack.content_height - 992.);
    let fits = row_stack::compute(&rows(&[600, 600]), &[], frame, 8., true, 2.);
    assert!(!fits.scrolls());
    assert_eq!(fits.rows[1].frame.max_y(), 992.);
}

#[test]
fn row_minimums_hold_unless_fits_cannot() {
    let frame = Rect::new(0., 0., 500., 400.);
    let stack = row_stack::compute(&rows(&[900, 100]), &[0., 120.], frame, 8., false, 2.);
    assert_eq!(stack.rows[1].frame.height(), 120.);
    assert!(stack.scrolls());
    let fits = row_stack::compute(&rows(&[500, 500]), &[300., 300.], frame, 8., true, 2.);
    assert_eq!(fits.rows[0].frame.height(), 196.);
    assert_eq!(fits.content_height, 400.);
}

#[test]
fn row_edges_center_on_gaps() {
    let stack = row_stack::compute(&rows(&[500, 500]), &[], Rect::new(8., 8., 500., 808.), 8., false, 2.);
    let edges = stack.edges(1., 8., 2.);
    assert_eq!(edges.len(), 1);
    assert_eq!((edges[0].upper.as_str(), edges[0].lower.as_str()), ("r0", "r1"));
    assert!((edges[0].hit_frame.mid_y() - 412.).abs() <= 0.5);
    assert_eq!(edges[0].hit_frame.min_x(), 8.);
    assert_eq!(edges[0].hit_frame.width(), 500.);
}

#[test]
fn row_permille_round_trip() {
    for p in [100, 250, 333, 500, 1000] {
        let h = row_stack::pixel_height(p as f64, 808., 8.);
        assert_eq!(row_stack::permille(h, 808., 8.), p);
    }
    assert_eq!(row_stack::permille(1., 808., 8.), 100);
    assert_eq!(row_stack::permille(1e6, 808., 8.), 1000);
    assert_eq!(row_stack::permille(5., -8., 8.), 1000);
}

// MARK: Wire

#[test]
fn wire_ops_answer() {
    let node = json!({"split": "s", "axis": "horizontal", "ratio": 0.5, "a": {"pane": "a"}, "b": {"pane": "b"}});
    let rect = json!({"x": 0., "y": 0., "w": 1001., "h": 600.});
    let layout = wire::call("layout_geometry_split_layout", json!({"node": node, "rect": rect})).unwrap();
    assert_eq!(layout["panes"]["b"]["x"], json!(501.));
    assert_eq!(layout["dividers"][0]["minimumA"], json!(200.));
    let min = wire::call("layout_geometry_split_minimum_size", json!({"node": node})).unwrap();
    assert_eq!(min["width"], json!(401.));
    let ratio = wire::call(
        "layout_geometry_split_ratio",
        json!({"pointer": 500., "container": rect, "axis": "horizontal"}),
    )
    .unwrap();
    assert_eq!(ratio, json!(0.5));
    let extent = wire::call(
        "layout_geometry_split_first_extent",
        json!({"ratio": 0.5, "available": 1000., "minimumA": 0., "minimumB": 0.}),
    )
    .unwrap();
    assert_eq!(extent, json!(500.));
    let strip = wire::call(
        "layout_geometry_column_frames",
        json!({"widths": [0.5, 0.5], "viewport": {"width": 1000., "height": 800.}, "gap": 8., "offset": 0.}),
    )
    .unwrap();
    assert_eq!(strip["contentWidth"], json!(1000.));
    assert_eq!(strip["leadingColumnIndex"], json!(0));
    let width = wire::call(
        "layout_geometry_column_width",
        json!({"fraction": 1., "pixelWidth": 984., "viewportWidth": 1000., "gap": 8.}),
    )
    .unwrap();
    assert_eq!(width, json!({"pixelWidth": 984., "fraction": 1.}));
    let stack = wire::call(
        "layout_geometry_row_stack",
        json!({"rows": [{"id": "a", "height": 500}, {"id": "b", "height": 500}],
               "frame": {"x": 0., "y": 0., "w": 500., "h": 808.}, "gap": 8.,
               "lineThickness": 1., "hitThickness": 8.}),
    )
    .unwrap();
    assert_eq!(stack["rows"][1]["frame"]["y"], json!(408.));
    assert_eq!(stack["edges"][0]["upper"], json!("a"));
    let height = wire::call(
        "layout_geometry_row_height",
        json!({"permille": 500., "pixelHeight": 400., "columnHeight": 808., "gap": 8.}),
    )
    .unwrap();
    assert_eq!(height, json!({"pixelHeight": 400., "permille": 500}));
}
