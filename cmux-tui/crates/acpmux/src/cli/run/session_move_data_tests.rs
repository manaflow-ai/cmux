use super::*;

#[test]
fn registration_requires_disjoint_plain_owned_directories() {
    for bad in [
        r#"["/tmp/cache"]"#,
        r#"["../cache"]"#,
        r#"["cache/../other"]"#,
        r#"["cache//other"]"#,
        r#"["cache/./other"]"#,
        r#"["cache/"]"#,
        r#"["cache", "cache/child"]"#,
        r#"["a", "a-b", "a/c"]"#,
        r#"["cache", "cache"]"#,
        r#"[".git"]"#,
        r#"["build/.git/objects"]"#,
        r#"[".aws"]"#,
        r#"["cache/.env"]"#,
        r#"["cache/private.key"]"#,
        r#"[""]"#,
    ] {
        assert!(parse_manifest(bad.as_bytes()).is_err(), "accepted {bad}");
    }
    assert_eq!(
        parse_manifest(br#"["target", "node_modules", "cache/rust"]"#).unwrap(),
        ["cache/rust", "node_modules", "target"]
    );
}

#[tokio::test]
async fn missing_registration_leaves_a_move_unchanged() {
    let source = tempfile::tempdir().unwrap();
    let top = std::fs::canonicalize(source.path()).unwrap();
    assert!(precopy(None, "", &top).await.unwrap().is_none());
}

#[cfg(unix)]
#[tokio::test]
async fn registered_data_rejects_symlink_ancestors_and_secret_files() {
    use std::os::unix::fs::symlink;
    let source = tempfile::tempdir().unwrap();
    let outside = tempfile::tempdir().unwrap();
    symlink(outside.path(), source.path().join("cache")).unwrap();
    let roots = vec!["cache".to_owned()];
    assert!(validate(None, source.path().to_str().unwrap(), &roots).await.is_err());

    std::fs::create_dir(source.path().join("target")).unwrap();
    std::fs::write(source.path().join("target/.env"), "secret").unwrap();
    let roots = vec!["target".to_owned()];
    assert!(validate(None, source.path().to_str().unwrap(), &roots).await.is_err());
}

#[tokio::test]
async fn live_data_is_delta_copied_installed_and_source_retained() {
    // This test exercises real rsync endpoints locally; production uses the same endpoints
    // through ssh. A missing rsync is a failure, because the move requires it at both ends.
    let source = tempfile::tempdir().unwrap();
    let target = tempfile::tempdir().unwrap();
    let top = std::fs::canonicalize(source.path()).unwrap();
    let there = std::fs::canonicalize(target.path()).unwrap();
    std::fs::create_dir_all(top.join(".cmux")).unwrap();
    std::fs::create_dir_all(top.join("target/nested")).unwrap();
    std::fs::write(top.join(MANIFEST), br#"["target"]"#).unwrap();
    std::fs::write(top.join("target/nested/keep"), vec![b'x'; 1 << 20]).unwrap();
    std::fs::write(top.join("target/delete"), "old").unwrap();
    std::fs::write(top.join("target/unchanged"), vec![b'z'; 16 << 20]).unwrap();
    let started = std::time::Instant::now();
    let mut data = precopy(None, "", &top).await.unwrap().unwrap();
    let precopy_ms = started.elapsed().as_millis();
    std::fs::write(top.join("target/nested/keep"), vec![b'y'; 1 << 20]).unwrap();
    std::fs::remove_file(top.join("target/delete")).unwrap();
    std::fs::write(top.join("target/new"), "new after precopy").unwrap();
    let frozen = std::time::Instant::now();
    data.finish(None, "", &top, &there).await.unwrap();
    eprintln!(
        "LANEDATA copied={} delta={} precopy_ms={} frozen_ms={} payload_bytes={}",
        data.bytes_copied,
        data.bytes_delta,
        precopy_ms,
        frozen.elapsed().as_millis(),
        17 << 20
    );
    assert!(data.bytes_delta < data.bytes_copied / 4);
    assert_eq!(std::fs::read(there.join("target/nested/keep")).unwrap(), vec![b'y'; 1 << 20]);
    assert_eq!(std::fs::read(there.join("target/new")).unwrap(), b"new after precopy");
    assert!(!there.join("target/delete").exists());
    assert!(top.join("target/new").exists(), "source data is retained for rollback");
    assert!(data.bytes_copied > 0 && data.bytes_delta > 0);
    assert!(!Path::new(&data.stage).exists(), "owned staging directory was reclaimed");
}

#[tokio::test]
async fn changed_registration_and_existing_destination_abort_without_replacing_data() {
    let source = tempfile::tempdir().unwrap();
    let target = tempfile::tempdir().unwrap();
    let top = std::fs::canonicalize(source.path()).unwrap();
    let there = std::fs::canonicalize(target.path()).unwrap();
    std::fs::create_dir_all(top.join(".cmux")).unwrap();
    std::fs::create_dir_all(top.join("target")).unwrap();
    std::fs::write(top.join(MANIFEST), br#"["target"]"#).unwrap();
    std::fs::write(top.join("target/sentinel"), "source").unwrap();
    let mut data = precopy(None, "", &top).await.unwrap().unwrap();
    std::fs::write(top.join(MANIFEST), b"[]").unwrap();
    assert!(data.finish(None, "", &top, &there).await.is_err());
    std::fs::write(top.join(MANIFEST), br#"["target"]"#).unwrap();
    std::fs::create_dir(there.join("target")).unwrap();
    std::fs::write(there.join("target/sentinel"), "existing").unwrap();
    assert!(data.finish(None, "", &top, &there).await.is_err());
    assert_eq!(std::fs::read(there.join("target/sentinel")).unwrap(), b"existing");
    assert_eq!(std::fs::read(top.join("target/sentinel")).unwrap(), b"source");
    data.cleanup("").await.unwrap();
}
