use super::*;

/// `tab-color-v1`: a tab_state table from an older build gains the color column (twice is a no-op);
/// a color alone keeps the tab's row, a clear deletes the emptied row, and a value that is no palette
/// token or `#RRGGBB[AA]` is refused before it is written.
#[test]
fn a_tab_color_column_is_added_kept_alone_and_cleared() {
    let mut connection = Connection::open_in_memory().unwrap();
    connection
        .execute_batch(
            "CREATE TABLE tab_state (tab_id TEXT PRIMARY KEY NOT NULL, zoom REAL,
                   back_json TEXT, forward_json TEXT, icon TEXT, emulation_json TEXT);",
        )
        .unwrap();
    for _ in 0..2 {
        let transaction = connection.transaction().unwrap();
        add_tab_marked_unread_column(&transaction).unwrap();
        add_tab_attention_column(&transaction).unwrap();
        add_tab_color_column(&transaction).unwrap();
        transaction.commit().unwrap();
    }
    let color = |connection: &Connection| -> Option<String> {
        connection
            .query_row("SELECT color FROM tab_state WHERE tab_id = 'tab_a'", [], |row| row.get(0))
            .optional()
            .unwrap()
            .flatten()
    };
    let set = TabStateUpdate { color: Some(Some("purple".into())), ..Default::default() };
    set.validate().unwrap();
    let transaction = connection.transaction().unwrap();
    update_tab_state(&transaction, "tab_a", &set).unwrap();
    transaction.commit().unwrap();
    assert_eq!(color(&connection).as_deref(), Some("purple"));

    let clear = TabStateUpdate { color: Some(None), ..Default::default() };
    let transaction = connection.transaction().unwrap();
    update_tab_state(&transaction, "tab_a", &clear).unwrap();
    transaction.commit().unwrap();
    let rows: i64 =
        connection.query_row("SELECT COUNT(*) FROM tab_state", [], |row| row.get(0)).unwrap();
    assert_eq!(rows, 0, "a cleared color leaves no empty row");

    for bad in ["Purple", "#12345", "red;", ""] {
        let update = TabStateUpdate { color: Some(Some(bad.into())), ..Default::default() };
        assert!(update.validate().is_err(), "{bad:?} must be refused");
    }
    assert!(
        TabStateUpdate { color: Some(Some("#7C3AED".into())), ..Default::default() }
            .validate()
            .is_ok()
    );
}
