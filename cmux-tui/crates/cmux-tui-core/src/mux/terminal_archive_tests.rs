use super::*;

#[test]
fn plain_screen_bytes_draw_rows_without_control_characters() {
    assert_eq!(plain_screen_bytes("a\u{1b}b\nc"), b"\x1b[0m\x1b[H\x1b[2Jab\r\nc".to_vec());
}

#[cfg(unix)]
#[test]
fn capture_terminal_archives_caps_to_newest_max_archives_on_220_terminals() {
    use crate::mux::resource_content::without_crosscheck;
    use crate::mux::tests::workspace_close_cost::session;
    use rusqlite::params;

    const COUNT: usize = 220;
    let mux = without_crosscheck(|| session(COUNT));
    let (runtimes, ids): (Vec<Arc<Surface>>, Vec<String>) = mux.with_state(|state| {
        let mut rts = Vec::with_capacity(COUNT);
        let mut ids = Vec::with_capacity(COUNT);
        for ws in &state.workspaces {
            let pane = ws.screens[0].root.pane_ids_vec()[0];
            let surface_id = state.panes[&pane].tabs[0];
            let surface = state.surfaces[&surface_id].clone();
            let public_id = surface.terminal_public_id().unwrap().to_string();
            let runtime = state.terminal_catalog[surface.terminal_public_id().unwrap()].clone();
            rts.push(runtime);
            ids.push(public_id);
        }
        (rts, ids)
    });

    // Mark all 220 terminals except the last 10 as reopenable in `closed_groups` so we also prove
    // non-reopenable terminals at the tail do not displace reopenable ones from the newest 100.
    let reopenable_count = COUNT - 10;
    let tabs: Vec<Value> = ids[..reopenable_count]
        .iter()
        .map(|id| serde_json::json!({"kind": "terminal", "terminal_id": id}))
        .collect();
    let record = serde_json::json!({
        "id": "closed_bulk_220",
        "kind": "workspace",
        "members": [{"kind": "workspace", "screens": [{"tabs": tabs}]}],
    });
    mux.registry_connection
        .get()
        .execute(
            "INSERT INTO closed_groups(closed_id, kind, closed_at_ms, record_json)
             VALUES('closed_bulk_220', 'workspace', 1, ?1)",
            params![serde_json::to_string(&record).unwrap()],
        )
        .unwrap();

    let archives = mux.capture_terminal_archives(&runtimes);
    assert_eq!(archives.len(), MAX_ARCHIVES, "must capture at most MAX_ARCHIVES terminals");
    let captured_ids: Vec<&str> = archives.iter().map(|a| a.terminal_id.as_str()).collect();
    let expected_ids: Vec<&str> =
        ids[reopenable_count - MAX_ARCHIVES..reopenable_count].iter().map(String::as_str).collect();
    assert_eq!(
        captured_ids, expected_ids,
        "must capture the exact newest MAX_ARCHIVES reopenable terminals in slice order"
    );
}
