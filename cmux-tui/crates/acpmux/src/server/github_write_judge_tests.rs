//! Cases for the write judge on merges and run cancels.

use super::*;
#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;

fn words(s: &str) -> Vec<String> {
    s.split_whitespace().map(str::to_owned).collect()
}

// The struct-literal gate keeps `..Default::default()` so a new field does not break these.
#[allow(clippy::needless_update)]
fn call(args: &str, cwd: Option<String>) -> Call {
    Call {
        args: words(args),
        env: vec![("GH_TOKEN".to_owned(), "t".to_owned())],
        cwd,
        ..Default::default()
    }
}

/// A judge script in its own temp directory: BODY is its shell.
#[cfg(unix)]
fn judge_script(name: &str, body: &str) -> (std::path::PathBuf, std::path::PathBuf) {
    let dir = std::env::temp_dir().join(format!("acpmux-judge-{name}-{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("temp dir");
    let path = dir.join("judge");
    std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).expect("write judge");
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    (dir, path)
}

#[test]
fn merges_and_cancels_are_judged_and_nothing_else() {
    assert_eq!(kind_of(&words("pr merge 5 --squash")), Some(Kind::Merge));
    assert_eq!(kind_of(&words("pr merge 5 --admin")), Some(Kind::Merge));
    assert_eq!(kind_of(&words("api -X PUT repos/o/r/pulls/5/merge")), Some(Kind::Merge));
    assert_eq!(
        kind_of(&words("api graphql -f query=mutation{mergePullRequest(input:{})}")),
        Some(Kind::Merge)
    );
    assert_eq!(kind_of(&words("run cancel 77")), Some(Kind::Cancel));
    assert_eq!(kind_of(&words("api -X POST repos/o/r/actions/runs/77/cancel")), Some(Kind::Cancel));
    assert_eq!(
        kind_of(&words("api -X POST /repos/o/r/actions/runs/77/force-cancel")),
        Some(Kind::Cancel)
    );
    assert_eq!(kind_of(&words("pr comment 5 --body hi")), None);
    assert_eq!(kind_of(&words("pr create --title t --body b")), None);
    assert_eq!(kind_of(&words("api repos/o/r/actions/runs/77")), None);
    assert_eq!(kind_of(&words("run rerun 77 --failed")), None);
}

#[test]
fn an_override_is_one_line_or_nothing() {
    assert_eq!(override_of(&json!({})).expect("none"), Override::default());
    assert_eq!(
        override_of(&json!({"override": "irrelevant check", "overrideReceipt": "123"}))
            .expect("given"),
        Override { reason: Some("irrelevant check".into()), receipt: Some("123".into()) }
    );
    assert_eq!(override_of(&json!({"override": ""})).expect("empty"), Override::default());
    assert!(override_of(&json!({"override": "a\nb"})).is_err());
    assert!(override_of(&json!({"override": 5})).is_err());
}

#[cfg(unix)]
#[tokio::test]
async fn the_judge_allows_refuses_and_sees_the_override() {
    let (dir, allow) = judge_script("allow", "exit 0");
    assert!(check(&allow, &call("pr merge 5", None), &Override::default()).await.is_ok());

    let (_, refuse) = judge_script("refuse", "echo \"held: $1 $4 $5\"; exit 1");
    let err =
        check(&refuse, &call("pr merge 5", None), &Override::default()).await.expect_err("refused");
    assert!(err.message.contains("held: merge merge 5"), "{}", err.message);
    assert_eq!(
        err.data.as_ref().and_then(|d| d["reason"].as_str()),
        Some("github.write.judge_refused")
    );

    let (_, needs) = judge_script(
        "override",
        "[ \"$ACPMUX_GH_WRITE_OVERRIDE\" = why ] && [ \"$ACPMUX_GH_WRITE_OVERRIDE_RECEIPT\" = r1 ] || { echo no override; exit 1; }",
    );
    let given = Override { reason: Some("why".into()), receipt: Some("r1".into()) };
    assert!(check(&needs, &call("run cancel 7", None), &given).await.is_ok());
    assert!(check(&needs, &call("run cancel 7", None), &Override::default()).await.is_err());

    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn a_judge_that_cannot_run_refuses_and_other_calls_never_ask_it() {
    let missing = std::path::Path::new("/nonexistent/acpmux-judge");
    let err = check(missing, &call("pr merge 5", None), &Override::default())
        .await
        .expect_err("unjudged merge refused");
    assert_eq!(
        err.data.as_ref().and_then(|d| d["reason"].as_str()),
        Some("github.write.judge_failed")
    );
    assert!(
        check(missing, &call("pr comment 5 --body hi", None), &Override::default()).await.is_ok()
    );
}

#[cfg(unix)]
#[tokio::test]
async fn the_judge_gets_the_callers_token_and_directory() {
    let cwd_dir = std::env::temp_dir().join(format!("acpmux-judge-cwd-{}", std::process::id()));
    std::fs::create_dir_all(&cwd_dir).expect("cwd dir");
    let canon = std::fs::canonicalize(&cwd_dir).expect("canon");
    let (dir, path) = judge_script(
        "env",
        &format!(
            "[ \"$GH_TOKEN\" = t ] && [ \"$(pwd -P)\" = '{}' ] || {{ echo wrong env; exit 1; }}",
            canon.display()
        ),
    );
    let cwd = Some(canon.to_string_lossy().into_owned());
    assert!(check(&path, &call("pr merge 5", cwd), &Override::default()).await.is_ok());
    let _ = std::fs::remove_dir_all(dir);
    let _ = std::fs::remove_dir_all(cwd_dir);
}
