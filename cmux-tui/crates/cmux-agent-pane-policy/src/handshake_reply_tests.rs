use super::*;

#[test]
fn a_foreign_home_refusal_is_said_at_once() {
    let error = HostError::DaemonRefused {
        holder: false,
        owner: false,
        reason: format!("{FOREIGN_HOME_REASON}/Users/a/.acpmux, not /Users/a/.cmux-next/acpmux"),
    };
    assert!(!error.is_transient());
    let unknown = HostError::DaemonRefused {
        holder: false,
        owner: false,
        reason: "the socket's peer process is unknown".into(),
    };
    assert!(unknown.is_transient());
}
