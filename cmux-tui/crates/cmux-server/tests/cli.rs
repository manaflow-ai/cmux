//! CLI parsing, exit codes and the install / status / upgrade / rollback /
//! pin / uninstall flow against a recorded service manager and an
//! in-memory channel.

mod common;

use cmux_server::cli::{Context, dispatch, parse};
use cmux_server::exec::RecordingExec;
use cmux_server::host;
use cmux_server::process::{Output, RecordingRunner};
use common::*;

fn words(s: &str) -> Vec<String> {
    s.split_whitespace().map(str::to_owned).collect()
}

struct Env {
    tmp: tempfile::TempDir,
    runner: RecordingRunner,
    fetcher: MapFetcher,
    exec: RecordingExec,
    signer: Signer,
    guard: Option<String>,
}

impl Env {
    fn new() -> Env {
        let runner = RecordingRunner::new();
        // systemd knows no cmux-server.service here (tests answer otherwise).
        runner.answer_always(
            "--property=LoadState",
            Output {
                code: Some(0),
                stdout: b"LoadState=not-found\nFragmentPath=\nTransient=no\n".to_vec(),
                ..Output::default()
            },
        );
        // launchd has no com.cmux.server loaded here.
        runner.answer_always("launchctl print", Output { code: Some(113), ..Output::default() });
        // Every unit systemd is asked about is stopped.
        runner.answer_always(
            "--property=ActiveState",
            Output { code: Some(0), stdout: b"inactive\n".to_vec(), ..Output::default() },
        );
        runner.answer_always(
            "--property=ControlGroup,TasksCurrent",
            Output {
                code: Some(0),
                stdout: b"ControlGroup=\nTasksCurrent=[not set]\n".to_vec(),
                ..Output::default()
            },
        );
        Env {
            tmp: tempfile::tempdir().unwrap(),
            runner,
            fetcher: MapFetcher::default(),
            exec: RecordingExec::default(),
            signer: Signer::new(3),
            guard: None,
        }
    }

    fn ctx(&self) -> Context<'_> {
        Context {
            runner: &self.runner,
            fetcher: Some(&self.fetcher),
            exec: &self.exec,
            keys: vec![self.signer.key("current")],
            running_cmux: "1.0.0".to_owned(),
            reexec_guard: self.guard.clone(),
            env: env_for(self.tmp.path()),
            now_ms: NOW_MS,
            self_exe: None,
            terminal_socket: None,
        }
    }

    fn run(&self, line: &str) -> cmux_server::Result<serde_json::Value> {
        dispatch(&self.ctx(), &parse(&words(line))?).map(|o| o.json)
    }

    /// Publishes `latest.json` (and `v/<version>.json`) on the test channel.
    fn publish(&self, sequence: u64, version: &'static str) {
        self.publish_needing(sequence, version, "1.0.0");
    }

    /// Like [`Env::publish`] with a `min_cmux_version`. Returns the
    /// `cmux` package.
    fn publish_needing(&self, sequence: u64, version: &'static str, min_cmux: &str) -> Pkg {
        let archive = files_package(&[("cmux", format!("cmux {version}").as_bytes())]);
        self.publish_archive(sequence, version, min_cmux, archive)
    }

    /// Publishes one `cmux` package with `archive`.
    fn publish_archive(
        &self,
        sequence: u64,
        version: &'static str,
        min_cmux: &str,
        archive: Vec<u8>,
    ) -> Pkg {
        let pkg = Pkg { name: "cmux", version, archive };
        self.fetcher.serve(&pkg);
        let m = manifest(sequence, "2027-01-01T00:00:00Z", min_cmux, &[&pkg]);
        let sig = self.signer.sign(&m);
        for path in ["latest.json".to_owned(), format!("v/{version}.json")] {
            let url = format!("https://chan.example.test/stable/{}/{path}", host::TARGET);
            self.fetcher.put(&url, m.clone());
            self.fetcher.put(&format!("{url}.sig"), sig.clone());
        }
        pkg
    }
}

const CHAN: &str = "--channel-url https://chan.example.test";

/// Set in the child process of `the_reexec_really_execs_the_server_binary`
/// to the directory it works in.
#[cfg(unix)]
const EXEC_CHILD: &str = "CMUX_SERVER_TEST_EXEC_CHILD";

#[cfg(unix)]
#[test]
fn the_reexec_really_execs_the_server_binary() {
    if cmux_server::sys::is_root() {
        return;
    }
    if let Ok(dir) = std::env::var(EXEC_CHILD) {
        // Child: stage a package whose bin/cmux is a script that
        // records its argv and the guard, then exec it for real.
        let out = std::path::Path::new(&dir).join("exec.out");
        let script = format!(
            "#!/bin/sh\nprintf '%s\\n' \"$@\" > '{0}'\nprintf 'guard=%s\\n' \"$CMUX_SERVER_REEXEC\" >> '{0}'\n",
            out.display()
        );
        let mut env = Env::new();
        env.tmp = tempfile::tempdir_in(&dir).unwrap();
        env.publish_archive(1, "9.0.0", "9.0.0", files_package(&[("cmux", script.as_bytes())]));
        let mut ctx = env.ctx();
        let system = cmux_server::exec::SystemExec;
        ctx.exec = &system;
        let result = dispatch(&ctx, &parse(&words(&format!("upgrade --json {CHAN}"))).unwrap());
        panic!("the exec returned: {:?}", result.err());
    }
    let tmp = tempfile::tempdir().unwrap();
    let status = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["the_reexec_really_execs_the_server_binary", "--exact", "--nocapture"])
        .env(EXEC_CHILD, tmp.path())
        .env("CMUX_SERVER_REEXEC", "stale")
        .status()
        .unwrap();
    assert!(status.success(), "{status}");
    let out = std::fs::read_to_string(tmp.path().join("exec.out")).unwrap();
    let lines: Vec<&str> = out.lines().collect();
    assert_eq!(
        lines[..4],
        ["server", "upgrade", "--channel-url=https://chan.example.test", "--json"]
    );
    assert!(lines[4].starts_with("guard=1:"), "{out}");
    assert_eq!(lines.len(), 5, "{out}");
}

/// The app's reader fixture: the keys `LocalServerStatus.snapshot` in
/// Packages/macOS/CmuxNext/Sources/CmuxNextServer/Model/LocalServerStatus.swift reads.
/// Change both together.
const APP_READER_STATUS_FIXTURE: &str = r#"
{"enabled": true, "mode": "user",
 "store": {"generation": 3, "version": "0.9.1", "channel": "stable", "pinned": "0.9.1",
           "generations": [2, 3], "last_applied_sequence": 7, "packages": [{"name": "cmux", "version": "0.9.1"}]},
 "service": {"installed": true, "active": true, "enabled": true},
 "postgres": {"port": 55432, "state": "running"},
 "roles": [], "apps": [], "alerts": [], "pairing": {"state": "unpaired"}}
"#;

/// Every key of `fixture` is in `actual` with the same JSON type (null
/// matches any type: an absent store or service reads as null).
fn fixture_fits(fixture: &serde_json::Value, actual: &serde_json::Value, path: &str) {
    use serde_json::Value;
    match (fixture, actual) {
        (_, Value::Null) | (Value::Null, _) => {}
        (Value::Object(want), Value::Object(got)) => {
            for (key, value) in want {
                let at = format!("{path}.{key}");
                let Some(got) = got.get(key) else { panic!("status lacks {at}: {actual}") };
                fixture_fits(value, got, &at);
            }
        }
        (Value::Array(want), Value::Array(got)) => {
            if let (Some(want), Some(got)) = (want.first(), got.first()) {
                fixture_fits(want, got, &format!("{path}[0]"));
            }
        }
        (Value::Bool(_), Value::Bool(_))
        | (Value::Number(_), Value::Number(_))
        | (Value::String(_), Value::String(_)) => {}
        _ => panic!("{path}: fixture {fixture} but status has {actual}"),
    }
}

/// `cmux server status --json` is what the app's menu bar maps
/// (LocalServerStatus.swift): the reader needs `enabled` or `service` to
/// tell it from the terminal daemon's status. The top-level keys equal the
/// fixture's, so a new field also updates the app fixture.
#[test]
fn status_json_matches_the_app_reader_fixture() {
    if cmux_server::sys::is_root() {
        eprintln!("skipped: user-mode install refuses root");
        return;
    }
    let fixture: serde_json::Value = serde_json::from_str(APP_READER_STATUS_FIXTURE).unwrap();
    let env = Env::new();
    // Before install and after: both shapes fit.
    let before = env.run("status").unwrap();
    env.publish(1, "1.0.0");
    env.run(&format!("install {CHAN}")).unwrap();
    env.run("pin 1.0.0").unwrap();
    let after = env.run("status").unwrap();
    for status in [&before, &after] {
        assert!(status["enabled"].is_boolean(), "{status}");
        assert!(status["service"].is_object(), "{status}");
        let keys = |v: &serde_json::Value| {
            v.as_object().unwrap().keys().cloned().collect::<std::collections::BTreeSet<_>>()
        };
        assert_eq!(keys(status), keys(&fixture), "top-level keys drifted from the app fixture");
        fixture_fits(&fixture, status, "status");
    }
    assert_eq!(after["store"]["packages"][0]["name"], "cmux");
}

/// `server up` / `server down` (the Server panel's switch): refused before install; after
/// install `down` stops and disables the service, `up` enables and starts it, and the
/// install stays.
#[test]
fn up_and_down_switch_the_installed_service_and_keep_the_install() {
    if cmux_server::sys::is_root() {
        eprintln!("skipped: user-mode install refuses root");
        return;
    }
    let env = Env::new();
    let refused = env.run("up").unwrap_err();
    assert!(refused.message.contains("server install"), "{}", refused.message);
    env.publish(1, "1.0.0");
    env.run(&format!("install {CHAN}")).unwrap();
    let before = env.runner.lines().len();
    let down = env.run("down").unwrap();
    assert_eq!(down["enabled"], false);
    assert_eq!(down["service"]["installed"], true);
    let lines = env.runner.lines()[before..].join("\n");
    assert!(lines.contains("disable"), "{lines}");
    let before = env.runner.lines().len();
    let up = env.run("up").unwrap();
    assert_eq!(up["enabled"], true);
    let lines = env.runner.lines()[before..].join("\n");
    assert!(lines.contains("enable") && !lines.contains("disable"), "{lines}");
    assert_eq!(env.run("status").unwrap()["service"]["installed"], true);
}

/// `cmux server logs` takes the short flags the Rex docs use, `-n N` for
/// `--lines N` and `-f` for `--follow`. Other verbs keep such words as
/// positionals (a file may be named `-n`).
#[test]
fn logs_takes_n_and_f_as_short_flags() {
    let args = parse(&words("server logs -n 50 -f")).unwrap();
    assert_eq!(args.verb, vec!["logs".to_owned()]);
    assert_eq!(args.value("lines"), Some("50"));
    assert!(args.has("follow"));
    assert!(args.positionals.is_empty());
    let args = parse(&words("--json logs -f -n=7")).unwrap();
    assert_eq!((args.value("lines"), args.has("follow"), args.json), (Some("7"), true, true));
    assert!(parse(&words("logs -n")).is_err(), "-n needs a value");
    assert!(parse(&words("status -n 5")).is_err(), "status has no -n");
    // Before the verb, as the long forms may be.
    let args = parse(&words("server -f -n 3 logs")).unwrap();
    assert_eq!((args.value("lines"), args.has("follow")), (Some("3"), true));
    // Read in order with the long forms: the last one wins, and a last
    // one with no value is an error.
    assert_eq!(parse(&words("logs -n 5 --lines 10")).unwrap().value("lines"), Some("10"));
    assert_eq!(parse(&words("logs --lines 10 -n 5")).unwrap().value("lines"), Some("5"));
    assert!(parse(&words("logs -n 5 --lines")).is_err());
    // -n takes only the next word, as --lines does.
    assert!(parse(&words("logs -n --json 5")).is_err());
    // After `--` they are words, and logs takes none.
    assert!(parse(&words("logs -- -f")).is_err());
    assert!(parse(&words("logs -- -n 5")).is_err());
}

#[test]
fn upgrade_prefers_signed_envelope_arms_ratchet_and_refuses_downgrade_or_tampering() {
    use base64::Engine as _;
    use cmux_server::error::ExitKind;
    use cmux_server::store::Store;

    if cmux_server::sys::is_root() {
        eprintln!("skipped: user-mode install refuses root");
        return;
    }
    let env = Env::new();
    let b64 = base64::engine::general_purpose::STANDARD;
    let key = env.signer.key("current");
    let ed_id = cmux_signed_envelope::key_id(&key.public_key);
    let make_envelope = |sequence: u64, version: &'static str, purpose: &str| -> Vec<u8> {
        let archive = files_package(&[("cmux", format!("cmux {version}").as_bytes())]);
        let pkg = Pkg { name: "cmux", version, archive };
        env.fetcher.serve(&pkg);
        let mut doc: serde_json::Value =
            serde_json::from_slice(&manifest(sequence, "2027-01-01T00:00:00Z", "1.0.0", &[&pkg]))
                .unwrap();
        doc["purpose"] = serde_json::json!(purpose);
        let payload = serde_json::to_vec(&doc).unwrap();
        let sig = env.signer.sign(&payload);
        serde_json::to_vec(&serde_json::json!({
            "schema": 1,
            "payload": b64.encode(&payload),
            "signatures": [{"key_id": ed_id, "sig": b64.encode(&sig)}],
        }))
        .unwrap()
    };

    let base = format!("https://chan.example.test/stable/{}", host::TARGET);
    let env_url = format!("{base}/latest.envelope.json");

    // 1. Tampered latest.envelope.json refuses upgrade and NEVER falls back to legacy latest.json.
    env.publish(1, "1.0.0");
    env.fetcher.put(&env_url, br#"{"schema":1,"payload":"e30=","signatures":[]}"#.to_vec());
    let err = env.run(&format!("upgrade {CHAN}")).unwrap_err();
    assert_eq!(err.kind, ExitKind::Verification, "{err:?}");

    // 2. Valid signed envelope applies and arms the one-way envelope ratchet in <state>/.
    env.fetcher.put(&env_url, make_envelope(2, "1.0.1", "cmux-server-manifest"));
    let applied = env.run(&format!("upgrade {CHAN}")).unwrap();
    assert_eq!(applied["to"], 2);
    let layout =
        host::layout_for(cmux_server_core::InstallMode::User, &env_for(env.tmp.path())).unwrap();
    let store = Store::new(&layout);
    assert!(store.manifest_ratchet_path().is_file());

    // 3. Stripping latest.envelope.json to 404 refuses downgrade to legacy latest.json + .sig.
    env.fetcher.files.lock().unwrap().remove(&env_url);
    env.publish(3, "1.0.2");
    let err = env.run(&format!("upgrade {CHAN}")).unwrap_err();
    assert_eq!(err.kind, ExitKind::Verification, "{err:?}");
    assert!(
        err.message.contains("refusing legacy detached signature downgrade"),
        "{}",
        err.message
    );

    // 4. Corrupt ratchet file fails closed even for a freshly signed envelope.
    std::fs::write(store.manifest_ratchet_path(), b"corrupt").unwrap();
    env.fetcher.put(&env_url, make_envelope(4, "1.0.3", "cmux-server-manifest"));
    let err = env.run(&format!("upgrade {CHAN}")).unwrap_err();
    assert_eq!(err.kind, ExitKind::Verification, "{err:?}");
}

#[test]
fn hybrid_manifest_envelope_verifies_enforces_purpose_and_arms_pq_ratchet() {
    use aws_lc_rs::signature::{KeyPair as _, ML_DSA_87_SIGNING, PqdsaKeyPair};
    use base64::Engine as _;
    use cmux_server::store::verify_envelope;
    use cmux_server_core::manifest::{ENVELOPE_PURPOSE, ManifestError, VerifyContext};
    use cmux_signed_envelope::hybrid::{ALG, Partner, SIGNATURE_LEN};

    let b64 = base64::engine::general_purpose::STANDARD;
    let signer = Signer::new(7);
    let trusted_key = signer.key("release-2026");
    let ed_id = cmux_signed_envelope::key_id(&trusted_key.public_key);
    let pq = PqdsaKeyPair::generate(&ML_DSA_87_SIGNING).unwrap();
    let pq_raw = pq.public_key().as_ref().to_vec();
    let partner = Partner::new(ed_id.clone(), pq_raw, false);
    let partners = [partner.clone()];

    let pkg = Pkg { name: "cmux", version: "1.0.1", archive: bin_package("cmux", b"cmux") };
    let mut doc: serde_json::Value =
        serde_json::from_slice(&manifest(42, "2027-01-01T00:00:00Z", "1.0.0", &[&pkg])).unwrap();
    doc["purpose"] = serde_json::json!(ENVELOPE_PURPOSE);
    let good_payload = serde_json::to_vec(&doc).unwrap();
    let sign_env = |payload: &[u8], with_pq: bool| -> Vec<u8> {
        let mut sigs = vec![serde_json::json!({
            "key_id": ed_id,
            "sig": b64.encode(signer.sign(payload)),
        })];
        if with_pq {
            let mut buf = vec![0u8; SIGNATURE_LEN];
            let n = pq.sign(payload, &mut buf).unwrap();
            buf.truncate(n);
            sigs.push(serde_json::json!({
                "key_id": partner.id,
                "alg": ALG,
                "sig": b64.encode(&buf),
            }));
        }
        serde_json::to_vec(&serde_json::json!({
            "schema": 1,
            "payload": b64.encode(payload),
            "signatures": sigs,
        }))
        .unwrap()
    };

    let ratchet_dir = tempfile::tempdir().unwrap();
    let ratchet = ratchet_dir.path().join("pq-ratchet.json");
    let trusted = [trusted_key];
    // rustfmt would move the struct-literal-ok comment off the literal's opening line.
    #[rustfmt::skip]
    let ctx = VerifyContext { // struct-literal-ok: borrowed fields, no Default
        keys: &trusted,
        now_ms: NOW_MS,
        expected_channel: "stable",
        last_applied: None,
        running_cmux: "1.0.0",
    };

    // Wrong purpose is refused even under valid hybrid signature.
    let mut wrong_doc = doc.clone();
    wrong_doc["purpose"] = serde_json::json!("cmux-config-ring");
    let wrong_env = sign_env(&serde_json::to_vec(&wrong_doc).unwrap(), true);
    assert!(matches!(
        verify_envelope(&wrong_env, &ctx, &partners, Some(&ratchet)),
        Err(ManifestError::Invalid(_))
    ));

    // Valid hybrid envelope verifies, preserves TrustedKey.id, and arms the PQ ratchet.
    let hybrid_env = sign_env(&good_payload, true);
    let (verified, payload_bytes) =
        verify_envelope(&hybrid_env, &ctx, &partners, Some(&ratchet)).unwrap();
    assert_eq!(verified.key_id, "release-2026");
    assert_eq!(verified.manifest.sequence, 42);
    assert_eq!(payload_bytes, good_payload);
    assert!(ratchet.is_file());

    // Classical-only envelope is refused after PQ ratchet arms.
    let classical_env = sign_env(&good_payload, false);
    assert_eq!(
        verify_envelope(&classical_env, &ctx, &partners, Some(&ratchet)),
        Err(ManifestError::BadSignature)
    );
}
