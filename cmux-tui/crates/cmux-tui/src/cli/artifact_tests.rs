use super::*;

fn words(list: &[&str]) -> Vec<String> {
    list.iter().map(|s| (*s).to_owned()).collect()
}

#[test]
fn parses_create_list_show_export_open_delete() {
    let cwd = Path::new("/tmp");
    let create = parse_action(
        "create",
        &words(&[
            "--content",
            "# Hello",
            "--title",
            "Greeting",
            "--kind",
            "markdown",
            "--session",
            "sess-42",
            "--pin",
        ]),
        cwd,
    )
    .unwrap();
    match create {
        Action::Create { input, .. } => {
            assert_eq!(input.session_id, "sess-42");
            assert_eq!(input.title.as_deref(), Some("Greeting"));
            assert_eq!(input.kind, Some(ArtifactKind::Markdown));
            assert!(input.pinned);
            assert_eq!(input.content.as_deref(), Some(b"# Hello".as_slice()));
        }
        other => panic!("unexpected action: {other:?}"),
    }

    let list = parse_action(
        "list",
        &words(&["--session", "sess-42", "--kind", "react", "--pinned", "--limit", "5"]),
        cwd,
    )
    .unwrap();
    match list {
        Action::List { filter, .. } => {
            assert_eq!(filter.session_id.as_deref(), Some("sess-42"));
            assert_eq!(filter.kind, Some(ArtifactKind::React));
            assert_eq!(filter.pinned, Some(true));
            assert_eq!(filter.limit, Some(5));
        }
        other => panic!("unexpected action: {other:?}"),
    }

    let show = parse_action("show", &words(&["art_1", "--version", "v2", "--meta"]), cwd).unwrap();
    assert_eq!(
        show,
        Action::Show { id: "art_1".into(), version: Some(2), meta_only: true, store_dir: None }
    );

    let export = parse_action("export", &words(&["art_1", "--out", "out.md"]), cwd).unwrap();
    assert_eq!(
        export,
        Action::Export {
            id: "art_1".into(),
            out: PathBuf::from("/tmp/out.md"),
            version: None,
            store_dir: None
        }
    );

    let open = parse_action("open", &words(&["art_1", "--version", "1"]), cwd).unwrap();
    assert_eq!(open, Action::Open { id: "art_1".into(), version: Some(1), store_dir: None });

    let del = parse_action("delete", &words(&["art_1"]), cwd).unwrap();
    assert_eq!(del, Action::Delete { id: "art_1".into(), store_dir: None });
}

#[test]
fn cli_round_trip_create_update_export_and_delete() {
    let store_dir = tempfile::tempdir().unwrap();
    let export_dir = tempfile::tempdir().unwrap();
    let store_arg = store_dir.path().display().to_string();
    let out_file = export_dir.path().join("exported.html");

    let code = run_if_requested(&words(&[
        "--json",
        "artifact",
        "create",
        "--id",
        "demo_ui",
        "--session",
        "sess-cli",
        "--title",
        "Interactive Demo",
        "--kind",
        "html",
        "--content",
        "<h1>v1</h1>",
        "--store-dir",
        &store_arg,
    ]));
    assert_eq!(code, Some(0));

    let code = run_if_requested(&words(&[
        "artifact",
        "update",
        "demo_ui",
        "--content",
        "<h1>v2</h1>",
        "--pin",
        "--store-dir",
        &store_arg,
    ]));
    assert_eq!(code, Some(0));

    let code = run_if_requested(&words(&[
        "artifact",
        "export",
        "demo_ui",
        "--out",
        &out_file.display().to_string(),
        "--store-dir",
        &store_arg,
    ]));
    assert_eq!(code, Some(0));
    assert_eq!(std::fs::read_to_string(&out_file).unwrap(), "<h1>v2</h1>");

    // A preview exported by an earlier CLI is a file, not a directory.
    let old = store_dir.path().join("opened/demo_ui-vlatest");
    std::fs::create_dir_all(store_dir.path().join("opened")).unwrap();
    std::fs::write(&old, "<h1>v1</h1>").unwrap();
    for _ in 0..2 {
        let open = words(&["--json", "artifact", "open", "demo_ui", "--store-dir", &store_arg]);
        assert_eq!(run_if_requested(&open), Some(0));
        let preview = store_dir.path().join("previews/demo_ui-vlatest/demo_ui-v2.html");
        assert_eq!(std::fs::read_to_string(preview).unwrap(), "<h1>v2</h1>");
    }
    assert_eq!(std::fs::read_to_string(old).unwrap(), "<h1>v1</h1>");

    let code =
        run_if_requested(&words(&["artifact", "delete", "demo_ui", "--store-dir", &store_arg]));
    assert_eq!(code, Some(0));
}

#[test]
fn ignores_other_scopes() {
    assert_eq!(run_if_requested(&words(&["video", "open", "a.mp4"])), None);
}
