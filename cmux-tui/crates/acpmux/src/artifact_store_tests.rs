use super::*;

#[test]
fn create_version_and_persist_across_reload() {
    let dir = tempfile::tempdir().unwrap();
    let store = ArtifactStore::open(dir.path()).unwrap();

    let created = store
        .create(CreateArtifactInput {
            id: Some("perf_report".into()),
            session_id: "sess-1".into(),
            workspace_id: Some("ws-alpha".into()),
            title: Some("Latency Report".into()),
            kind: Some(ArtifactKind::Markdown),
            content: Some(b"# Report v1\n\np95 = 120ms".to_vec()),
            note: Some("initial draft".into()),
            ..Default::default()
        })
        .unwrap();

    assert_eq!(created.id, "perf_report");
    assert_eq!(created.version, 1);
    assert_eq!(created.kind, ArtifactKind::Markdown);
    assert_eq!(created.revisions.len(), 1);

    let updated = store
        .update(UpdateArtifactInput {
            id: "perf_report".into(),
            title: Some("Latency Report (Final)".into()),
            pinned: Some(true),
            content: Some(b"# Report v2\n\np95 = 42ms".to_vec()),
            note: Some("after optimization".into()),
            ..Default::default()
        })
        .unwrap();

    assert_eq!(updated.version, 2);
    assert!(updated.pinned);
    assert_eq!(updated.title, "Latency Report (Final)");
    assert_eq!(updated.revisions.len(), 2);

    // Re-open store from disk to prove durability across restarts.
    drop(store);
    let reopened = ArtifactStore::open(dir.path()).unwrap();

    let latest = reopened.get("perf_report", None).unwrap();
    assert_eq!(latest.version, 2);
    assert_eq!(latest.text.as_deref(), Some("# Report v2\n\np95 = 42ms"));
    assert!(latest.storage_path.as_ref().is_some_and(|p| p.exists()));

    let v1 = reopened.get("perf_report", Some(1)).unwrap();
    assert_eq!(v1.version, 1);
    assert_eq!(v1.text.as_deref(), Some("# Report v1\n\np95 = 120ms"));
    assert_ne!(latest.sha256, v1.sha256);

    assert!(reopened.get("perf_report", Some(99)).is_err());
}

#[test]
fn ingest_tmp_source_and_bundle_local_assets_survives_source_deletion() {
    let store_dir = tempfile::tempdir().unwrap();
    let scratch_dir = tempfile::tempdir().unwrap();
    let export_dir = tempfile::tempdir().unwrap();

    let png_bytes = vec![0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3, 4];
    let chart_path = scratch_dir.path().join("chart.png");
    std::fs::write(&chart_path, &png_bytes).unwrap();

    let report_path = scratch_dir.path().join("summary.md");
    let markdown = format!(
        "# Weekly Summary\n\nRelative: ![rel](chart.png)\nAbsolute: ![abs]({})\nExternal: ![ext](https://example.com/ok.png)\n",
        chart_path.display()
    );
    std::fs::write(&report_path, &markdown).unwrap();

    let store = ArtifactStore::open(store_dir.path()).unwrap();
    let record = store
        .create(CreateArtifactInput {
            session_id: "sess-tmp".into(),
            source_path: Some(report_path.clone()),
            ..Default::default()
        })
        .unwrap();

    assert_eq!(record.kind, ArtifactKind::Markdown);
    assert_eq!(record.title, "summary.md");
    assert_eq!(record.assets.len(), 2);

    // Delete the entire scratch directory (simulating `/tmp` cleanup).
    drop(scratch_dir);
    assert!(!report_path.exists());
    assert!(!chart_path.exists());

    // Artifact and its bundled images must still load and export cleanly.
    let loaded = store.get(&record.id, None).unwrap();
    let text = loaded.text.as_deref().unwrap();
    assert!(text.contains("./assets/chart.png"));
    assert!(text.contains("https://example.com/ok.png"));
    assert!(!text.contains(&chart_path.display().to_string()));

    let exported_file = export_dir.path().join("exported.md");
    let export = store.export(&record.id, &exported_file, None).unwrap();
    assert_eq!(export.version, 1);
    assert_eq!(export.bundled_assets.len(), 2);
    assert!(exported_file.exists());
    for asset_out in &export.bundled_assets {
        let bytes = std::fs::read(asset_out).unwrap();
        assert_eq!(bytes, png_bytes);
    }
}

#[test]
fn filters_by_session_workspace_kind_pinned_and_query() {
    let store = ArtifactStore::memory();

    store
        .create(CreateArtifactInput {
            id: Some("a1".into()),
            session_id: "sess-a".into(),
            workspace_id: Some("ws-1".into()),
            title: Some("Architecture Plan".into()),
            kind: Some(ArtifactKind::Markdown),
            pinned: true,
            content: Some(b"# Plan".to_vec()),
            ..Default::default()
        })
        .unwrap();
    store
        .create(CreateArtifactInput {
            id: Some("a2".into()),
            session_id: "sess-a".into(),
            workspace_id: Some("ws-1".into()),
            title: Some("Interactive Chart".into()),
            kind: Some(ArtifactKind::React),
            content: Some(b"export default function App() { return <div/>; }".to_vec()),
            ..Default::default()
        })
        .unwrap();
    store
        .create(CreateArtifactInput {
            id: Some("b1".into()),
            session_id: "sess-b".into(),
            workspace_id: Some("ws-2".into()),
            title: Some("API Schema".into()),
            kind: Some(ArtifactKind::Json),
            content: Some(br#"{"ok":true}"#.to_vec()),
            ..Default::default()
        })
        .unwrap();

    let sess_a = store
        .list(&ListArtifactsFilter { session_id: Some("sess-a".into()), ..Default::default() })
        .unwrap();
    assert_eq!(sess_a.len(), 2);

    let pinned =
        store.list(&ListArtifactsFilter { pinned: Some(true), ..Default::default() }).unwrap();
    assert_eq!(pinned.len(), 1);
    assert_eq!(pinned[0].id, "a1");

    let react_only = store
        .list(&ListArtifactsFilter { kind: Some(ArtifactKind::React), ..Default::default() })
        .unwrap();
    assert_eq!(react_only.len(), 1);
    assert_eq!(react_only[0].id, "a2");

    let queried = store
        .list(&ListArtifactsFilter { query: Some("schema".into()), ..Default::default() })
        .unwrap();
    assert_eq!(queried.len(), 1);
    assert_eq!(queried[0].id, "b1");

    assert!(store.delete("a2").unwrap());
    assert!(!store.delete("a2").unwrap());
    assert_eq!(store.list(&ListArtifactsFilter::default()).unwrap().len(), 2);
}

#[test]
fn rejects_traversal_ids_and_unsafe_export_paths() {
    let dir = tempfile::tempdir().unwrap();
    let store = ArtifactStore::open(dir.path()).unwrap();

    for bad_id in ["", "..", "../escape", "a/b", "a\\b", ".hidden", "has space"] {
        assert!(validate_artifact_id(bad_id).is_err(), "expected `{bad_id}` to fail");
        let err = store.create(CreateArtifactInput {
            id: Some(bad_id.into()),
            session_id: "sess-1".into(),
            content: Some(b"hi".to_vec()),
            ..Default::default()
        });
        assert!(err.is_err(), "create should reject `{bad_id}`");
    }

    let ok = store
        .create(CreateArtifactInput {
            id: Some("safe-id_1".into()),
            session_id: "sess-1".into(),
            kind: Some(ArtifactKind::Html),
            content: Some(b"<h1>Hello</h1>".to_vec()),
            ..Default::default()
        })
        .unwrap();

    let bad_dest = dir.path().join("sub").join("..").join("escape.html");
    assert!(store.export(&ok.id, &bad_dest, None).is_err());

    #[cfg(unix)]
    {
        let out_dir = tempfile::tempdir().unwrap();
        let target = out_dir.path().join("real.html");
        std::fs::write(&target, b"original").unwrap();
        let link = out_dir.path().join("link.html");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        assert!(store.export(&ok.id, &link, None).is_err());
        assert_eq!(std::fs::read(&target).unwrap(), b"original");
    }
}
