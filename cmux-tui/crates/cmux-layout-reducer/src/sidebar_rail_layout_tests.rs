//! Parity with `SidebarRailTests` (layout and compression), each number worked out from the Swift.

use super::*;

fn lay(groups: Vec<Vec<bool>>, top: f64, available: f64) -> Reply {
    respond(&Request { groups, top, available, metrics: Metrics::default() })
}

#[test]
fn ticks_follow_sidebar_order_with_a_gap_between_groups() {
    let l = lay(vec![vec![false, true], vec![], vec![false]], 40.0, 600.0);
    assert_eq!(l.scale, 1.0);
    let ys: Vec<f64> = l.ticks.iter().map(|t| t.y).collect();
    // A 6 pt pitch; the empty group adds no gap: one group gap (8) plus the pitch.
    assert_eq!(ys, [42.0, 48.0, 62.0]);
    assert_eq!(l.ticks.iter().map(|t| t.row_y).collect::<Vec<_>>(), [40.0, 46.0, 60.0]);
    assert!(l.ticks.iter().all(|t| t.width <= 6.0));
    assert!(l.ticks[1].width > l.ticks[0].width, "the selected tick is longer");
    assert_eq!(l.pitch, 6.0);
}

#[test]
fn too_many_marks_compress_into_the_rail_instead_of_scrolling() {
    let l = lay(vec![vec![false; 300]], 0.0, 600.0);
    assert_eq!(l.ticks.len(), 300);
    assert!(l.scale < 1.0);
    assert_eq!(l.pitch, 2.0);
    assert!(l.ticks.iter().all(|t| t.height >= 1.0));
    let last = l.ticks.last().expect("ticks");
    assert!(last.y + last.height <= 600.0);
    assert_eq!(l.ticks[10], Tick { y: 20.0, width: 4.0, height: 1.0, row_y: 20.0 });
}

#[test]
fn no_marks_or_no_room_lay_out_nothing() {
    let none = lay(vec![vec![], vec![]], 0.0, 600.0);
    assert!(none.ticks.is_empty());
    assert_eq!((none.scale, none.pitch), (1.0, 0.0));
    assert!(lay(vec![vec![false]], 0.0, 0.0).ticks.is_empty());
}

#[test]
fn the_wire_reads_camel_case_and_default_metrics() {
    let r: Request = serde_json::from_str(r#"{"groups":[[false,true]],"top":10,"available":400}"#)
        .expect("request");
    let reply = serde_json::to_value(respond(&r)).expect("reply");
    assert_eq!(reply["ticks"][1]["rowY"], 16.0);
    assert_eq!(reply["ticks"][1]["width"], 6.0);
}
