use std::time::Duration;

use super::{ConnectionError, failure_with_cause};

/// A redial that failed on its own error is the cause a later bound says after itself.
#[test]
fn a_bound_says_the_last_attempts_own_error_after_it() {
    let mut cause = None;
    let own = ConnectionError::Protocol("ssh link ended".into());
    assert_eq!(failure_with_cause(&own, &mut cause), "connection protocol failed: ssh link ended");
    let timed_out = ConnectionError::ReconnectAttemptTimedOut { timeout: Duration::from_secs(8) };
    assert_eq!(
        failure_with_cause(&timed_out, &mut cause),
        "reconnect attempt timed out after 8000ms; last attempt failed: connection protocol failed: \
         ssh link ended"
    );
    let deadline = ConnectionError::ReconnectDeadlineExceeded { attempts: 4 };
    assert_eq!(
        failure_with_cause(&deadline, &mut cause),
        "reconnect deadline expired after 4 attempts; last attempt failed: connection protocol \
         failed: ssh link ended"
    );
}

/// With no attempt failing on its own, the bound is the whole text.
#[test]
fn a_bound_without_an_earlier_failure_is_said_alone() {
    let mut cause = None;
    let deadline = ConnectionError::ReconnectDeadlineExceeded { attempts: 1 };
    assert_eq!(
        failure_with_cause(&deadline, &mut cause),
        "reconnect deadline expired after 1 attempts"
    );
    assert!(cause.is_none());
}
