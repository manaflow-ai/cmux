use super::*;

fn repos(list: &[&str]) -> Vec<String> {
    list.iter().map(|r| (*r).to_owned()).collect()
}

#[test]
fn a_request_takes_each_kind_and_bounds_its_repositories() {
    let request = parse(&json!({"kind": "run", "id": "47442234064",
        "repos": ["o/a", "O/A", "o/b", "o/c", "o/d", "o/e", "o/f", "o/g"]}))
    .unwrap();
    assert_eq!(request.id, Id::Run(47442234064));
    assert_eq!(request.repos, repos(&["o/a", "o/b", "o/c", "o/d", "o/e", "o/f"]));
    let commit = parse(&json!({"kind": "commit", "id": "3A7BD3E", "repos": ["o/a"]})).unwrap();
    assert_eq!(commit.id, Id::Commit("3a7bd3e".to_owned()));
    let number = parse(&json!({"kind": "number", "id": 12, "repos": ["o/a"]})).unwrap();
    assert_eq!(number.id, Id::Number(12));
}

#[test]
fn a_request_refuses_what_is_not_an_id_or_a_repository() {
    for params in [
        json!({"kind": "run", "id": "12ab", "repos": ["o/a"]}),
        json!({"kind": "run", "id": "0123456789", "repos": ["o/a"]}),
        json!({"kind": "commit", "id": "abc12", "repos": ["o/a"]}),
        json!({"kind": "commit", "id": "zzzzzzz", "repos": ["o/a"]}),
        json!({"kind": "number", "id": "12345678901", "repos": ["o/a"]}),
        json!({"kind": "user", "id": "1", "repos": ["o/a"]}),
        json!({"kind": "run", "id": "47442234064", "repos": []}),
        json!({"kind": "run", "id": "47442234064", "repos": ["-o/a"]}),
        json!({"kind": "run", "id": "47442234064", "repos": ["../x"]}),
    ] {
        assert!(parse(&params).is_err(), "{params}");
    }
}

#[test]
fn each_probe_reads_only_its_one_repository() {
    let run = probe("manaflow-ai/cmux", &Id::Run(47442234064));
    assert_eq!(run.method, "GET");
    assert_eq!(run.scope, Scope::Checks);
    assert_eq!(run.repo, "manaflow-ai/cmux");
    assert_eq!(
        run.path,
        "repos/manaflow-ai/cmux/actions/runs/47442234064?exclude_pull_requests=true"
    );
    let commit = probe("o/a", &Id::Commit("3a7bd3e".to_owned()));
    assert_eq!((commit.path.as_str(), commit.scope), ("graphql", Scope::Commits));
    assert_eq!(
        commit.body.as_ref().unwrap()["variables"],
        json!({"owner": "o", "name": "a", "sha": "3a7bd3e"})
    );
    let number = probe("o/a", &Id::Number(7));
    assert_eq!(number.scope, Scope::Pulls);
    assert_eq!(number.body.as_ref().unwrap()["variables"]["number"], json!(7));
    // Every probe only reads.
    for plan in [run, commit, number] {
        assert!(!plan.scope.writes());
        if let Some(body) = &plan.body {
            assert!(body["query"].as_str().unwrap().starts_with("query"));
        }
    }
}

#[test]
fn a_run_is_found_missing_or_unknown() {
    let id = Id::Run(47442234064);
    let body = r#"{"id":47442234064,"name":"Nightly macOS build","display_title":"Nightly macOS build","status":"completed","conclusion":"success","html_url":"https://github.com/manaflow-ai/cmux/actions/runs/47442234064"}"#;
    assert_eq!(
        classify(&id, "manaflow-ai/cmux", true, Some(200), body),
        Probe::Found(Found {
            url: "https://github.com/manaflow-ai/cmux/actions/runs/47442234064".to_owned(),
            title: Some("Nightly macOS build".to_owned()),
            state: Some("success".to_owned()),
        })
    );
    assert_eq!(
        classify(&id, "o/a", false, Some(404), r#"{"message":"Not Found"}"#),
        Probe::Missing
    );
    assert_eq!(
        classify(&id, "o/a", false, Some(403), r#"{"message":"rate limit"}"#),
        Probe::Unknown
    );
    assert_eq!(classify(&id, "o/a", false, None, ""), Probe::Unknown);
    // Another run's record is no answer about this one.
    assert_eq!(classify(&id, "o/a", true, Some(200), r#"{"id":1}"#), Probe::Unknown);
}

#[test]
fn a_commit_or_number_is_found_or_missing_from_graphql() {
    let sha = Id::Commit("3a7bd3e".to_owned());
    let found = r#"{"data":{"repository":{"object":{"oid":"3a7bd3e0000000000000000000000000000000aa","url":"x","messageHeadline":"Fix it"}}}}"#;
    let Probe::Found(found) = classify(&sha, "o/a", true, Some(200), found) else { panic!() };
    assert_eq!(found.url, "https://github.com/o/a/commit/3a7bd3e0000000000000000000000000000000aa");
    assert_eq!(found.title.as_deref(), Some("Fix it"));
    assert_eq!(
        classify(&sha, "o/a", true, Some(200), r#"{"data":{"repository":{"object":null}}}"#),
        Probe::Missing
    );
    // A tree with that prefix answers an empty object.
    assert_eq!(
        classify(&sha, "o/a", true, Some(200), r#"{"data":{"repository":{"object":{}}}}"#),
        Probe::Missing
    );
    // A repository this login cannot see.
    let unseen = r#"{"data":{"repository":null},"errors":[{"type":"NOT_FOUND"}]}"#;
    assert_eq!(classify(&sha, "o/a", true, Some(200), unseen), Probe::Missing);
    assert_eq!(
        classify(&sha, "o/a", false, Some(200), r#"{"errors":[{"type":"NOT_FOUND"}]}"#),
        Probe::Missing
    );
    assert_eq!(
        classify(&sha, "o/a", false, Some(200), r#"{"errors":[{"type":"RATE_LIMITED"}]}"#),
        Probe::Unknown
    );

    let number = Id::Number(7);
    let pr = r#"{"data":{"repository":{"issueOrPullRequest":{"__typename":"PullRequest","url":"https://github.com/o/a/pull/7","title":"Add it","state":"MERGED"}}}}"#;
    let Probe::Found(found) = classify(&number, "o/a", true, Some(200), pr) else { panic!() };
    assert_eq!(
        (found.url.as_str(), found.state.as_deref()),
        ("https://github.com/o/a/pull/7", Some("merged"))
    );
    let none =
        r#"{"data":{"repository":{"issueOrPullRequest":null}},"errors":[{"type":"NOT_FOUND"}]}"#;
    assert_eq!(classify(&number, "o/a", true, Some(200), none), Probe::Missing);
}

#[test]
fn the_cache_keeps_each_answer_for_its_kind_and_stays_bounded() {
    let mut cache = Cache::default();
    let now = Instant::now();
    let id = Id::Run(1_000_000);
    let found = Probe::Found(Found { url: "u".to_owned(), title: None, state: None });
    cache.put("O/A", &id, found.clone(), now);
    cache.put("o/b", &id, Probe::Missing, now);
    cache.put("o/c", &id, Probe::Unknown, now);
    // Case does not make another repository.
    assert_eq!(cache.get("o/a", &id, now), Some(found.clone()));
    let later = |d: Duration| now + d + Duration::from_secs(1);
    assert_eq!(cache.get("o/c", &id, later(UNKNOWN_TTL)), None);
    assert_eq!(cache.get("o/b", &id, later(UNKNOWN_TTL)), Some(Probe::Missing));
    assert_eq!(cache.get("o/b", &id, later(MISSING_TTL)), None);
    assert_eq!(cache.get("o/a", &id, later(MISSING_TTL)), Some(found));
    assert_eq!(cache.get("o/a", &id, later(FOUND_TTL)), None);
    // Another id in the same repository is its own answer.
    assert_eq!(cache.get("o/a", &Id::Number(1_000_000), now), None);

    for n in 0..(CACHE_MAX as u64 + 50) {
        cache.put("o/a", &Id::Number(n + 1), Probe::Missing, now + Duration::from_millis(n));
    }
    assert!(cache.len() <= CACHE_MAX);
}

#[test]
fn the_reply_lists_every_repository_that_has_it_in_order() {
    let found = |url: &str| {
        Probe::Found(Found { url: url.to_owned(), title: Some("t".to_owned()), state: None })
    };
    let reply = reply(
        &repos(&["o/a", "o/b", "o/c", "o/d"]),
        &[
            Probe::Missing,
            found("https://github.com/o/b/x"),
            Probe::Unknown,
            found("https://github.com/o/d/x"),
        ],
    );
    assert_eq!(
        reply,
        json!({"candidates": [
            {"repo": "o/b", "url": "https://github.com/o/b/x", "title": "t", "state": null},
            {"repo": "o/d", "url": "https://github.com/o/d/x", "title": "t", "state": null},
        ], "unknown": ["o/c"]})
    );
}
