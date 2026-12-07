use super::shell_quote;

#[test]
fn argv_mode_quotes_shell_metacharacters_and_single_quotes() {
    assert_eq!(shell_quote("cargo"), "cargo");
    assert_eq!(shell_quote("hello world"), "'hello world'");
    assert_eq!(shell_quote("it's"), "'it'\\''s'");
    assert_eq!(shell_quote("$(touch /tmp/nope)"), "'$(touch /tmp/nope)'");
}

/// A Codex thread the CLI could not match with the session's own (no proven session, or the
/// info call did not answer in 2 s) says it cannot tell; it never goes out as the lead (a1435's
/// review, 2026-12-03). Only a matched thread claims the lead.
#[test]
fn a_codex_thread_that_was_not_matched_never_goes_out_as_the_lead() {
    use crate::cli::sender::{CodexThread, SendingAs, Subagent};
    let as_ =
        |codex: CodexThread, subagent: Option<Subagent>| SendingAs { shown: None, subagent, codex };
    assert_eq!(super::caller_flags(&as_(CodexThread::Unknown, None)), (false, true));
    assert_eq!(super::caller_flags(&as_(CodexThread::Lead, None)), (true, false));
    assert_eq!(super::caller_flags(&as_(CodexThread::None, None)), (false, false));
    let sub = Subagent { kind: "codex".into(), id: "019a7c".into() };
    assert_eq!(
        super::caller_flags(&as_(CodexThread::Subagent(sub.clone()), Some(sub))),
        (false, false)
    );
}
