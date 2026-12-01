use super::*;

fn credential() -> AgentCredential {
    AgentCredential::parse(&serde_json::json!({
        "env": {"CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat01-kept-credential-test-token"}
    }))
    .unwrap()
}

#[test]
fn payload_reads_back_as_the_same_credential() {
    let credential = credential();
    assert_eq!(parse(&payload(&credential)).as_ref(), Some(&credential));
}

/// Kept, read back by a later reader, and forgotten. A kernel or sandbox without keyrings
/// (`keep` false) keeps nothing, and then nothing reads back.
#[test]
fn kept_credential_reads_back_until_forgotten() {
    let session = format!("kept-test-{}", uuid::Uuid::now_v7());
    let credential = credential();
    let kept = keep(&session, &credential);
    if cfg!(target_os = "linux") && !kept {
        eprintln!("no user keyring in this sandbox: keep refused, nothing is kept");
    }
    assert_eq!(read(&session).as_ref(), kept.then_some(&credential));
    forget(&session);
    assert!(read(&session).is_none());
}
