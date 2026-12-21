use super::*;
use crate::config::{Config, HarnessKind, HarnessProfile};
use std::collections::BTreeMap;

fn antigravity_config(program: &Path) -> Config {
    let mut cfg = Config::default();
    cfg.harnesses.insert(
        "antigravity".into(),
        HarnessProfile {
            kind: HarnessKind::Acp,
            argv: vec![program.to_string_lossy().into_owned(), "acp".into()],
            env: BTreeMap::new(),
            description: None,
            fallback: None,
            family: None,
            models: vec![],
            model: None,
            effort: None,
            policy: None,
        },
    );
    cfg
}

#[test]
fn vm_boundary_admits_antigravity_on_linux_and_still_checks_executable_hygiene() {
    let dir = tempfile::tempdir().unwrap();
    let bin_dir = dir.path().join("bin");
    let work_dir = dir.path().join("work");
    std::fs::create_dir_all(&bin_dir).unwrap();
    std::fs::create_dir_all(&work_dir).unwrap();
    let agy = bin_dir.join("agy");
    std::fs::write(&agy, "#!/bin/sh\n").unwrap();

    let mut cfg = antigravity_config(&agy);
    let meta_of = |vm_boundary: bool| -> SessionMeta {
        serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA,
            "id": "agy-vm",
            "name": "agy-vm",
            "harness": "antigravity",
            "cwd": work_dir,
            "status": "idle",
            "remoteOrigin": true,
            "vmBoundary": vm_boundary,
            "createdAt": 1,
            "updatedAt": 1,
        }))
        .unwrap()
    };

    // Without vmBoundary: refused with remote.mode_not_asking.
    let err = session_profile_for_meta_checked(&cfg, &meta_of(false)).unwrap_err();
    assert_eq!(err.data.as_ref().and_then(|d| d.get("reason")), Some(&json!("remote.mode_not_asking")));

    // With vmBoundary on Linux: admitted. On non-Linux (macOS): still refused.
    let res = session_profile_for_meta_checked(&cfg, &meta_of(true));
    if cfg!(target_os = "linux") {
        assert!(res.is_ok(), "Linux vmBoundary must admit antigravity: {res:?}");
    } else {
        assert!(res.is_err(), "macOS must still refuse antigravity remote profile");
    }

    // With vmHost: false on Linux: refused again.
    cfg.vm_host = Some(false);
    let err = session_profile_for_meta_checked(&cfg, &meta_of(true)).unwrap_err();
    assert_eq!(err.data.as_ref().and_then(|d| d.get("reason")), Some(&json!("remote.mode_not_asking")));

    // Executable hygiene STILL refuses a program inside the chat folder even with vmBoundary.
    cfg.vm_host = None;
    let mut bad = cfg.harnesses["antigravity"].clone();
    let inside_cwd = work_dir.join("agy");
    std::fs::write(&inside_cwd, "#!/bin/sh\n").unwrap();
    bad.argv[0] = inside_cwd.to_string_lossy().into_owned();
    let err = admit_remote_profile_with(&cfg, "antigravity", &mut bad, &BTreeMap::new(), Some(&work_dir), false)
        .unwrap_err();
    assert_eq!(
        err.data.as_ref().and_then(|d| d.get("reason")),
        Some(&json!("remote.executable_refused")),
        "executable inside cwd must remain refused at a VM boundary"
    );
}
