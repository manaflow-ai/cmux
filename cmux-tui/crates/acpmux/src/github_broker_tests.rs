use super::*;

fn req(action: GithubAction) -> GithubActionParams {
    GithubActionParams {
        session_id: None,
        action,
        repo: "o/r".into(),
        branch: None,
        base: None,
        issue: None,
        head: None,
        title: None,
        body: None,
        permissions: None,
        private: None,
        leak_words: None,
        deadline_ms: None,
    }
}

#[test]
fn each_action_takes_exactly_its_own_fields() {
    let mut r = req(GithubAction::Comment);
    assert!(validate(&r).is_err(), "a comment needs its issue and body");
    r.issue = Some(7);
    r.body = Some("hi".into());
    assert!(validate(&r).is_ok());
    r.title = Some("x".into());
    assert!(validate(&r).is_err(), "a comment has no title");

    let mut r = req(GithubAction::Read);
    r.body = Some("x".into());
    assert!(validate(&r).is_err());

    let mut r = req(GithubAction::PrCreate);
    r.branch = Some("agent/x".into());
    r.title = Some("title".into());
    r.private = Some(true);
    r.leak_words = Some(vec!["private-host".into()]);
    assert!(validate(&r).is_ok());
    r.issue = Some(1);
    assert!(validate(&r).is_err(), "a PR create has no issue");
}

#[test]
fn land_requires_one_exact_head_and_fixed_merge_args() {
    let mut land = req(GithubAction::Land);
    assert!(validate(&land).is_err(), "a land needs its PR number and head");
    land.issue = Some(42);
    assert!(validate(&land).is_err(), "a land needs its exact head");
    land.head = Some("not-a-sha".into());
    assert!(validate(&land).is_err(), "a land rejects a non-SHA head");
    let head = "0123456789abcdef0123456789abcdef01234567";
    land.head = Some(head.into());
    assert!(validate(&land).is_ok());
    assert_eq!(
        gh_args(&land),
        ["pr", "merge", "42", "--squash", &format!("--match-head-commit={head}"), "--repo=o/r"]
    );
}

#[test]
fn names_that_could_carry_more_than_a_name_are_refused() {
    for repo in ["o", "o/r/x", "../r", "o/..", "o/r;rm", "-o/r", "o r/x"] {
        let mut r = req(GithubAction::Read);
        r.repo = repo.into();
        assert!(validate(&r).is_err(), "{repo}");
    }
    let mut r = req(GithubAction::DraftPr);
    r.title = Some("t".into());
    // `owner:branch` is a fork's branch; the rest are not branch names git takes.
    for branch in ["fork:main", "-f", "a..b", "a b", "a\u{1b}[2J", "x.lock", "a@{1}", "/a", "a~1"] {
        r.branch = Some(branch.into());
        assert!(validate(&r).is_err(), "{branch}");
    }
    r.branch = Some("agent/fix-1".into());
    assert!(validate(&r).is_ok());
    r.session_id = Some("has\na newline".into());
    assert!(validate(&r).is_err());
}

#[test]
fn every_action_is_one_fixed_gh_command() {
    let mut pr = req(GithubAction::DraftPr);
    pr.branch = Some("agent/x".into());
    pr.title = Some("--repo=evil/x".into());
    assert_eq!(
        gh_args(&pr),
        [
            "pr",
            "create",
            "--draft",
            "--head=agent/x",
            "--title=--repo=evil/x",
            "--body=",
            "--repo=o/r"
        ]
    );
    let mut view = req(GithubAction::Read);
    assert_eq!(gh_args(&view)[..3], ["repo", "view", "o/r"]);
    view.issue = Some(3);
    assert_eq!(gh_args(&view)[..3], ["pr", "view", "3"]);
    assert_eq!(gh_args(&view).last().unwrap(), "--repo=o/r");

    let mut create = req(GithubAction::PrCreate);
    create.branch = Some("agent/x".into());
    create.base = Some("feat-cmux-next".into());
    create.title = Some("--repo=evil/x".into());
    create.body = Some("body".into());
    assert_eq!(
        gh_args(&create),
        [
            "pr",
            "create",
            "--head=agent/x",
            "--title=--repo=evil/x",
            "--body=body",
            "--base=feat-cmux-next",
            "--repo=o/r"
        ]
    );
}

#[test]
fn write_leak_metadata_is_bounded_and_write_only() {
    let mut issue = req(GithubAction::Issue);
    issue.title = Some("title".into());
    issue.private = Some(true);
    issue.leak_words = Some(vec!["private-host".into()]);
    assert!(validate(&issue).is_ok());

    issue.leak_words = Some(Vec::new());
    assert!(validate(&issue).is_err(), "an explicitly empty leak list is not useful");
    issue.leak_words = Some(vec!["x".repeat(257)]);
    assert!(validate(&issue).is_err());
    issue.leak_words = Some(vec!["x\0host".into()]);
    assert!(validate(&issue).is_err());
    issue.leak_words = Some((0..65).map(|n| format!("private-{n:02}")).collect());
    assert!(validate(&issue).is_err());

    let mut read = req(GithubAction::Read);
    read.private = Some(true);
    assert!(validate(&read).is_err());
    read.private = None;
    read.leak_words = Some(vec!["private-host".into()]);
    assert!(validate(&read).is_err());
}

#[test]
fn a_record_holds_no_title_body_or_output() {
    let mut r = req(GithubAction::Issue);
    r.title = Some("secret title".into());
    r.body = Some("secret body".into());
    let row = audit_payload(&r, "allowed", None, Some("app")).to_string();
    assert!(!row.contains("secret"), "{row}");
}

#[test]
fn output_limit_never_splits_utf8() {
    let out = clean_output("é".repeat(OUTPUT_MAX).as_bytes());
    assert!(out.ends_with('…'));
    assert!(out.len() <= OUTPUT_MAX + '…'.len_utf8());
}

#[tokio::test]
async fn the_mac_lends_nothing_to_a_peer_it_is_off_for() {
    let slots = Arc::new(OwnerSlots::new());
    let read = json!({"action": "read", "repo": "o/r"});
    let e = admit_owner("box", false, &slots, &read).unwrap_err();
    assert_eq!(e.data.unwrap()["reason"], "github.denied");
    let held: Vec<_> = (0..OWNER_SLOTS)
        .map(|_| admit_owner("box", true, &slots, &json!({"action": "token"})).unwrap())
        .collect();
    let e = admit_owner("box", true, &slots, &read).unwrap_err();
    assert_eq!(e.data.unwrap()["reason"], "github.busy");
    drop(held);
    // Whatever the peer sends is checked again on the Mac.
    let e = serve_owner("box", json!({"action": "merge", "repo": "o/r"}), None).await.unwrap_err();
    assert_eq!(e.code, -32602);
    let e = serve_owner("box", json!({"action": "read", "repo": "o/r", "token": "x"}), None)
        .await
        .unwrap_err();
    assert_eq!(e.code, -32602, "an unknown field is refused, not ignored");
}

/// Review of #24797 at c43d357: every kind of GitHub token, whole or cut off, at a word start.
#[test]
fn every_github_token_is_cut_out_whole_or_cut_off() {
    let text = "a ghp_x1 b gho_y2. c ghu_z ghs_w ghr_v github_pat_11A_b2 cut ghs_ab";
    let want =
        "a [redacted] b [redacted]. c [redacted] [redacted] [redacted] [redacted] cut [redacted]";
    assert_eq!(redact_github_tokens(text), want);
    assert_eq!(redact_github_tokens("xghp_kept é ok"), "xghp_kept é ok");
    assert_eq!(redact_github_tokens("(ghp_q)…"), "([redacted])…");
}

/// GitHub's newer installation tokens are about 390 bytes and carry `-` and `.` (cmux#66109):
/// the whole token goes, not only its part before the first `-` or `.`; a full stop after it stays.
#[test]
fn a_newer_installation_token_with_dashes_and_dots_is_cut_out_whole() {
    let tail = "AbC_12-xy.Z9-".repeat(29) + "end";
    let text = format!("token=ghs_{tail}. next ghs_a-b.c\nok");
    let got = redact_github_tokens(&text);
    assert_eq!(got, "token=[redacted]. next [redacted]\nok");
    assert!(!got.contains("xy.Z9") && !got.contains("end"), "no piece of the token stays");
}

/// The review of the lane part at 1ea8bb6: a request held up on a stalled or sleeping link
/// reached the Mac after the machine stopped waiting, and ran.
#[test]
fn the_mac_starts_nothing_the_machine_stopped_waiting_for() {
    let sent = 1_000_000;
    let deadline = Some(deadline_from(sent));
    assert!(check_deadline(deadline, sent).is_ok());
    assert!(check_deadline(deadline, sent + LINK_SLACK.as_millis() as u64).is_ok());
    let e = check_deadline(deadline, sent + LINK_SLACK.as_millis() as u64 + 1).unwrap_err();
    assert_eq!(e.data.unwrap()["reason"], "github.expired");
    assert_eq!(check_deadline(None, sent).unwrap_err().code, -32602);
    let far = Some(deadline_from(sent + 2 * LINK_SLACK.as_millis() as u64 + 1));
    assert_eq!(check_deadline(far, sent).unwrap_err().code, -32602);
}

/// Review of #26784 at 0a57249: with the Mac's clock 30 s behind, a request that reached it
/// 60 s after it was sent still ran, and ended after the machine stopped waiting (95 s).
#[test]
fn an_action_the_mac_starts_ends_before_the_machine_stops_waiting_whichever_clock_is_ahead() {
    let sent: u64 = 10_000_000;
    let deadline = Some(deadline_from(sent));
    let slack = LINK_SLACK.as_millis() as i64;
    let waits_until = sent + LANE_WAIT.as_millis() as u64;
    for skew in [-slack, -slack / 2, 0, slack / 2, slack] {
        let mac_clock = |lane: u64| lane.checked_add_signed(skew).unwrap();
        assert!(
            check_deadline(deadline, mac_clock(sent)).is_ok(),
            "a prompt request runs ({skew} ms)"
        );
        for late in (0..=200_000u64).step_by(500) {
            let arrived = sent + late;
            if check_deadline(deadline, mac_clock(arrived)).is_ok() {
                let ends = arrived + GH_TIMEOUT.as_millis() as u64;
                assert!(
                    ends <= waits_until,
                    "Mac clock {skew} ms off, {late} ms late: ends after the wait"
                );
            }
        }
    }
}

/// Review of the broker core at 939021a: `gh` took the daemon's env whole, so a token or a
/// `GH_HOST` there was used instead of the Mac's keyring login on github.com.
#[test]
fn the_gh_the_broker_runs_gets_no_token_or_host_from_the_daemon() {
    let mut gh = std::process::Command::new("gh");
    login_env(&mut gh, None);
    let envs: std::collections::HashMap<_, _> = gh.get_envs().collect();
    let removed = ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"];
    for k in removed.into_iter().chain(["GH_DEBUG", "DEBUG"]) {
        assert_eq!(envs.get(std::ffi::OsStr::new(k)), Some(&None), "{k}");
    }
    assert_eq!(envs.get(std::ffi::OsStr::new("GH_HOST")), Some(&Some("github.com".as_ref())));
}

/// Review of the broker core at c0d5122: the output was cut to its limit before tokens were cut
/// out, and `[redacted]` is longer than the shortest token, so it grew past the limit.
#[test]
fn output_full_of_tokens_stays_within_its_limit() {
    let out = clean_output("ghp_a ".repeat(OUTPUT_MAX).as_bytes());
    assert!(out.len() <= OUTPUT_MAX + '…'.len_utf8(), "{}", out.len());
    assert!(!out.contains("ghp_"), "no token is left");
}

/// Review of the App token at d8a663b: a `gh` that failed to start or ran out of time answered
/// with no data, so its error lost the login it ran with.
#[test]
fn every_failed_action_says_which_login_it_ran_with() {
    let bare = RpcError::internal("gh did not start");
    assert_eq!(with_source(bare, Some("app")).data, Some(json!({"source": "app"})));
    let coded = RpcError::new(-32045, "x").with_data(json!({"reason": "github.app_token"}));
    let data = with_source(coded, Some("keyring")).data.unwrap();
    assert_eq!(data, json!({"reason": "github.app_token", "source": "keyring"}));
    assert_eq!(with_source(RpcError::internal("x"), None).data, None);
}

/// Reads in a loop never keep an action that lands work from starting: with every read slot
/// held, a `token` (a push), an issue or a comment still gets in, and another read does not.
#[test]
fn reads_never_fill_the_slots_a_push_needs() {
    let slots = Arc::new(OwnerSlots::new());
    let read = json!({"action": "read", "repo": "o/r"});
    let reads: Vec<_> =
        (0..READ_SLOTS).map(|_| admit_owner("box", true, &slots, &read).unwrap()).collect();
    let e = admit_owner("box", true, &slots, &read).unwrap_err();
    assert_eq!(e.data.unwrap()["reason"], "github.busy");
    let push = admit_owner("box", true, &slots, &json!({"action": "token"})).unwrap();
    assert_eq!(slots.available_permits(), OWNER_SLOTS - READ_SLOTS - 1);
    drop(push);
    // Unparseable or unknown counts as a read: the stricter lane.
    assert!(admit_owner("box", true, &slots, &json!({})).is_err());
    drop(reads);
    assert_eq!(slots.available_permits(), OWNER_SLOTS);
    assert!(is_read(&json!({"action": "merge"})));
    assert!(!is_read(&json!({"action": "draft_pr"})));
    assert!(!is_read(&json!({"action": "pr_create"})));
    assert!(!is_read(&json!({"action": "land"})));
}

#[test]
fn a_graphql_read_has_a_rest_form_on_the_core_pool_with_the_same_fields() {
    use crate::github_pool::{Pool, pool_of};
    let mut view = req(GithubAction::Read);
    assert_eq!(pool_of(&gh_args(&view)), Pool::Graphql);
    let rest = rest_read_args(&view).unwrap();
    assert_eq!(rest[..2], ["api", "repos/o/r"]);
    assert_eq!(pool_of(&rest), Pool::Core);
    view.issue = Some(3);
    assert_eq!(pool_of(&gh_args(&view)), Pool::Graphql);
    let rest = rest_read_args(&view).unwrap();
    assert_eq!(rest[..2], ["api", "repos/o/r/pulls/3"]);
    assert_eq!(pool_of(&rest), Pool::Core);
    // Every field the `--json` view prints, the REST form prints under the same name.
    let fields = gh_args(&view).iter().find_map(|a| a.strip_prefix("--json=").map(String::from));
    for field in fields.unwrap().split(',') {
        assert!(rest[2].contains(field), "{field} missing from {}", rest[2]);
    }
    let mut write = req(GithubAction::Comment);
    write.issue = Some(3);
    write.body = Some("b".into());
    assert_eq!(rest_read_args(&write), None, "only reads fall back");
}

#[test]
fn only_a_whole_pool_refusal_falls_back() {
    for whole in ["github.budget.pool", "github.budget.floor"] {
        let e = RpcError::new(-32044, "x").with_data(json!({"reason": whole}));
        assert!(pool_refusal(&e), "{whole}");
    }
    for other in ["github.budget.caller", "github.budget.pace", "github.command_failed"] {
        let e = RpcError::new(-32044, "x").with_data(json!({"reason": other}));
        assert!(!pool_refusal(&e), "{other}");
    }
    assert!(!pool_refusal(&RpcError::new(-32044, "x")));
}
