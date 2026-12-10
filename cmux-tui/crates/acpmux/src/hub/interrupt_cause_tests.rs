//! Each kind of interruption names its own cause, never a 429 it was not (`interrupt_cause.rs`).

use super::*;

/// The note as the agent reads it for `cause`.
fn note(cause: &str) -> String {
    crate::hub::cut_cause::note(cause)
}

/// Every note keeps its promise whatever the cause: no "user", and no person asked for the stop.
fn says_no_one_stopped_it(cause: &str) {
    let note = note(cause);
    assert!(!note.to_lowercase().contains("user"), "{note}");
    assert!(note.contains("not from the person: no one asked you to stop"), "{note}");
}

#[test]
fn a_rate_limit_names_the_429() {
    let cause = api_error("API Error: 429 Too Many Requests · rate limit exceeded");
    assert_eq!(ApiTrouble::of("API Error: 429 rate_limit_error"), ApiTrouble::RateLimited);
    assert!(cause.starts_with("a rate or usage limit on the model API (HTTP 429)"), "{cause}");
    says_no_one_stopped_it(&cause);
}

/// Leo's example: the spent pool says its own status, whichever class it reads as.
#[test]
fn the_spent_pool_of_the_example_still_names_its_429() {
    let cause = api_error("429 model pool exhausted");
    assert!(cause.contains("(HTTP 429)"), "{cause}");
    assert!(!cause.contains("could not identify"), "{cause}");
}

#[test]
fn an_overloaded_provider_is_not_a_429() {
    for words in [
        "API Error: 529 {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\"}}",
        "API Error: 503 Service Unavailable",
        "Selected model is at capacity. Please try a different model.",
    ] {
        assert_eq!(ApiTrouble::of(words), ApiTrouble::Overloaded, "{words}");
        let cause = api_error(words);
        assert!(
            cause.starts_with("the model provider or gateway being out of capacity"),
            "{cause}"
        );
        assert!(!cause.contains("429"), "{cause}");
        says_no_one_stopped_it(&cause);
    }
    assert!(api_error("API Error: 529 overloaded_error").contains("(HTTP 529)"));
}

#[test]
fn a_server_error_names_its_status() {
    let words = "API Error: 500 {\"type\":\"api_error\",\"message\":\"boom\"}";
    assert_eq!(ApiTrouble::of(words), ApiTrouble::ServerError);
    let cause = api_error(words);
    assert!(cause.starts_with("a server error on the model API (HTTP 500)"), "{cause}");
    says_no_one_stopped_it(&cause);
}

#[test]
fn a_dropped_connection_says_so() {
    for words in [
        "API Error: Connection lost mid-response.",
        "stream disconnected before completion: error sending request",
        "fetch failed: ECONNRESET",
    ] {
        assert_eq!(ApiTrouble::of(words), ApiTrouble::Network, "{words}");
        let cause = api_error(words);
        assert!(cause.starts_with("the connection to the model API dropping"), "{cause}");
        assert!(!cause.contains("HTTP"), "{cause}");
        says_no_one_stopped_it(&cause);
    }
}

#[test]
fn a_context_overflow_is_not_a_bad_request_or_a_limit() {
    let words =
        "API Error: 400 invalid_request_error: prompt is too long: 210000 tokens > 200000 maximum";
    assert_eq!(ApiTrouble::of(words), ApiTrouble::ContextFull);
    let cause = api_error(words);
    assert!(
        cause.starts_with("the chat outgrowing its model's context window (HTTP 400)"),
        "{cause}"
    );
    assert_eq!(
        ApiTrouble::of(
            "This model's maximum context length is 128000 tokens (context_length_exceeded)"
        ),
        ApiTrouble::ContextFull
    );
    says_no_one_stopped_it(&cause);
}

/// `turn_retry.rs`'s own reasons read as what they are.
#[test]
fn turn_retrys_reasons_read_as_what_they_are() {
    let refused = api_error("the model API refused the agent's sign-in");
    assert!(refused.starts_with("the model API refusing the agent's sign-in"), "{refused}");
    let silent = api_error("the agent's model route isn't answering");
    assert!(silent.starts_with("the agent's model route not answering"), "{silent}");
    assert_eq!(ApiTrouble::of("API Error: 401 authentication_error"), ApiTrouble::SignIn);
    says_no_one_stopped_it(&refused);
    says_no_one_stopped_it(&silent);
}

#[test]
fn a_refused_request_names_its_status() {
    let words = "API Error: 403 permission_error: forbidden";
    assert_eq!(ApiTrouble::of(words), ApiTrouble::Refused);
    assert!(api_error(words).starts_with("the model API refusing the request (HTTP 403)"));
}

/// Words acpmux cannot read say so plainly, and quote what the harness said.
#[test]
fn words_acpmux_cannot_read_say_so_plainly() {
    let cause = api_error("something odd happened in the harness");
    assert_eq!(ApiTrouble::of("something odd happened in the harness"), ApiTrouble::Unknown);
    assert!(cause.starts_with("an API error acpmux could not identify"), "{cause}");
    assert!(cause.contains("\"something odd happened in the harness\""), "{cause}");
    let empty = api_error("  ");
    assert!(empty.contains("acpmux cannot say what it was"), "{empty}");
    for cause in [cause, empty] {
        assert!(!cause.contains("429"), "{cause}");
        says_no_one_stopped_it(&cause);
    }
}

#[test]
fn long_words_are_cut_to_one_line() {
    let words = format!("API Error: 500\n{}", "x".repeat(1000));
    let cause = api_error(&words);
    assert!(!cause.contains('\n'), "{cause}");
    assert!(cause.len() < 400, "{}", cause.len());
    assert!(cause.contains("...\""), "{cause}");
}

#[test]
fn a_process_that_ended_mid_turn_names_its_exit_and_its_last_words() {
    let crash = harness_exited(Some(1), Some("Error: something broke at the agent"));
    assert_eq!(
        crash,
        "the agent's process ending on its own mid-turn (exit code 1; its last words: \
         \"Error: something broke at the agent\")"
    );
    let after_limit = harness_exited(Some(1), Some("API Error: 429 rate_limit_error"));
    assert!(after_limit.contains("after a rate or usage limit on the model API (HTTP 429)"));
    let killed = harness_exited(None, None);
    assert!(killed.contains("no exit code"), "{killed}");
    assert!(killed.contains("cannot say what made it end"), "{killed}");
    for cause in [crash, killed] {
        assert!(!cause.contains("429"), "{cause}");
        says_no_one_stopped_it(&cause);
    }
}
