use std::fs;
use std::path::Path;

use base64::Engine as _;
use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};

use super::{apply_team_files, resolve_team_live, team_signed_for};
use crate::cli::app::try_cmd::live;
use crate::cli::app::try_cmd::resolve::Spec;
use crate::cli::app::try_cmd::{Live, Plan, Scope, choose, pull_copy};

const COMMIT: &str = "0123456789abcdef0123456789abcdef01234567";
const APP_COMMIT: &str = "89abcde";
const APP_FULL_COMMIT: &str = "89abcdef0123456789abcdef0123456789abcdef";
const TREE: &str = "cccccccccccccccccccccccccccccccccccccccc";
const OLD_CMUX: &[u8] = b"old cmux binary";
const NEW_CMUX: &[u8] = b"new cmux binary, longer";
const NEW_HOST: &[u8] = b"new app host";
const SIGNED_CMUX: &[u8] = b"new cmux, Team-signed, longer still";
const SIGNED_HOST: &[u8] = b"new app host, Team-signed";

fn sha(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn key() -> ring::signature::Ed25519KeyPair {
    ring::signature::Ed25519KeyPair::from_seed_unchecked(&[9u8; 32]).unwrap()
}

fn keys() -> Vec<(String, [u8; 32])> {
    use ring::signature::KeyPair as _;
    let raw: [u8; 32] = key().public_key().as_ref().try_into().unwrap();
    vec![("test".to_owned(), raw)]
}

fn envelope(payload: &Value) -> Vec<u8> {
    let b64 = base64::engine::general_purpose::STANDARD;
    let bytes = serde_json::to_vec(payload).unwrap();
    let sig = key().sign(&bytes);
    serde_json::to_vec(&json!({
        "schema": 1, "payload": b64.encode(&bytes),
        "signatures": [{"key_id": "test", "sig": b64.encode(sig.as_ref())}],
    }))
    .unwrap()
}

fn binary(name: &str, bytes: &[u8]) -> Value {
    json!({
        "url": format!("https://files.cmux.com/cmux-tui/{COMMIT}/{name}-aarch64-apple-darwin"),
        "sha256": sha(bytes), "size": bytes.len(),
    })
}

fn write_team_set(root: &Path, team: &str) -> Value {
    let mut files = serde_json::Map::new();
    for (file, unsigned, signed) in
        [("cmux", NEW_CMUX, SIGNED_CMUX), ("cmux-app-host", NEW_HOST, SIGNED_HOST)]
    {
        let dir = root.join(format!("tree/{TREE}/team-signed/{}", sha(signed)));
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join(file), signed).unwrap();
        files.insert(
            file.to_owned(),
            json!({"sha256": sha(signed), "size": signed.len(), "unsigned_sha256": sha(unsigned)}),
        );
    }
    json!({"schema": 1, "key": TREE, "target": "aarch64-apple-darwin", "team": team, "files": files})
}

#[test]
fn a_daemon_only_try_never_puts_ad_hoc_binaries_into_a_team_signed_app() {
    let dir = tempfile::tempdir().unwrap();
    let app = dir.path().join("cmux NIGHTLY.app");
    let bin = app.join(live::BIN);
    fs::create_dir_all(&bin).unwrap();
    fs::write(bin.join("cmux"), OLD_CMUX).unwrap();

    let files_root = dir.path().join("files");
    fs::create_dir_all(&files_root).unwrap();
    let base = format!("file://{}/", files_root.display());

    let daemon_only = json!({
        "schema": 1, "purpose": live::PURPOSE, "channel": "nightly-live", "commit": COMMIT,
        "committed_at": 1_000, "published_at": 1_100, "expires_at": 2_000,
        "tree_key": TREE,
        "live_from": [COMMIT],
        "native_from": [],
        "daemon_from": [COMMIT, APP_FULL_COMMIT],
        "targets": {
            "aarch64-apple-darwin": {
                "cmux-tui": binary("cmux-tui", NEW_CMUX),
                "cmux-tui-app-host": binary("cmux-tui-app-host", NEW_HOST),
            }
        },
    });
    let payload = live::verify(&envelope(&daemon_only), &keys(), COMMIT).unwrap();
    let wanted = live::wanted(&payload, &base).unwrap();
    let live = Live::Found(Box::new(payload));

    // An ad-hoc/unsigned app takes the daemon-only live plan as before.
    assert!(matches!(
        choose(COMMIT, Some(APP_COMMIT), &live, None, &base),
        Plan::Live { scope: Scope::Daemon(_), .. }
    ));

    // A Team-signed app refuses when no Team-signed set is published for the tree: never swaps
    // ad-hoc binaries into the signed bundle, and for a PR routes to a side copy (`pull_copy`).
    let err = resolve_team_live(&live, Some(APP_COMMIT), &base, &app, "7WLXT3NR37").unwrap_err();
    assert!(err.contains("Team-signed (7WLXT3NR37)"), "{err}");
    assert!(err.contains("ad-hoc"), "{err}");
    let refused_live = Live::Refused(err);
    let plan = choose(COMMIT, Some(APP_COMMIT), &refused_live, None, &base);
    assert!(matches!(plan, Plan::None { .. }), "must refuse ad-hoc live plan: {plan:?}");
    assert_eq!(pull_copy(&Spec::Pull(42), &plan), Some(42), "PR falls through to side copy");
    assert_eq!(fs::read(bin.join("cmux")).unwrap(), OLD_CMUX);

    // Once the tree's Team-signed set is published for this app's team, daemon-only try takes
    // those Team-signed files (never the ad-hoc ones), and still refuses another team's set.
    let completion = write_team_set(&files_root, "7WLXT3NR37");
    let comp_dir = files_root.join(format!("tree/{TREE}/team-signed"));
    fs::create_dir_all(&comp_dir).unwrap();
    fs::write(comp_dir.join("completion.json"), serde_json::to_vec(&completion).unwrap()).unwrap();

    let signed_files = resolve_team_live(&live, Some(APP_COMMIT), &base, &app, "7WLXT3NR37")
        .unwrap()
        .expect("Team-signed set resolved");
    let plan =
        apply_team_files(choose(COMMIT, Some(APP_COMMIT), &live, None, &base), Some(&signed_files));
    let Plan::Live { files, scope: Scope::Daemon(_), .. } = plan else {
        panic!("expected daemon-only Plan::Live with Team-signed files, got {plan:?}");
    };
    let cmux = files.iter().find(|w| w.file == "cmux").unwrap();
    assert_eq!(cmux.binary.as_ref().unwrap().sha256, sha(SIGNED_CMUX));

    // A different Team ID still refuses (both directly and via `resolve_team_live`).
    assert!(team_signed_for(wanted, TREE, &completion, &base, "ZZZZZ99999").is_err());
    let wrong_team =
        resolve_team_live(&live, Some(APP_COMMIT), &base, &app, "ZZZZZ99999").unwrap_err();
    assert!(wrong_team.contains("ZZZZZ99999"), "{wrong_team}");
}
