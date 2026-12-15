//! LAUNCH-NO-CREDENTIAL-PROMPTS: the model probes acpmux runs on its own never
//! make a harness run the person's AWS `credential_process` (a Touch ID or
//! keychain helper). On 2026-12-12 a daemon start's probe of `hermes acp`, a
//! harness with no provider picked, fell back to the AWS SDK's default chain and
//! raised "cmux-aws-keychain is trying to Approve AWS credentials". A harness the
//! person pointed at AWS (`AWS_PROFILE` in its env) keeps its chain.
//!
//! One test per process: ACPMUX_HOME is process-wide.

#[path = "support/daemon_env.rs"]
mod daemon_env;
// This process runs stand-in agents (the fake agents under tests/).
const HERMETIC: daemon_env::Process = daemon_env::Process::stand_in();

use acpmux::config::{Config, HarnessProfile, StoreMode};
use acpmux::hub::Hub;
use std::collections::BTreeMap;

fn fake(aws_profile: Option<&str>) -> HarnessProfile {
    let script = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut env = BTreeMap::from([("FAKE_AWS_SDK_CHAIN".to_owned(), "1".to_owned())]);
    if let Some(p) = aws_profile {
        env.insert("AWS_PROFILE".to_owned(), p.to_owned());
    }
    HarnessProfile {
        kind: Default::default(),
        argv: vec!["python3".into(), script.into()],
        env,
        description: None,
        fallback: None,
        family: None,
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    }
}

#[tokio::test]
async fn model_probes_never_run_an_aws_credential_process_the_person_did_not_pick() {
    let root = std::env::temp_dir().join(format!("acpmux-probe-creds-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    let acpmux_home = root.join("acpmux");
    std::fs::create_dir_all(&acpmux_home).unwrap();
    // SAFETY: set before any thread of this test process reads the environment.
    unsafe { std::env::set_var("ACPMUX_HOME", &acpmux_home) };

    // The person's ~/.aws/config: both profiles name a credential helper that leaves a mark.
    let helper = root.join("credential-helper.sh");
    std::fs::write(&helper, "#!/bin/sh\necho \"$1\" >> \"$0.called\"\n").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&helper, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let home = std::path::PathBuf::from(std::env::var("HOME").unwrap());
    std::fs::create_dir_all(home.join(".aws")).unwrap();
    let h = helper.display();
    std::fs::write(
        home.join(".aws/config"),
        format!(
            "[default]\ncredential_process = {h} default\n\n\
             [profile picked]\ncredential_process = {h} picked\n"
        ),
    )
    .unwrap();

    let mut cfg = Config {
        harnesses: BTreeMap::from([
            ("plain".to_owned(), fake(None)),
            ("bedrock".to_owned(), fake(Some("picked"))),
        ]),
        default_harness: Some("plain".into()),
        ..Default::default()
    };
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);

    hub.refresh_models().await;

    let called =
        std::fs::read_to_string(root.join("credential-helper.sh.called")).unwrap_or_default();
    let calls: Vec<&str> = called.lines().collect();
    assert!(
        !calls.contains(&"default"),
        "a model probe of a harness with no AWS pick ran the AWS credential_process: {calls:?}"
    );
    assert!(
        calls.contains(&"picked"),
        "the harness the person pointed at AWS lost its credential chain: {calls:?}"
    );
    let _ = std::fs::remove_dir_all(&root);
}
