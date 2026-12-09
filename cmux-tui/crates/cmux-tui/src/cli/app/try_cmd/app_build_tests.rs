//! The whole-app files (app_build.rs): `mac-app.json` (a Release app) and a PR head's DEV try build
//! `mac-app-dev.json`, each verified only as itself; `cmux app try` takes the DEV build first.

use std::fs;

use serde_json::{Value, json};

use super::*;

#[test]
fn app_payload_verifies_only_its_own_commit_and_zip() {
    let good = app_build::verify(&envelope(&app_payload(COMMIT)), &keys(), COMMIT).unwrap();
    assert_eq!(good.app.sha256, sha(b"zip"));
    assert_eq!(good.run_id, "123");
    let other = "f".repeat(40);
    assert!(app_build::verify(&envelope(&app_payload(&other)), &keys(), COMMIT).is_err());
    let mut wrong = app_payload(COMMIT);
    wrong["purpose"] = json!("cmux-mac-live-update");
    assert!(app_build::verify(&envelope(&wrong), &keys(), COMMIT).is_err());
    let mut elsewhere = app_payload(COMMIT);
    elsewhere["app"]["url"] = json!("https://example.com/cmux.zip");
    assert!(app_build::verify(&envelope(&elsewhere), &keys(), COMMIT).is_err());
    let mut huge = app_payload(COMMIT);
    huge["app"]["size"] = json!(app_build::ZIP_MAX_BYTES + 1);
    assert!(app_build::verify(&envelope(&huge), &keys(), COMMIT).is_err());
    let mut bad_sha = app_payload(COMMIT);
    bad_sha["app"]["sha256"] = json!("not-a-sha");
    assert!(app_build::verify(&envelope(&bad_sha), &keys(), COMMIT).is_err());
    // Unsigned bytes are refused before anything reads them.
    assert!(
        app_build::verify(app_payload(COMMIT).to_string().as_bytes(), &keys(), COMMIT).is_err()
    );
}

#[test]
fn app_payload_reads_from_the_files_base() {
    let dir = tempfile::tempdir().unwrap();
    let base = format!("file://{}/", dir.path().display());
    assert_eq!(app_build::read(COMMIT, &base), Ok(None));
    fs::create_dir_all(dir.path().join(COMMIT)).unwrap();
    fs::write(dir.path().join(COMMIT).join("mac-app.json"), b"{}").unwrap();
    assert!(app_build::read(COMMIT, &base).is_err());
}

fn dev_payload(commit: &str) -> Value {
    json!({
        "schema": 1, "purpose": app_build::PURPOSE, "commit": commit, "configuration": app_build::DEV_CONFIGURATION,
        "arch": "arm64",
        "app": { "url": app_build::dev_zip_url(commit), "sha256": sha(b"zip"), "size": 3 },
        "run_id": "1",
    })
}

#[test]
fn a_dev_try_build_verifies_only_as_itself() {
    let dev = app_build::verify_dev(&envelope(&dev_payload(COMMIT)), &keys(), COMMIT).unwrap();
    assert_eq!(dev.configuration, "debug");
    assert_eq!(dev.app.url, app_build::dev_zip_url(COMMIT));
    // A DEV file is never taken as the Release app, nor a Release file as the DEV build.
    assert!(app_build::verify(&envelope(&dev_payload(COMMIT)), &keys(), COMMIT).is_err());
    assert!(app_build::verify_dev(&envelope(&app_payload(COMMIT)), &keys(), COMMIT).is_err());
    let mut release_url = dev_payload(COMMIT);
    release_url["app"]["url"] = json!(app_build::zip_url(COMMIT));
    assert!(app_build::verify_dev(&envelope(&release_url), &keys(), COMMIT).is_err());
    let other = "b".repeat(40);
    assert!(app_build::verify_dev(&envelope(&dev_payload(&other)), &keys(), COMMIT).is_err());
}

#[test]
fn the_dev_try_build_comes_first_then_the_release_app() {
    let dev = app_build::verify_dev(&envelope(&dev_payload(COMMIT)), &keys(), COMMIT).unwrap();
    let release = app_build::verify(&envelope(&app_payload(COMMIT)), &keys(), COMMIT).unwrap();
    let got =
        app_build::pick_first(Ok(Some(dev.clone())), || panic!("the Release app is not read"))
            .unwrap();
    assert_eq!(got, Some(dev));
    assert_eq!(
        app_build::pick_first(Ok(None), || Ok(Some(release.clone()))),
        Ok(Some(release.clone()))
    );
    // A DEV file that does not verify falls through to a Release app...
    assert_eq!(
        app_build::pick_first(Err("bad".into()), || Ok(Some(release.clone()))),
        Ok(Some(release))
    );
    // ...and with neither, says why the DEV file was refused.
    assert_eq!(app_build::pick_first(Err("bad".into()), || Ok(None)), Err("bad".to_owned()));
    assert_eq!(app_build::pick_first(Ok(None), || Ok(None)), Ok(None));
}
