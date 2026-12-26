//! Scratch proof, never merged.
#![cfg(target_os = "macos")]

#[test]
fn ssh_session_proof_runs() {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let out = root.join("../../../.build/artifacts/ssh-session-proof.txt");
    let status = std::process::Command::new("/bin/bash")
        .arg(root.join("tests/ssh_session_proof.sh"))
        .arg(&out)
        .status()
        .unwrap();
    println!("{status}\n{}", std::fs::read_to_string(&out).unwrap());
}
