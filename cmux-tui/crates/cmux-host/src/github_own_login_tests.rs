use super::*;
use crate::github_cli::{gh_ask, refused};

const TOKEN: &str = "gho_carried0000000000000000000000000000";
const APP_TOKEN: &str = "ghs_app_token_000000000000000000000000";
const PUSH: &str = "protocol=https\nhost=github.com\npath=octo/repo.git\n\n";

fn app_never(_: &TokenAsk) -> Result<Minted, Refused> {
    panic!("the App was asked unexpectedly")
}

fn probe_never(_: &str) -> Reach {
    panic!("the carried personal login was probed unexpectedly")
}

fn denied_with(reason: &str) -> Refused {
    Refused { reason: Some(reason.to_owned()), ..refused("policy.denied", "denied") }
}

#[test]
fn the_github_app_answers_first_even_when_a_carried_login_exists() {
    let mut minted = |_: &TokenAsk| Ok(Minted { token: APP_TOKEN.to_owned() });
    let mut probe = probe_never;
    let (out, note) = credential_get_own_first(
        PUSH,
        GitOp::Push,
        false,
        Some((TOKEN, &mut probe)),
        &mut minted,
    );
    assert_eq!(out, format!("username=x-access-token\npassword={APP_TOKEN}\n"));
    assert_eq!(note, None);
}

#[test]
fn team_policy_denials_never_fall_back_to_carried_login() {
    let refusals = [
        denied_with("repo_not_allowed"),
        denied_with("workflows_not_allowed"),
        denied_with("permissions_not_granted"),
        denied_with("connection_other_owner"),
        refused("policy.denied", "team policy denied"),
        refused("auth.sso_required", "SSO required"),
        refused("auth.forbidden", "forbidden"),
    ];
    for err in refusals {
        assert!(!app_does_not_cover(&err), "must not fall back for {err:?}");
        let mut refuse = |_: &TokenAsk| Err(err.clone());
        let mut probe = probe_never;
        let (out, note) = credential_get_own_first(
            PUSH,
            GitOp::Push,
            false,
            Some((TOKEN, &mut probe)),
            &mut refuse,
        );
        assert_eq!(out, "", "team policy must win for {err:?}");
        let note = note.unwrap();
        assert!(!note.contains(TOKEN), "{note}");
    }
}

#[test]
fn falls_back_to_carried_login_when_app_does_not_cover_repo() {
    let uncovered = [
        refused("integration.not_found", "no GitHub connection"),
        refused("github.not_connected", "not connected"),
        denied_with("owner_not_connected"),
        denied_with("repo_not_granted"),
    ];
    for err in uncovered {
        assert!(app_does_not_cover(&err), "should fall back for {err:?}");
        let mut probed = Vec::new();
        let mut probe = |repo: &str| {
            probed.push(repo.to_owned());
            Reach::Write
        };
        let mut refuse = |_: &TokenAsk| Err(err.clone());
        let (out, note) = credential_get_own_first(
            PUSH,
            GitOp::Push,
            false,
            Some((TOKEN, &mut probe)),
            &mut refuse,
        );
        assert_eq!(out, format!("username=x-access-token\npassword={TOKEN}\n"));
        assert_eq!(note, None);
        assert_eq!(probed, ["octo/repo"]);
    }
}

#[test]
fn a_read_only_carried_login_covers_reads_but_not_pushes_on_fallback() {
    let mut refuse = |_: &TokenAsk| Err(denied_with("owner_not_connected"));
    let mut probe = |_: &str| Reach::Read;
    let (out, note) = credential_get_own_first(
        PUSH,
        GitOp::Read,
        false,
        Some((TOKEN, &mut probe)),
        &mut refuse,
    );
    assert!(out.contains(TOKEN));
    assert_eq!(note, None);

    let mut probe = |_: &str| Reach::Read;
    let (out, note) = credential_get_own_first(
        PUSH,
        GitOp::Push,
        false,
        Some((TOKEN, &mut probe)),
        &mut refuse,
    );
    assert_eq!(out, "");
    let note = note.unwrap();
    assert!(note.contains("can read octo/repo but not push"), "{note}");
    assert!(note.contains("The cmux GitHub App:"), "{note}");
    assert!(!note.contains(TOKEN));
}

#[test]
fn when_neither_reaches_the_note_names_both() {
    let mut probe = |_: &str| Reach::None;
    let mut refuse = |_: &TokenAsk| Err(refused("integration.not_found", "no GitHub connection"));
    let (out, note) =
        credential_get_own_first(PUSH, GitOp::Push, false, Some((TOKEN, &mut probe)), &mut refuse);
    assert_eq!(out, "");
    let note = note.unwrap();
    assert!(note.starts_with("your GitHub login can't reach octo/repo."), "{note}");
    assert!(note.contains("The cmux GitHub App:"), "{note}");
    assert!(!note.contains(TOKEN));
}

#[test]
fn gh_auto_uses_app_first_respects_policy_and_falls_back_when_uncovered() {
    let write_asks = vec![gh_ask("octo/repo", true), gh_ask("octo/repo", false)];
    let read_asks = vec![gh_ask("octo/repo", false)];

    // App succeeds -> App token returned even when carried login exists (never probed).
    let mut probe = probe_never;
    let res = resolve_gh_auto_token(
        "octo/repo",
        false,
        &write_asks,
        Some((TOKEN, &mut probe)),
        &mut |_| Ok(Minted { token: APP_TOKEN.to_owned() }),
    );
    assert_eq!(res, GhAutoToken::App { token: APP_TOKEN.to_owned(), note: None });

    // Team policy denial -> carried login NEVER probed or used.
    for err in [
        denied_with("repo_not_allowed"),
        denied_with("workflows_not_allowed"),
        denied_with("permissions_not_granted"),
        refused("auth.sso_required", "SSO required"),
        refused("auth.forbidden", "forbidden"),
    ] {
        let mut probe = probe_never;
        let res = resolve_gh_auto_token(
            "octo/repo",
            false,
            &write_asks,
            Some((TOKEN, &mut probe)),
            &mut |_| Err(err.clone()),
        );
        assert!(matches!(res, GhAutoToken::Untokened { .. }), "policy must win for {err:?}: {res:?}");
    }

    // App does not cover repo -> carried login used when it reaches the repo.
    for err in [
        refused("integration.not_found", "no GitHub connection"),
        denied_with("owner_not_connected"),
        denied_with("repo_not_granted"),
    ] {
        let mut probe = |_: &str| Reach::Write;
        let res = resolve_gh_auto_token(
            "octo/repo",
            false,
            &write_asks,
            Some((TOKEN, &mut probe)),
            &mut |_| Err(err.clone()),
        );
        assert_eq!(res, GhAutoToken::Own { token: TOKEN.to_owned(), note: None });
    }

    // Read-only carried login on read command gets no warning; on write command gets a warning.
    let mut probe = |_: &str| Reach::Read;
    let res = resolve_gh_auto_token(
        "octo/repo",
        true,
        &read_asks,
        Some((TOKEN, &mut probe)),
        &mut |_| Err(denied_with("owner_not_connected")),
    );
    assert_eq!(res, GhAutoToken::Own { token: TOKEN.to_owned(), note: None });

    let mut probe = |_: &str| Reach::Read;
    let res = resolve_gh_auto_token(
        "octo/repo",
        false,
        &write_asks,
        Some((TOKEN, &mut probe)),
        &mut |_| Err(denied_with("owner_not_connected")),
    );
    assert!(matches!(res, GhAutoToken::Own { ref token, note: Some(_) } if token == TOKEN));
}

#[test]
fn without_a_carried_login_or_off_github_nothing_changes() {
    let mut minted = |_: &TokenAsk| Ok(Minted { token: "ghs_app".to_owned() });
    let (out, _) = credential_get_own_first(PUSH, GitOp::Push, false, None, &mut minted);
    assert!(out.contains("ghs_app"));
    let mut probe = |_: &str| -> Reach { panic!("probed another host") };
    let gitlab = "protocol=https\nhost=gitlab.com\npath=octo/repo.git\n\n";
    let (out, _) = credential_get_own_first(
        gitlab,
        GitOp::Push,
        false,
        Some((TOKEN, &mut probe)),
        &mut app_never,
    );
    assert_eq!(out, "");
}

#[test]
fn the_probe_output_reads_as_a_reach() {
    assert_eq!(reach_of(true, "true\n"), Reach::Write);
    assert_eq!(reach_of(true, "false\n"), Reach::Read);
    assert_eq!(reach_of(false, ""), Reach::None);
    assert!(Reach::Write.covers(GitOp::Push));
    assert!(!Reach::Read.covers(GitOp::Push));
    assert!(Reach::Read.covers(GitOp::Unknown));
    assert!(!Reach::None.covers(GitOp::Read));
}

#[test]
fn the_token_file_is_read_with_the_gitlab_checks() {
    use std::os::unix::fs::PermissionsExt as _;
    let home = tempfile::tempdir().unwrap();
    assert_eq!(token(home.path()).unwrap(), None);
    let dir = home.path().join(crate::gitlab_cli::TOKENS_DIR);
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join(HOST);
    std::fs::write(&file, format!("{TOKEN}\n")).unwrap();
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).unwrap();
    assert_eq!(token(home.path()).unwrap().as_deref().map(String::as_str), Some(TOKEN));
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o644)).unwrap();
    let note = token(home.path()).unwrap_err();
    assert!(!note.contains(TOKEN));
    assert!(forget(home.path()).unwrap());
    assert!(!file.exists());
    assert!(!forget(home.path()).unwrap());
}

const OK_PUSH: &str =
    "HTTP/2.0 200 OK\r\nContent-Type: application/json\r\n\r\n{\"permissions\":{\"push\":true}}";
const OK_READ: &str = "HTTP/2.0 200 OK\r\n\r\n{\"permissions\":{\"push\":false}}";

#[test]
fn the_probe_answer_says_why_a_login_fails() {
    assert_eq!(reach_of_response(OK_PUSH), Reach::Write);
    assert_eq!(reach_of_response(OK_READ), Reach::Read);
    assert_eq!(
        reach_of_response("HTTP/2.0 401 Unauthorized\r\n\r\n{\"message\":\"Bad credentials\"}"),
        Reach::Rejected
    );
    assert_eq!(
        reach_of_response(
            "HTTP/2.0 403 Forbidden\r\nX-Github-Sso: required; url=https://github.com/orgs/o/sso\r\n\r\n{}"
        ),
        Reach::Sso
    );
    assert_eq!(reach_of_response("HTTP/2.0 403 Forbidden\r\n\r\n{}"), Reach::None);
    assert_eq!(reach_of_response("HTTP/2.0 404 Not Found\r\n\r\n{}"), Reach::None);
    assert_eq!(reach_of_response(""), Reach::None);
}

#[test]
fn a_rejected_or_sso_login_is_not_covering_and_says_what_to_do() {
    for reach in [Reach::Rejected, Reach::Sso] {
        assert!(!reach.covers(GitOp::Push));
        assert!(!reach.covers(GitOp::Read));
        assert!(!reach.covers(GitOp::Unknown));
    }
    assert!(cannot(Reach::Rejected, "octo/repo").contains("gh auth login"));
    assert!(cannot(Reach::Rejected, "octo/repo").contains("cmux github login forget"));
    assert!(cannot(Reach::Sso, "octo/repo").contains("single sign-on"));
}

#[test]
fn health_reads_the_user_answer() {
    assert_eq!(
        health_of("HTTP/2.0 200 OK\r\nX-Oauth-Scopes: gist, read:org\r\n\r\n{\"login\":\"octo\"}"),
        Health::Active {
            login: "octo".into(),
            scopes: Some(vec!["gist".into(), "read:org".into()])
        }
    );
    assert_eq!(
        health_of("HTTP/2.0 200 OK\r\n\r\n{\"login\":\"octo\"}"),
        Health::Active { login: "octo".into(), scopes: None }
    );
    assert_eq!(health_of("HTTP/2.0 401 Unauthorized\r\n\r\n{}"), Health::Rejected);
    assert_eq!(health_of("HTTP/2.0 502 Bad Gateway\r\n\r\n"), Health::Unknown);
    assert_eq!(health_of("garbage"), Health::Unknown);
}
