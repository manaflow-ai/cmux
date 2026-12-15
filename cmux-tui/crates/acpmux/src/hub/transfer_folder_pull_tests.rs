use super::*;
use futures::future::BoxFuture;

/// A source that serves one move directory's `folder` pages, as `transfer_source_page` does.
struct Served(std::path::PathBuf);

impl PageSource for Served {
    fn call<'a>(
        &'a mut self,
        method: &'a str,
        params: Value,
    ) -> BoxFuture<'a, Result<Value, RpcError>> {
        let answer = match method {
            "folder" => page(&self.0, &params),
            other => Err(RpcError::method_not_found(other)),
        };
        Box::pin(async move { answer })
    }
}

fn carry() -> Carry {
    Carry {
        base: "a".repeat(40),
        staged_patch: b"staged".to_vec(),
        patch: b"patch".to_vec(),
        intent_to_add: Vec::new(),
        intent_placeholders: Vec::new(),
        affected_paths: b"x.txt\0".to_vec(),
        recovery_paths: b"x.txt\0".to_vec(),
        files: 1,
        left_out: Vec::new(),
    }
}

/// The source's client writes the payload, its daemon adopts it into the move's directory, and
/// the target pulls it back page by page: every member arrives as it left, a page at a time.
#[tokio::test]
async fn a_hub_move_carries_the_folders_files_bundle_and_uncommitted_work() {
    let dir = tempfile::tempdir().unwrap();
    let carry = carry();
    let parts = carry_parts(&carry);
    // Over one page, so the pull walks more than one.
    let files = vec![7u8; (FOLDER_PAGE as usize) + 123];
    let mut members: Vec<(&str, &[u8])> = vec![("files", &files), ("bundle", b"bundle-bytes")];
    members.extend(CARRY_MEMBERS.iter().copied().zip(parts));
    let bytes = archive(&members).unwrap();
    let handed = dir.path().join(format!("{PAYLOAD_PREFIX}x.tar"));
    std::fs::write(&handed, &bytes).unwrap();
    let meta =
        json!({"files": true, "bundle": {"commit": "b".repeat(40)}, "carry": {"base": carry.base}});
    let reference = adopt(dir.path(), "t-1", &handed, Some(&meta)).unwrap();
    assert!(!handed.exists(), "the daemon keeps the payload in the move's directory");
    assert_eq!(reference["bytes"], json!(bytes.len()));
    assert_eq!(reference["transferId"], "t-1");

    let payload = pull(&mut Served(dir.path().to_owned()), &reference).await.unwrap();
    assert_eq!(payload.files.as_deref(), Some(files.as_slice()));
    assert_eq!(payload.bundle, Some(("b".repeat(40), b"bundle-bytes".to_vec())));
    let got = payload.carry.unwrap();
    assert_eq!(
        (got.base, got.patch, got.staged_patch),
        (carry.base, carry.patch, carry.staged_patch)
    );
    assert_eq!(got.affected_paths, carry.affected_paths);
}

#[tokio::test]
async fn a_payload_that_is_not_what_its_reference_names_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    let bytes = archive(&[("files", b"abc")]).unwrap();
    let handed = dir.path().join(format!("{PAYLOAD_PREFIX}y.tar"));
    std::fs::write(&handed, &bytes).unwrap();
    let mut reference = adopt(dir.path(), "t-2", &handed, Some(&json!({"files": true}))).unwrap();
    reference.set("sha256", json!("0".repeat(64)));
    let e = pull(&mut Served(dir.path().to_owned()), &reference).await.unwrap_err();
    assert!(e.message.contains("sha256"), "{e:?}");
    // A member the reference names but the payload lacks.
    let reference = json!({"transferId": "t-2", "bytes": bytes.len(),
                           "sha256": crate::sha256::sha256_hex(&bytes),
                           "bundle": {"commit": "c".repeat(40)}});
    assert!(pull(&mut Served(dir.path().to_owned()), &reference).await.is_err());
}

#[test]
fn the_daemon_adopts_only_a_payload_its_client_wrote() {
    let dir = tempfile::tempdir().unwrap();
    let other = dir.path().join("secrets.txt");
    std::fs::write(&other, b"x").unwrap();
    assert!(adopt(dir.path(), "t-3", &other, None).is_err());
    assert!(adopt(dir.path(), "t-3", Path::new("acpmux-hub-folder-rel.tar"), None).is_err());
    assert!(other.exists());
}

#[test]
fn a_bundled_folder_is_checked_before_anything_is_made() {
    let folder = |v: Value| bundle_folder(v.as_object().unwrap());
    let ok = json!({"home": "Projects/x", "bundle": true, "branch": "lane/x", "subdir": "a/b"});
    let (top, branch, subdir) = folder(ok.clone()).unwrap();
    assert!(top.ends_with("/Projects/x"), "{top}");
    assert_eq!((branch.as_str(), subdir.as_str()), ("lane/x", "a/b"));
    for (key, bad) in [
        ("home", json!("../x")),
        ("home", json!("")),
        ("branch", json!("-x")),
        ("branch", json!("")),
        ("subdir", json!("../up")),
        ("bundle", json!(false)),
    ] {
        let mut v = ok.clone();
        v[key] = bad.clone();
        assert!(folder(v).is_err(), "{key}: {bad}");
    }
}
