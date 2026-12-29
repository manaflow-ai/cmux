use super::*;

fn file(repo: &str, path: &str, edited: bool, at: u64) -> TouchedFile {
    let edited_at = if edited { at } else { 0 };
    TouchedFile { repo: repo.to_owned(), path: path.to_owned(), edited, at, edited_at }
}

fn candidate(id: &str, files: Vec<TouchedFile>) -> Candidate {
    Candidate {
        session_id: id.to_owned(),
        root: id.to_owned(),
        name: id.to_owned(),
        harness: "codex".to_owned(),
        status: "running".to_owned(),
        updated_at: 1_000,
        files,
        ..Candidate::default()
    }
}

const REPO: &str = "github.com/manaflow-ai/cmux";

#[test]
fn a_remote_url_is_the_same_id_however_it_is_spelled() {
    for url in [
        "https://github.com/Manaflow-AI/cmux.git",
        "git@github.com:manaflow-ai/cmux.git",
        "ssh://git@github.com/manaflow-ai/cmux",
        "https://x-access-token:abc@github.com/manaflow-ai/cmux/",
    ] {
        assert_eq!(remote_id(url).as_deref(), Some(REPO), "{url}");
    }
    assert_eq!(remote_id("/srv/git/cmux.git").as_deref(), Some("/srv/git/cmux.git"));
}

#[test]
fn origin_url_reads_only_the_origin_remote() {
    let config = "[core]\n\tbare = false\n[remote \"upstream\"]\n\turl = https://x/y\n[remote \"origin\"]\n\turl = git@github.com:o/r.git\n\tfetch = +refs/heads/*\n";
    assert_eq!(origin_url(config).as_deref(), Some("git@github.com:o/r.git"));
    assert_eq!(origin_url("[remote \"upstream\"]\n url = a\n"), None);
}

#[test]
fn an_edit_names_its_locations_and_diffs_and_a_read_its_path() {
    let edit = json!({
        "kind": "edit",
        "locations": [{"path": "/r/a.rs", "_meta": {"acpmux": {"canonicalPath": "/real/r/a.rs"}}}],
        "content": [{"type": "diff", "path": "/r/b.rs", "oldText": "", "newText": "x"}],
    });
    assert_eq!(
        paths_of(&edit),
        (vec!["/real/r/a.rs".to_owned(), "/r/b.rs".to_owned()], Some(true))
    );
    let read = json!({"kind": "read", "rawInput": {"file_path": "/r/c.rs"}});
    assert_eq!(paths_of(&read), (vec!["/r/c.rs".to_owned()], Some(false)));
    // A diff makes an edit whatever the kind says (Codex's apply_patch as `other`).
    let patch = json!({"kind": "other", "content": [{"type": "diff", "path": "/r/d.rs"}]});
    assert_eq!(paths_of(&patch).1, Some(true));
    // A shell call names no file; an update with nothing says nothing.
    assert_eq!(paths_of(&json!({"kind": "execute", "rawInput": {"command": "ls"}})).0.len(), 0);
    assert_eq!(paths_of(&json!({"status": "completed"})), (vec![], None));
}

#[test]
fn merge_keeps_one_row_per_file_an_edit_stays_one_and_the_oldest_go_past_the_bound() {
    let mut files = vec![];
    merge(&mut files, file(REPO, "a", true, 5));
    merge(&mut files, file(REPO, "a", false, 9));
    assert_eq!(
        files,
        vec![TouchedFile { at: 9, ..file(REPO, "a", true, 5) }],
        "the edit keeps its time"
    );
    for i in 0..MAX_FILES as u64 {
        merge(&mut files, file(REPO, &format!("f{i}"), false, 100 + i));
    }
    assert_eq!(files.len(), MAX_FILES);
    assert!(!files.iter().any(|f| f.path == "a"), "the least recent went first");
}

#[test]
fn a_session_that_edited_the_same_file_in_another_worktree_matches_first() {
    let q = Query { files: vec![file(REPO, "src/hub.rs", false, 0)], ..Query::default() };
    let editor = candidate("editor", vec![file(REPO, "src/hub.rs", true, 900)]);
    let reader = candidate("reader", vec![file(REPO, "src/hub.rs", false, 950)]);
    let elsewhere =
        candidate("elsewhere", vec![file("github.com/o/other", "src/hub.rs", true, 990)]);
    let mut rows: Vec<Value> =
        [&reader, &editor, &elsewhere].iter().filter_map(|c| row(&q, c, 1_000)).collect();
    rank(&mut rows);
    let names: Vec<&str> = rows.iter().map(|r| r["name"].as_str().unwrap()).collect();
    assert_eq!(names, ["editor", "reader"], "another repository's same path is not the same file");
    assert_eq!(rows[0]["editedInCommon"], 1);
}

#[test]
fn one_edit_in_common_outranks_any_number_of_reads() {
    let paths: Vec<String> = (0..11).map(|i| format!("src/f{i}.rs")).collect();
    let q = Query {
        files: paths.iter().map(|p| file(REPO, p, false, 0)).collect(),
        ..Query::default()
    };
    let reader = candidate("reader", paths.iter().map(|p| file(REPO, p, false, 990)).collect());
    let editor = candidate("editor", vec![file(REPO, "src/f0.rs", true, 900)]);
    let mut rows: Vec<Value> =
        [&reader, &editor].iter().filter_map(|c| row(&q, c, 1_000)).collect();
    rank(&mut rows);
    let names: Vec<&str> = rows.iter().map(|r| r["name"].as_str().unwrap()).collect();
    assert_eq!(names, ["editor", "reader"]);
}

#[test]
fn a_peer_row_ranks_by_its_counts_whatever_score_it_carries() {
    let mut rows = vec![
        json!({"name": "local-reader", "filesInCommon": 3, "editedInCommon": 0, "score": 1u64 << 40}),
        json!({"name": "peer-editor", "filesInCommon": 1, "editedInCommon": 1, "score": 100}),
    ];
    rank(&mut rows);
    assert_eq!(rows[0]["name"], "peer-editor");
}

#[test]
fn a_read_after_an_edit_kept_before_edit_times_is_not_a_recent_edit() {
    let mut files = vec![TouchedFile { edited_at: 0, ..file(REPO, "a", true, 5) }];
    merge(&mut files, file(REPO, "a", false, 900));
    assert_eq!(files[0].at, 900);
    assert!(files[0].edited_since(5));
    assert!(!files[0].edited_since(100), "{:?}", files[0]);
}

#[test]
fn the_asker_and_its_own_sub_sessions_are_not_someone_else() {
    let q = Query {
        files: vec![file(REPO, "a", false, 0)],
        exclude_root: Some("me".to_owned()),
        ..Query::default()
    };
    let mut child = candidate("child", vec![file(REPO, "a", true, 1)]);
    child.root = "me".to_owned();
    assert!(row(&q, &child, 2).is_none());
    assert!(row(&q, &candidate("me", vec![file(REPO, "a", true, 1)]), 2).is_none());
}

#[test]
fn a_recent_read_of_a_file_edited_long_ago_is_a_read_not_a_recent_edit() {
    let mut files = vec![];
    merge(&mut files, file(REPO, "a", true, 100));
    merge(&mut files, file(REPO, "a", false, 900));
    let q = Query { files: vec![file(REPO, "a", false, 0)], since: 500, ..Query::default() };
    let r = row(&q, &candidate("reader", files.clone()), 1_000).unwrap();
    assert_eq!(r["filesInCommon"], 1, "the recent read still counts");
    assert_eq!(r["editedInCommon"], 0, "the edit was before the window");
    assert_eq!(r["files"][0]["edited"], false);
    // A window that holds the edit still sees it.
    let q = Query { since: 50, ..q };
    assert_eq!(row(&q, &candidate("editor", files), 1_000).unwrap()["editedInCommon"], 1);
}

#[test]
fn old_touches_and_idle_old_sessions_do_not_count() {
    let q = Query { files: vec![file(REPO, "a", false, 0)], since: 500, ..Query::default() };
    let mut old = candidate("old", vec![file(REPO, "a", true, 100)]);
    old.updated_at = 100;
    old.status = "idle".to_owned();
    assert!(row(&q, &old, 1_000).is_none());
    // Its file is old but it is running now: it is listed only if something else matches.
    old.status = "running".to_owned();
    assert!(row(&q, &old, 1_000).is_none());
}

#[test]
fn the_same_feature_branch_in_another_clone_matches_but_main_does_not() {
    let mut c = candidate("other-clone", vec![]);
    c.repo = Some(REPO.to_owned());
    c.worktree = Some("/b/cmux".to_owned());
    c.default_branch = Some("main".to_owned());
    let q = |branch: &str| Query {
        repo: Some(REPO.to_owned()),
        branch: Some(branch.to_owned()),
        worktree: Some("/a/cmux".to_owned()),
        ..Query::default()
    };
    c.branch = Some("lane/who-else".to_owned());
    assert_eq!(row(&q("lane/who-else"), &c, 1_000).unwrap()["sameBranch"], true);
    c.branch = Some("main".to_owned());
    assert!(row(&q("main"), &c, 1_000).is_none());
    // The same worktree is "also working here", whatever the branch.
    c.worktree = Some("/a/cmux".to_owned());
    assert_eq!(row(&q("main"), &c, 1_000).unwrap()["sameWorktree"], true);
}

#[test]
fn a_topic_matches_most_of_its_significant_words() {
    let mut c = candidate("lane", vec![]);
    c.title = Some("acpmux: who else edits these crates".to_owned());
    let q = |t: &str| Query { topic: Some(t.to_owned()), ..Query::default() };
    let hit = row(&q("acpmux who else is working on these files"), &c, 1_000);
    assert_eq!(hit.unwrap()["topicWords"], json!(["acpmux"]), "one of one significant word");
    assert!(row(&q("composer markdown paste acpmux"), &c, 1_000).is_none(), "one of four");
}

#[test]
fn a_row_reads_as_one_line() {
    let r = json!({
        "name": "crate-split", "harness": "codex", "host": "my-vm", "branch": "lane/crate-split",
        "pullRequests": ["https://github.com/o/r/pull/123"], "filesInCommon": 5,
        "files": [{"path": "a.rs", "edited": true}, {"path": "b.rs", "edited": false}],
        "agoMs": 12 * 60_000,
    });
    assert_eq!(
        row_line(&r),
        "crate-split (codex on my-vm, lane/crate-split, #123): edited a.rs; read b.rs; +3 more; 12m ago"
    );
}

/// Leo: "chiefs need to be aliased/aliasable and messageable and visible to all other agent
/// sessions". A short-lived turn session that names its answering session (`session.reply_to`)
/// shows it in who-else, so a reader sends to the stable one.
#[test]
fn a_row_names_the_session_that_answers_for_it() {
    let mut c = candidate("optchat-6b68ac4a-1128", vec![]);
    c.title = Some("Chief turn".to_owned());
    let q = Query { topic: Some("chief turn".to_owned()), ..Query::default() };
    let plain = row(&q, &c, 1_000).expect("a topic match");
    assert!(plain.get("replyTo").is_none_or(Value::is_null), "{plain}");
    assert!(!row_line(&plain).contains('→'), "{}", row_line(&plain));
    c.reply_to = Some("chief".to_owned());
    let tagged = row(&q, &c, 1_000).expect("a topic match");
    assert_eq!(tagged["replyTo"], "chief");
    assert_eq!(
        row_line(&tagged),
        "optchat-6b68ac4a-1128 → chief (codex): working on \"Chief turn\"; now"
    );
}

#[test]
fn a_topic_match_reads_as_what_the_session_works_on_never_its_words() {
    let r = |title: Option<&str>| {
        json!({
            "name": "swift-generated", "harness": "codex", "title": title, "filesInCommon": 0,
            "files": [], "topicWords": ["above", "background", "message", "rows", "tasks"],
            "agoMs": 3 * 3_600_000,
        })
    };
    assert_eq!(
        row_line(&r(Some("Regenerate the Swift action surfaces"))),
        "swift-generated (codex): working on \"Regenerate the Swift action surfaces\"; 3h ago"
    );
    assert_eq!(row_line(&r(None)), "swift-generated (codex): working on something similar; 3h ago");
    assert!(!row_line(&r(None)).contains("background"), "no matched word reaches the text");
}

#[test]
fn a_worktree_and_its_clone_key_a_file_by_repository_and_path() {
    let dir = tempfile::tempdir().unwrap();
    let main = dir.path().join("main");
    let common = main.join(".git");
    std::fs::create_dir_all(common.join("worktrees/wt")).unwrap();
    std::fs::create_dir_all(common.join("refs/remotes/origin")).unwrap();
    std::fs::write(common.join("config"), "[remote \"origin\"]\n\turl = git@github.com:o/r.git\n")
        .unwrap();
    std::fs::write(common.join("refs/remotes/origin/HEAD"), "ref: refs/remotes/origin/trunk\n")
        .unwrap();
    std::fs::write(common.join("worktrees/wt/commondir"), "../..\n").unwrap();
    let wt = dir.path().join("wt");
    std::fs::create_dir_all(wt.join("src")).unwrap();
    std::fs::write(wt.join(".git"), format!("gitdir: {}\n", common.join("worktrees/wt").display()))
        .unwrap();
    let a = key_of(&main.join("src/a.rs").to_string_lossy());
    let b = key_of(&wt.join("src/a.rs").to_string_lossy());
    assert_eq!(a, ("github.com/o/r".to_owned(), "src/a.rs".to_owned()));
    assert_eq!(a, b);
    assert_eq!(repo_of(&wt).unwrap().default_branch.as_deref(), Some("trunk"));
    let outside = key_of("/nowhere/x.rs");
    assert_eq!(outside, (String::new(), "/nowhere/x.rs".to_owned()));
}

#[test]
fn remote_id_edge_cases_match_canonical_normalization() {
    assert_eq!(
        remote_id("git@github.com:Org/Repo.git.git/").as_deref(),
        Some("github.com/org/repo")
    );
    assert_eq!(remote_id("user@host.git:/").as_deref(), Some("host"));
    assert_eq!(remote_id("git@github.com:.git").as_deref(), Some("github.com/"));
    // Context-sensitive Unicode casefolding (Greek final sigma) matches whole-string to_lowercase().
    assert_eq!(remote_id("https://host/ΟΔΟΣ.git").as_deref(), Some("host/οδος"));
    assert_eq!(
        remote_id("ssh://git@github.com:22/Org/Repo.git").as_deref(),
        Some("github.com:22/org/repo")
    );
    assert_eq!(
        remote_id("https://github.com:/Org/Repo.git").as_deref(),
        Some("github.com/org/repo")
    );
    assert_eq!(
        origin_url("[remote \"origin\"]\n\turl = git@github.com:o/r.git\n").as_deref(),
        Some("git@github.com:o/r.git")
    );
    assert_eq!(
        origin_url("[remote\"origin\"]\nurl = https://github.com/o/r\n").as_deref(),
        Some("https://github.com/o/r")
    );
}

#[test]
fn row_topic_matching_handles_unicode_and_long_tokens() {
    let now = 1_770_000_000_000u64;
    let long_tok = "a".repeat(80);
    let q = Query {
        topic: Some(format!("keep {long_tok}")),
        since: now - 10_000,
        ..Default::default()
    };
    let c = Candidate {
        session_id: "s1".into(),
        root: "r1".into(),
        name: "worker".into(),
        // U+212A Kelvin sign lowercases to ASCII 'k'.
        title: Some(format!("\u{212A}eep {}", long_tok.to_uppercase())),
        status: "running".into(),
        updated_at: now,
        ..Default::default()
    };
    let r = row(&q, &c, now).expect("should match both Kelvin-sign word and >64B token");
    let words: Vec<&str> =
        r["topicWords"].as_array().unwrap().iter().filter_map(Value::as_str).collect();
    assert_eq!(words, vec![long_tok.as_str(), "keep"]);
}
