use serde_json::json;

use super::{Spec, Unresolved, resolve_with};

const COMMIT: &str = "0123456789abcdef0123456789abcdef01234567";

/// Leo, 2026-12-01: "GitHub's API refused this unauthenticated read". A PR or branch never depends on
/// the anonymous API limit: a 403 from the API is answered by git's own transport (`git ls-remote`).
#[test]
fn app_try_resolve_reads_git_when_the_api_refuses() {
    let limited = || Ok((403, br#"{"message":"API rate limit exceeded for 1.2.3.4."}"#.to_vec()));
    let asked = std::cell::RefCell::new(Vec::new());
    let git = |name: &str| {
        asked.borrow_mut().push(name.to_owned());
        Ok(Some(COMMIT.to_owned()))
    };
    assert_eq!(
        resolve_with(&Spec::Pull(71655), |_| limited(), git),
        Ok(COMMIT.to_owned())
    );
    assert_eq!(
        resolve_with(&Spec::Branch("lane/x".into()), |_| limited(), git),
        Ok(COMMIT.to_owned())
    );
    assert_eq!(*asked.borrow(), ["refs/pull/71655/head", "refs/heads/lane/x"]);
    // No network at all for the API: git still answers.
    let offline = |_: &str| Err("curl: could not resolve host".to_owned());
    assert_eq!(resolve_with(&Spec::Pull(1), offline, git), Ok(COMMIT.to_owned()));
    // Git has no such ref: not found; git cannot ask either: the API's own refusal stands.
    let none = |_: &str| Ok(None);
    assert_eq!(
        resolve_with(&Spec::Pull(2), |_| limited(), none),
        Err(Unresolved::NotFound)
    );
    let down = |_: &str| Err("git: no network".to_owned());
    assert_eq!(
        resolve_with(&Spec::Pull(3), |_| limited(), down),
        Err(Unresolved::RateLimited)
    );
    // A short sha has no ref to list: the API's answer is the only one.
    let never =
        |_: &str| -> Result<Option<String>, String> { panic!("git is not asked for a commit") };
    assert_eq!(
        resolve_with(&Spec::Commit("0123456".into()), |_| limited(), never),
        Err(Unresolved::RateLimited)
    );
    // The API's own answer wins when it has one, and git is not asked.
    let head = json!({"head": {"sha": COMMIT}}).to_string().into_bytes();
    assert_eq!(
        resolve_with(&Spec::Pull(4), |_| Ok((200, head.clone())), never),
        Ok(COMMIT.to_owned())
    );
}

