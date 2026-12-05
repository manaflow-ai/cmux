use super::*;

#[test]
fn a_token_goes_only_to_the_api_that_issued_it() {
    let now = Instant::now();
    let issuer = Backend::Production.owner_api();
    let good = format!(
        r#"{{"access_token":"tok","expires_in":600,"api_origin":"{issuer}/","team":"t1"}}"#
    );
    let held = parse(good.as_bytes(), now, false);
    let signed_in = held.answer.unwrap();
    assert_eq!(signed_in.api, issuer);
    assert_eq!(signed_in.team.as_deref(), Some("t1"));
    assert_eq!(held.until, now + Duration::from_secs(540));

    let elsewhere = r#"{"access_token":"tok","api_origin":"https://example.com"}"#;
    assert!(parse(elsewhere.as_bytes(), now, true).answer.is_err());
    // A pull request's preview of the API is cmux's own; a look-alike host is not.
    let preview = "https://cmux-api-preview-42.debussy.workers.dev";
    let at_preview = format!(r#"{{"access_token":"tok","api_origin":"{preview}/"}}"#);
    assert_eq!(parse(at_preview.as_bytes(), now, false).answer.unwrap().api, preview);
    for other in [
        "https://cmux-api-preview-42.debussy.workers.dev.example.com",
        "https://cmux-api-preview-x.debussy.workers.dev",
        "http://127.0.0.1:8787",
        "preview-42",
        "dev",
    ] {
        let json = format!(r#"{{"access_token":"tok","api_origin":"{other}"}}"#);
        assert!(parse(json.as_bytes(), now, true).answer.is_err(), "{other}");
    }
    // A tag's own stack on the dev VM: a DEV build's daemon only.
    let stack = "https://cmux-dev-backend-1.tail137216.ts.net:4321";
    let at_stack = format!(r#"{{"access_token":"tok","api_origin":"{stack}/"}}"#);
    assert_eq!(parse(at_stack.as_bytes(), now, true).answer.unwrap().api, stack);
    assert!(parse(at_stack.as_bytes(), now, false).answer.is_err());
    let none = r#"{"access_token":"","api_origin":"x"}"#;
    assert!(parse(none.as_bytes(), now, false).answer.is_err());
    assert!(parse(b"not json", now, false).answer.is_err());
}

/// Chat-move readback, run 46827880157: Auto's token is for the team the Cloud machines are in.
#[test]
fn the_cli_is_asked_for_the_machines_team() {
    assert_eq!(MINT_ARGS, ["--json", "auth", "token", "--machine-routes"]);
    assert_eq!(MINT_ARGS_PLAIN, ["--json", "auth", "token"]);
}

/// A CLI that asks with `--machine-routes` gets its token; one before the flag (a usage error,
/// exit 2) is asked again without it.
#[cfg(unix)]
#[tokio::test]
async fn an_older_cli_is_asked_again_without_the_flag() {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = tempfile::tempdir().unwrap();
    let issuer = Backend::Production.owner_api();
    let answer = |team: &str| {
        format!(
            r#"{{"access_token":"tok","expires_in":600,"api_origin":"{issuer}","team":"{team}"}}"#
        )
    };
    let cli = |name: &str, body: String| {
        let path = dir.path().join(name);
        std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        OsString::from(path)
    };
    let new_cli = cli(
        "new",
        format!(
            "case \"$*\" in *--machine-routes*) echo '{}' ;; *) echo '{}' ;; esac",
            answer("personal"),
            answer("active")
        ),
    );
    let old_cli = cli(
        "old",
        format!(
            "case \"$*\" in *--machine-routes*) exit 2 ;; *) echo '{}' ;; esac",
            answer("active")
        ),
    );
    let team = |held: Held| held.answer.unwrap().team;
    assert_eq!(team(mint(&new_cli, false).await).as_deref(), Some("personal"));
    assert_eq!(team(mint(&old_cli, false).await).as_deref(), Some("active"));
}
