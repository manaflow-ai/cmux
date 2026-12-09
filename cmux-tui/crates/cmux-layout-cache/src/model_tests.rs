use super::*;

#[test]
fn unknown_fields_and_kinds_read() {
    let json = r#"{"version":1,"future":true,"windows":[{"id":"w","later":1,
            "panes":{"type":"leaf","pane_id":"p","kind":"hologram","frame":{"x":0,"y":0,"width":10,"height":10}}}]}"#;
    let c = LayoutCache::from_json(json).unwrap();
    assert_eq!(c.windows[0].panes.leaves()[0].kind, PaneKind::Other);
}

#[test]
fn a_malformed_tree_drops_only_its_window() {
    let json = r#"{"version":1,"windows":[
            {"id":"bad","panes":{"type":"split","axis":"h","fractions":[1],"children":[]}},
            {"id":"good"}]}"#;
    let c = LayoutCache::from_json(json).unwrap();
    assert_eq!(c.windows.iter().map(|w| w.id.as_str()).collect::<Vec<_>>(), ["good"]);
}

#[test]
fn wrong_version_is_none() {
    assert!(LayoutCache::from_json(r#"{"version":2}"#).is_none());
    assert!(LayoutCache::from_json(r#"{}"#).is_some());
    assert!(LayoutCache::from_json("nonsense").is_none());
}

#[test]
fn the_sidebar_keeps_rows_scroll_and_folds_across_a_write() {
    // A relaunch draws the sidebar from these: the row heights by id in order, the scroll, the open folds.
    let json = r#"{"version":1,"windows":[{"id":"w","sidebar":{"width":240,"scroll_y":312.5,
            "row_heights":[{"id":"a","height":28},{"id":"b","height":46}],"open_folds":["done|m:local||"]}}]}"#;
    let c = LayoutCache::from_json(json).unwrap();
    let again = LayoutCache::from_json(std::str::from_utf8(&c.content_bytes()).unwrap()).unwrap();
    let s = &again.windows[0].sidebar;
    assert_eq!(s.scroll_y, 312.5);
    assert_eq!(
        s.row_heights.iter().map(|r| (r.id.as_str(), r.height)).collect::<Vec<_>>(),
        [("a", 28.0), ("b", 46.0)]
    );
    assert_eq!(s.open_folds, ["done|m:local||"]);
}

#[test]
fn an_older_file_without_folds_reads_and_writes_none() {
    let c =
        LayoutCache::from_json(r#"{"version":1,"windows":[{"id":"w","sidebar":{"width":240}}]}"#)
            .unwrap();
    assert!(c.windows[0].sidebar.open_folds.is_empty());
    assert!(!String::from_utf8(c.content_bytes()).unwrap().contains("open_folds"));
}
