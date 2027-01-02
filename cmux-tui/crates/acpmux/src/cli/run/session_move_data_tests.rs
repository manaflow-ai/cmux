use super::*;

#[cfg(unix)]
#[tokio::test]
async fn stage_creation_returns_a_physical_path_through_a_linked_parent() {
    use std::os::unix::fs::{PermissionsExt as _, symlink};
    let base = tempfile::tempdir().unwrap();
    let physical = std::fs::canonicalize(base.path()).unwrap();
    std::fs::create_dir(physical.join("real")).unwrap();
    symlink(physical.join("real"), physical.join("alias")).unwrap();
    let mut cmd = command(None, CREATE_STAGE_SCRIPT).unwrap();
    cmd.env("ACPMUX_MOVE_STAGE_DIR", physical.join("alias/stages"));
    let out = tokio::time::timeout(Duration::from_secs(10), cmd.output()).await.unwrap().unwrap();
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    let stage = String::from_utf8(out.stdout).unwrap();
    let stage = Path::new(stage.trim_end());
    assert_eq!(stage.parent(), Some(physical.join("real/stages").as_path()));
    assert_eq!(std::fs::canonicalize(stage).unwrap(), stage);
    assert_eq!(std::fs::metadata(stage).unwrap().permissions().mode() & 0o777, 0o700);
    // The physical path is accepted by the same no-follow descriptor walk used at install.
    let script = format!(
        "python3 -c {} {} {}",
        quote(CHECKOUT_STAGE_SCRIPT),
        quote(physical.to_str().unwrap()),
        quote(stage.to_str().unwrap())
    );
    assert!(output(None, &script).await.unwrap().is_empty());
    assert_eq!(std::fs::read_dir(stage).unwrap().count(), 0);
    std::fs::remove_dir(stage).unwrap();
}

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

#[cfg(unix)]
#[tokio::test]
async fn registered_data_rejects_fifos_and_sockets_without_reading_them() {
    use std::os::unix::net::UnixListener;
    let source = tempfile::tempdir().unwrap();
    let top = std::fs::canonicalize(source.path()).unwrap();
    std::fs::create_dir(top.join("cache")).unwrap();
    let roots = vec!["cache".to_owned()];
    let fifo = top.join("cache/pipe");
    assert!(std::process::Command::new("mkfifo").arg(&fifo).status().unwrap().success());
    let error = validate(None, top.to_str().unwrap(), &roots).await.unwrap_err();
    assert!(error.to_string().contains("unsupported file type"), "{error:#}");
    std::fs::remove_file(fifo).unwrap();
    let socket = top.join("cache/socket");
    let _listener = UnixListener::bind(&socket).unwrap();
    let error = validate(None, top.to_str().unwrap(), &roots).await.unwrap_err();
    assert!(error.to_string().contains("unsupported file type"), "{error:#}");
}

#[cfg(unix)]
#[tokio::test]
async fn atomic_publication_creates_roots_and_refuses_existing_or_symlinked_destinations() {
    use std::os::unix::fs::symlink;
    let target = tempfile::tempdir().unwrap();
    let stage = tempfile::tempdir().unwrap();
    let top = std::fs::canonicalize(target.path()).unwrap();
    let staged = std::fs::canonicalize(stage.path()).unwrap();
    let roots = vec!["nested/cache".to_owned()];
    std::fs::create_dir(staged.join("0")).unwrap();
    std::fs::write(staged.join("0/sentinel"), "owned").unwrap();
    output(None, &install_script(top.to_str().unwrap(), staged.to_str().unwrap(), &roots).unwrap())
        .await
        .unwrap();
    assert_eq!(std::fs::read(top.join("nested/cache/sentinel")).unwrap(), b"owned");
    assert!(!staged.join("0").exists());

    std::fs::create_dir(staged.join("0")).unwrap();
    std::fs::write(staged.join("0/sentinel"), "replacement").unwrap();
    assert!(
        output(
            None,
            &install_script(top.to_str().unwrap(), staged.to_str().unwrap(), &roots).unwrap()
        )
        .await
        .is_err()
    );
    assert_eq!(std::fs::read(top.join("nested/cache/sentinel")).unwrap(), b"owned");
    assert_eq!(std::fs::read(staged.join("0/sentinel")).unwrap(), b"replacement");
    assert!(!top.join("nested/cache/0").exists());

    let outside = tempfile::tempdir().unwrap();
    symlink(outside.path(), top.join("alias")).unwrap();
    let roots = vec!["alias/cache".to_owned()];
    assert!(
        output(
            None,
            &install_script(top.to_str().unwrap(), staged.to_str().unwrap(), &roots).unwrap()
        )
        .await
        .is_err()
    );
    assert!(!outside.path().join("cache").exists());
    assert!(staged.join("0/sentinel").exists());
}

#[tokio::test]
async fn a_failed_rsync_endpoint_ends_without_waiting_for_the_copy_bound() {
    let source = tempfile::tempdir().unwrap();
    let target = tempfile::tempdir().unwrap();
    let top = std::fs::canonicalize(source.path()).unwrap();
    let there = std::fs::canonicalize(target.path()).unwrap();
    std::fs::write(top.join("payload"), "keep the source intact").unwrap();
    std::fs::write(there.join("occupied"), "not a directory").unwrap();
    for (from, to) in [(top.join("missing"), there.clone()), (top.clone(), there.join("occupied"))]
    {
        let error = tokio::time::timeout(
            Duration::from_secs(10),
            copy(None, "", from.to_str().unwrap(), to.to_str().unwrap(), None),
        )
        .await
        .expect("a failed endpoint closes the relay promptly")
        .expect_err("invalid sender or receiver must fail");
        assert!(!error.to_string().contains("timed out"), "{error:#}");
    }
    assert_eq!(std::fs::read(top.join("payload")).unwrap(), b"keep the source intact");
    assert_eq!(std::fs::read(there.join("occupied")).unwrap(), b"not a directory");
}

#[cfg(unix)]
#[tokio::test]
async fn equal_device_ids_do_not_hide_a_cross_mount_rename() {
    use std::os::unix::fs::MetadataExt as _;
    let base = tempfile::tempdir().unwrap();
    let top = std::fs::canonicalize(base.path()).unwrap();
    let stage = top.join("precopy");
    let checkout = top.join("checkout");
    std::fs::create_dir(&stage).unwrap();
    std::fs::create_dir(&checkout).unwrap();
    assert_eq!(
        std::fs::metadata(&stage).unwrap().dev(),
        std::fs::metadata(&checkout).unwrap().dev()
    );
    for rejected in [false, true] {
        // Inject the kernel's bind-mount EXDEV while keeping real equal-device FDs.
        let fault = if rejected {
            "import errno, os\ndef cross_mount(*args, **kwargs):\n raise OSError(errno.EXDEV, 'injected cross-mount rename')\nos.rename = cross_mount\n"
        } else {
            ""
        };
        let script = format!(
            "python3 -c {} {} {}",
            quote(&format!("{fault}{CHECKOUT_STAGE_SCRIPT}")),
            quote(checkout.to_str().unwrap()),
            quote(stage.to_str().unwrap())
        );
        let bytes = output(None, &script).await.unwrap();
        let reserved = String::from_utf8(bytes).unwrap().trim_end().to_owned();
        assert_eq!(std::fs::read_dir(&stage).unwrap().count(), 0, "probe is reclaimed");
        if rejected {
            let reserved = Path::new(&reserved);
            assert_eq!(reserved.parent(), Some(checkout.as_path()));
            assert!(reserved.is_dir(), "EXDEV reserves a checkout-local stage");
            std::fs::remove_dir(reserved).unwrap();
        } else {
            assert!(reserved.is_empty(), "successful probe reuses the original stage");
        }
        assert_eq!(std::fs::read_dir(&checkout).unwrap().count(), 0);
    }
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn cross_filesystem_publication_reclaims_both_stages_and_preserves_links_and_modes() {
    use std::os::unix::fs::{PermissionsExt as _, symlink};
    let source = tempfile::tempdir().unwrap();
    let target =
        tempfile::tempdir_in("/dev/shm").expect("Linux fixture requires shared memory tmpfs");
    let top = std::fs::canonicalize(source.path()).unwrap();
    let there = std::fs::canonicalize(target.path()).unwrap();
    std::fs::create_dir_all(top.join(".cmux")).unwrap();
    std::fs::write(top.join(MANIFEST), br#"["payload"]"#).unwrap();
    std::fs::create_dir(top.join("payload")).unwrap();
    std::fs::write(top.join("payload/executable"), b"carried across devices").unwrap();
    std::fs::set_permissions(
        top.join("payload/executable"),
        std::fs::Permissions::from_mode(0o751),
    )
    .unwrap();
    symlink("executable", top.join("payload/link")).unwrap();
    let mut data = precopy(None, "", &top).await.unwrap().unwrap();
    use std::os::unix::fs::MetadataExt as _;
    assert_ne!(
        std::fs::metadata(&data.stage).unwrap().dev(),
        std::fs::metadata(&there).unwrap().dev(),
        "fixture must exercise a real cross-filesystem publication"
    );
    let original_stage = data.stage.clone();
    data.finish(None, "", &top, &there).await.unwrap();
    assert!(!data.extra_stages.is_empty(), "a destination-local reservation was used");
    assert_eq!(std::fs::read(there.join("payload/executable")).unwrap(), b"carried across devices");
    assert_eq!(
        std::fs::metadata(there.join("payload/executable")).unwrap().permissions().mode() & 0o777,
        0o751
    );
    assert_eq!(std::fs::read_link(there.join("payload/link")).unwrap(), Path::new("executable"));
    assert!(!Path::new(&original_stage).exists());
    assert!(!Path::new(&data.stage).exists());
    assert_eq!(
        std::fs::read_dir(&there).unwrap().count(),
        1,
        "no private stage remains in destination readback"
    );
    assert!(top.join("payload/executable").exists(), "source remains until caller retirement");
}

#[cfg(unix)]
#[tokio::test]
async fn destination_local_copy_disconnect_reaps_rsync_and_its_descendants() {
    use std::os::unix::fs::PermissionsExt as _;
    use tokio::io::AsyncBufReadExt as _;
    let bin = tempfile::tempdir().unwrap();
    let fake = bin.path().join("rsync");
    std::fs::write(&fake, "#!/bin/sh\nprintf 'ready\\n'\nsleep 30 &\nwait\n").unwrap();
    std::fs::set_permissions(&fake, std::fs::Permissions::from_mode(0o755)).unwrap();
    let script =
        format!("python3 -c {} /unused-source /unused-target 30 1", quote(LOCAL_COPY_SCRIPT));
    let mut cmd = command(None, &script).unwrap();
    cmd.env("PATH", format!("{}:{}", bin.path().display(), std::env::var("PATH").unwrap()))
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped());
    let mut endpoint = Endpoint::spawn(cmd, None).unwrap();
    let control = endpoint.child.stdin.take().unwrap();
    let mut stdout = BufReader::new(endpoint.child.stderr.take().unwrap());
    let mut line = String::new();
    tokio::time::timeout(Duration::from_secs(3), stdout.read_line(&mut line))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(line, "ready\n");
    drop(control);
    let status = tokio::time::timeout(Duration::from_secs(3), endpoint.child.wait())
        .await
        .expect("disconnect must end the supervisor promptly")
        .unwrap();
    assert!(!status.success());
    line.clear();
    use tokio::io::AsyncReadExt as _;
    let mut tail = Vec::new();
    let eof = tokio::time::timeout(Duration::from_secs(3), stdout.read_to_end(&mut tail)).await;
    assert!(
        eof.is_ok(),
        "no descendant may retain the output pipe: supervisor {status}, stderr {}",
        String::from_utf8_lossy(&tail)
    );
    eof.unwrap().unwrap();
}

#[cfg(unix)]
#[tokio::test]
async fn cancelling_destination_local_copy_reaps_rsync_and_its_descendants() {
    use std::os::unix::fs::PermissionsExt as _;
    use tokio::io::AsyncBufReadExt as _;
    let bin = tempfile::tempdir().unwrap();
    let fake = bin.path().join("rsync");
    std::fs::write(&fake, "#!/bin/sh\nprintf 'ready\\n'\nsleep 30 &\nwait\n").unwrap();
    std::fs::set_permissions(&fake, std::fs::Permissions::from_mode(0o755)).unwrap();
    let script =
        format!("python3 -c {} /unused-source /unused-target 30 0", quote(LOCAL_COPY_SCRIPT));
    let mut cmd = command(None, &script).unwrap();
    cmd.env("PATH", format!("{}:{}", bin.path().display(), std::env::var("PATH").unwrap()))
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped());
    let mut endpoint = Endpoint::spawn(cmd, None).unwrap();
    let _control = endpoint.child.stdin.take().unwrap();
    let mut stdout = BufReader::new(endpoint.child.stderr.take().unwrap());
    let mut line = String::new();
    tokio::time::timeout(Duration::from_secs(3), stdout.read_line(&mut line))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(line, "ready\n");
    drop(endpoint);
    line.clear();
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(3), stdout.read_line(&mut line))
            .await
            .expect("cancellation cannot leave rsync or descendants writing")
            .unwrap(),
        0
    );
}

#[cfg(unix)]
#[test]
fn bridge_cleanup_preserves_unexpected_files_and_symlink_targets() {
    use std::os::unix::fs::symlink;
    let parent = tempfile::tempdir().unwrap();
    let outside = parent.path().join("outside");
    std::fs::write(&outside, b"keep outside").unwrap();
    let path = parent.path().join("bridge");
    let bridge = LocalBridge::create(&path).unwrap();
    std::fs::write(path.join("from-source"), b"unexpected file").unwrap();
    symlink(&outside, path.join("to-source")).unwrap();
    drop(bridge);
    assert_eq!(std::fs::read(path.join("from-source")).unwrap(), b"unexpected file");
    assert!(path.join("to-source").symlink_metadata().unwrap().file_type().is_symlink());
    assert_eq!(std::fs::read(outside).unwrap(), b"keep outside");
}

#[cfg(unix)]
#[tokio::test]
async fn copy_accepts_source_and_bridge_paths_with_spaces_and_apostrophes() {
    // The sender exits first; completion must not wait for the client to close stdin.
    let source = tempfile::Builder::new().prefix("source with ' quote ").tempdir().unwrap();
    let target = tempfile::Builder::new().prefix("target with ' quote ").tempdir().unwrap();
    let from = std::fs::canonicalize(source.path()).unwrap();
    let parent = std::fs::canonicalize(target.path()).unwrap();
    let to = parent.join("destination with ' quote");
    std::fs::create_dir(&to).unwrap();
    std::fs::write(from.join("payload"), b"quoted paths").unwrap();
    tokio::time::timeout(
        Duration::from_secs(10),
        copy(None, "", from.to_str().unwrap(), to.to_str().unwrap(), None),
    )
    .await
    .expect("quoted-path fixture is bounded")
    .unwrap();
    assert_eq!(std::fs::read(to.join("payload")).unwrap(), b"quoted paths");
    assert_eq!(std::fs::read_dir(parent).unwrap().count(), 1, "bridge was reclaimed");
}

/// `DisableFileTransfer`: a chat's lane data stays here. The policy is the process's, so the test
/// runs itself again with it.
#[cfg(unix)]
#[tokio::test]
async fn lane_data_is_not_copied_while_file_transfer_is_off() {
    const POLICY: &str = "CMUX_NEXT_MANAGED_PREFS_FILE";
    const CHILD: &str = "ACPMUX_TEST_POLICY_CHILD";
    let source = tempfile::tempdir().unwrap();
    let top = std::fs::canonicalize(source.path()).unwrap();
    if std::env::var_os(CHILD).is_none() {
        let policy = top.join("managed");
        let text = if cfg!(target_os = "macos") {
            "<plist version=\"1.0\"><dict><key>DisableFileTransfer</key><true/></dict></plist>"
        } else {
            r#"{"DisableFileTransfer": true}"#
        };
        std::fs::write(&policy, text).unwrap();
        let ran = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["lane_data_is_not_copied_while_file_transfer_is_off", "--nocapture"])
            .env(CHILD, "1")
            .env(POLICY, &policy)
            .output()
            .unwrap();
        let said = String::from_utf8_lossy(&ran.stdout).into_owned();
        assert!(ran.status.success() && said.contains("1 passed"), "{said}");
        return;
    }
    std::fs::create_dir_all(top.join(".cmux")).unwrap();
    std::fs::create_dir_all(top.join("r0")).unwrap();
    std::fs::write(top.join(MANIFEST), r#"["r0"]"#).unwrap();
    let (_cancel, never) = tokio::sync::watch::channel(false);
    let copied = precopy_in(None, "", &top, Some(&top.join("stages")), never).await;
    let refused = copied.err().expect("the copy is refused");
    assert!(format!("{refused:#}").contains("organization"), "{refused:#}");
}

#[cfg(unix)]
#[tokio::test]
async fn precopy_cooperative_cancel_aborts_mid_copy_and_cleans_stage_dir() {
    let source = tempfile::tempdir().unwrap();
    let stage_root = tempfile::tempdir().unwrap();
    let top = std::fs::canonicalize(source.path()).unwrap();
    let stages = std::fs::canonicalize(stage_root.path()).unwrap();
    std::fs::create_dir_all(top.join(".cmux")).unwrap();
    let roots = ["r0", "r1", "r2", "r3"];
    std::fs::write(top.join(MANIFEST), serde_json::to_vec(&roots).unwrap()).unwrap();
    for root in roots {
        std::fs::create_dir_all(top.join(root)).unwrap();
        // Multi-megabyte roots keep rsync running long enough to trigger cancel mid-copy.
        std::fs::write(top.join(root).join("blob"), vec![b'q'; 8 << 20]).unwrap();
    }
    let (cancel_tx, cancel_rx) = tokio::sync::watch::channel(false);
    let stages_watch = stages.clone();
    let watcher = async move {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        loop {
            let saw_stage = std::fs::read_dir(&stages_watch)
                .ok()
                .into_iter()
                .flatten()
                .flatten()
                .any(|e| e.file_name().to_string_lossy().starts_with("lane-data."));
            if saw_stage {
                let _ = cancel_tx.send(true);
                return true;
            }
            if tokio::time::Instant::now() >= deadline {
                let _ = cancel_tx.send(true);
                return false;
            }
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
    };
    let (res, observed_stage) =
        tokio::join!(precopy_in(None, "", &top, Some(&stages), cancel_rx), watcher);
    assert!(observed_stage, "expected stage directory to be created before cancel");
    let err = res.err().expect("cancelled precopy must return an error");
    assert!(format!("{err:#}").contains("cancelled"), "expected cancellation error, got: {err:#}");
    let remaining: Vec<_> = std::fs::read_dir(&stages).unwrap().collect();
    assert!(
        remaining.is_empty(),
        "cooperative cancel must clean up stage directory, left: {remaining:?}"
    );
}

#[cfg(unix)]
mod endpoint_lifecycle_tests {
    use super::*;

    async fn blocked_endpoint(
        parent: &Path,
    ) -> (Endpoint, tokio::process::ChildStdout, std::path::PathBuf) {
        let path = parent.join(format!(".acpmux-rsync-{}", uuid::Uuid::now_v7()));
        let bridge = LocalBridge::create(&path).unwrap();
        // The background child holds stdout while blocked opening the FIFO. EOF
        // after cancellation therefore proves the entire owned group was ended.
        let script = format!(
            "mkfifo {p}/from-source {p}/to-source; cat < {p}/from-source & printf ready; wait",
            p = quote(path.to_str().unwrap())
        );
        let mut cmd = command(None, &script).unwrap();
        cmd.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::inherit());
        let mut endpoint = Endpoint::spawn(cmd, Some(bridge)).unwrap();
        let mut stdout = endpoint.child.stdout.take().unwrap();
        let mut ready = [0; 5];
        tokio::time::timeout(Duration::from_secs(2), stdout.read_exact(&mut ready))
            .await
            .expect("fixture starts within its bound")
            .unwrap();
        assert_eq!(&ready, b"ready");
        (endpoint, stdout, path)
    }

    async fn assert_ended(mut stdout: tokio::process::ChildStdout, bridge: &Path) {
        let mut remaining = Vec::new();
        tokio::time::timeout(Duration::from_secs(2), stdout.read_to_end(&mut remaining))
            .await
            .expect("no descendant may retain the endpoint pipe")
            .unwrap();
        assert!(!bridge.exists(), "owned bridge must be reclaimed after cancellation");
    }

    #[tokio::test]
    async fn cancellation_kills_owned_fifo_waiters_and_reclaims_the_bridge() {
        let parent = tempfile::tempdir().unwrap();
        let (endpoint, stdout, bridge) = blocked_endpoint(parent.path()).await;
        let result = tokio::time::timeout(Duration::from_millis(10), async move {
            let _endpoint = endpoint;
            std::future::pending::<()>().await;
        })
        .await;
        assert!(result.is_err());
        assert_ended(stdout, &bridge).await;
    }

    #[test]
    fn runtime_shutdown_does_not_abandon_endpoint_descendants() {
        use std::io::Read as _;
        use std::os::fd::OwnedFd;
        let parent = tempfile::tempdir().unwrap();
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        let (endpoint, stdout, bridge) = runtime.block_on(blocked_endpoint(parent.path()));
        let pipe: OwnedFd = stdout.into_owned_fd().unwrap();
        drop(runtime);
        let (done, receipt) = std::sync::mpsc::channel();
        let reader = std::thread::spawn(move || {
            let mut file = std::fs::File::from(pipe);
            let mut tail = Vec::new();
            let _ = done.send(file.read_to_end(&mut tail));
        });
        drop(endpoint);
        assert_eq!(
            receipt
                .recv_timeout(Duration::from_secs(3))
                .expect("cleanup survives the async runtime")
                .unwrap(),
            0
        );
        reader.join().unwrap();
        assert!(!bridge.exists(), "owned bridge is reclaimed without a runtime");
    }

    #[tokio::test]
    async fn receiver_spawn_failure_also_ends_the_already_started_sender() {
        let parent = tempfile::tempdir().unwrap();
        let (sender, stdout, bridge) = blocked_endpoint(parent.path()).await;
        let result = {
            let _sender = sender;
            Endpoint::spawn(Command::new(parent.path().join("absent-executable")), None)
        };
        assert!(result.is_err());
        assert_ended(stdout, &bridge).await;
    }

    #[tokio::test]
    async fn a_completed_endpoint_cleanup_accepts_independent_writer_exit() {
        use tokio::io::AsyncReadExt;

        for diagnostics in ["", "buffered diagnostics"] {
            let cmd = command(None, &format!("printf %s {} >&2", quote(diagnostics))).unwrap();
            let mut endpoint = Endpoint::spawn(cmd, None).unwrap();
            assert!(
                tokio::time::timeout(Duration::from_secs(2), endpoint.child.wait())
                    .await
                    .expect("fixture exit is bounded")
                    .unwrap()
                    .success()
            );
            assert!(endpoint.child.id().is_none());
            // Observe writer closure even with unread diagnostics and after
            // Darwin refuses a repeated signal to the already-ended group.
            tokio::time::timeout(Duration::from_secs(2), endpoint.shutdown())
                .await
                .expect("completed endpoint cleanup is bounded")
                .unwrap();
            let mut observed = Vec::new();
            tokio::time::timeout(
                Duration::from_secs(2),
                endpoint.child.stderr.as_mut().unwrap().read_to_end(&mut observed),
            )
            .await
            .expect("diagnostics reach EOF")
            .unwrap();
            assert_eq!(observed, diagnostics.as_bytes());
        }
    }
}
