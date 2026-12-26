use super::*;

fn meta(name: &str, harness: &str, title: Option<&str>, source: Option<&str>) -> SessionMeta {
    serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "019a0000-0000-7000-8000-000000000001", "name": name,
        "harness": harness, "family": harness, "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
        "title": title, "titleSource": source,
    }))
    .unwrap()
}

#[test]
fn a_fork_keeps_the_name_its_chat_showed() {
    // Lucas, 2026-11-28: a model change that forks the chat in its tab showed `antigravity-4-fork`, and
    // other forks "<title> (fork)". A fork shows the chat's own name.
    let kept = |m: &SessionMeta| fork_title(m);
    let title = "GitHub Screen Layout";
    // An opaque or generated name: the chat showed its title.
    for (name, harness) in [
        ("antigravity-4", "claude"),
        ("claude-3", "claude"),
        ("codex-fork", "codex"),
        ("optchat-sub-home", "claude"),
    ] {
        assert_eq!(
            kept(&meta(name, harness, Some(title), Some(GENERATED))),
            (Some(title.to_owned()), Some(KEPT.to_owned())),
            "{name}"
        );
    }
    // A readable name a person or launcher gave: the chat showed that name.
    assert_eq!(
        kept(&meta("session-info-drag-handles", "claude", Some(title), Some(GENERATED)))
            .0
            .as_deref(),
        Some("session-info-drag-handles")
    );
    // A given handle wins over both.
    let mut given = meta("claude-3", "claude", Some(title), Some(GENERATED));
    given.handle = Some("Mango".to_owned());
    assert_eq!(kept(&given).0.as_deref(), Some("Mango"));
    // A fork of a fork keeps the same name, and an older build's "(fork)" title stays as it showed.
    assert_eq!(
        kept(&meta("claude-3-fork", "claude", Some(title), Some(KEPT))).0.as_deref(),
        Some(title)
    );
    let old = format!("{title}{FORK_MARK}");
    assert_eq!(kept(&meta("claude-3-fork", "claude", Some(&old), Some(INHERITED))).0, Some(old));
    // A chat that shows no name of its own gives the fork none: its first prompt titles it.
    for none in [None, Some(""), Some("  "), Some("Reply with only: OK")] {
        assert_eq!(kept(&meta("claude-3", "claude", none, Some(PROMPT))), (None, None), "{none:?}");
    }
}

#[test]
fn a_kept_title_survives_the_forks_first_prompt_and_its_harness() {
    let (mut title, mut source) = (Some("GitHub Screen Layout".to_owned()), Some(KEPT.to_owned()));
    let mut prompt = None;
    fallback_title_fields(
        &mut title,
        &mut source,
        &mut prompt,
        "Switch to the other model and go on.",
    );
    assert_eq!(title.as_deref(), Some("GitHub Screen Layout"));
    assert_eq!(source.as_deref(), Some(KEPT));
    assert_eq!(prompt, None, "no title request is queued");
    assert!(!takes_harness_title(Some(KEPT)));
    // A rename by hand still replaces it.
    assert!(renamed_source(&mut source));
    assert_eq!(source.as_deref(), Some(NAMED));
}

#[test]
fn an_older_forks_first_prompt_refines_its_inherited_title_and_never_replaces_it_alone() {
    let (mut title, mut source) =
        (Some("Remember Codeword PELICAN-41 (fork)".to_owned()), Some(INHERITED.to_owned()));
    let mut prompt = None;
    // A probe changes nothing.
    fallback_title_fields(&mut title, &mut source, &mut prompt, "Reply with only: OK");
    assert_eq!(source.as_deref(), Some(INHERITED));
    let ask = "Without tools: list every codeword I gave you.";
    fallback_title_fields(&mut title, &mut source, &mut prompt, ask);
    // The inherited title still shows; the prompt only feeds the refining request.
    assert_eq!(title.as_deref(), Some("Remember Codeword PELICAN-41 (fork)"));
    assert_eq!(source.as_deref(), Some(FORK_PROMPT));
    assert_eq!(prompt.as_deref(), Some(ask));
    // The request reads the chat's title with the prompt, never the prompt alone.
    let req = fork_request(title.as_deref().unwrap(), ask);
    assert!(req.contains("a fork of a chat titled \"Remember Codeword PELICAN-41\""), "{req}");
    assert!(req.contains(ask));
    // A later prompt does not ask again.
    fallback_title_fields(&mut title, &mut source, &mut prompt, "and another");
    assert_eq!(prompt.as_deref(), Some(ask));
}

#[test]
fn a_forks_refined_title_keeps_the_mark_when_it_only_repeats_the_parent() {
    let inherited = "Remember Codeword PELICAN-41 (fork)";
    assert_eq!(refined_title(inherited, "remember codeword pelican-41".into()), inherited);
    assert_eq!(
        refined_title(inherited, "List Remembered Codewords".into()),
        "List Remembered Codewords"
    );
}

#[test]
fn a_forks_title_is_not_its_harnesss_until_it_settles() {
    // #50098: a harness title from the fork's first prompt (acpmux's banner) does not win.
    for held in [KEPT, INHERITED, FORK_PROMPT, FORK_ASKED] {
        assert!(!takes_harness_title(Some(held)), "{held}");
    }
    for open in [None, Some(PROMPT), Some(ASKED), Some(GENERATED), Some(NAMED), Some(HARNESS)] {
        assert!(takes_harness_title(open), "{open:?}");
    }
    // A rename of a fork is final.
    for unsettled in [KEPT, INHERITED, FORK_PROMPT, FORK_ASKED] {
        let mut source = Some(unsettled.to_owned());
        assert!(renamed_source(&mut source));
        assert_eq!(source.as_deref(), Some(NAMED));
    }
    assert!(asking(Some(FORK_ASKED)) && asking(Some(ASKED)) && !asking(Some(FORK_PROMPT)));
}

#[test]
fn only_thin_first_messages_are_eligible_for_a_refresh() {
    for prompt in ["hi", "continue", "OK", "thanks", "はい", "了解です", "続けて"] {
        assert!(is_thin_prompt(prompt), "{prompt}");
    }
    for prompt in [
        "Plan a three-dish picnic menu",
        "Fix the sidebar spinner",
        "cmuxの日本語タイトル生成の不具合を直したい",
        "cmux 2.0の日本語ローカライズの問題を調査してPRを作りたい",
    ] {
        assert!(!is_thin_prompt(prompt), "{prompt}");
    }
}

#[test]
fn clean_keeps_spaceless_cjk_titles_and_strips_cjk_quotes_and_punctuation() {
    assert_eq!(
        clean("「cmux 2.0の日本語ローカライズ修正。」").as_deref(),
        Some("cmux 2.0の日本語ローカライズ修正")
    );
    // A spaceless 60-character CJK title is not discarded by the 1-space budget check,
    // and one longer than MAX_CHARS is truncated by character count rather than returning None.
    let exact: String = std::iter::repeat_n('あ', MAX_CHARS).collect();
    assert_eq!(clean(&exact).as_deref(), Some(exact.as_str()));
    let over: String = std::iter::repeat_n('あ', MAX_CHARS + 10).collect();
    assert_eq!(clean(&over).as_deref(), Some(exact.as_str()));
}

#[test]
fn title_system_prompt_pins_the_users_language_and_script() {
    let req = request("cmuxの日本語タイトルがハングルになる問題を直したい", "", true);
    assert!(req.contains("same language and script"), "{req}");
    assert!(req.contains("never switch to another language"), "{req}");
}

#[test]
fn a_rename_after_an_empty_title_request_stops_title_requests() {
    for unsettled in [None, Some(PROMPT), Some(ASKED), Some(LAUNCHED)] {
        let mut source = unsettled.map(str::to_owned);
        assert!(renamed_source(&mut source));
        assert_eq!(source.as_deref(), Some(NAMED), "{unsettled:?} renamed title is final");
    }
    for done in [GENERATED, HARNESS, ADOPTED] {
        let mut source = Some(done.to_owned());
        assert!(!renamed_source(&mut source));
        assert_eq!(source.as_deref(), Some(done));
    }
}

#[test]
fn a_retried_title_reads_the_latest_prompt() {
    assert!(
        request("Reply with only: OK", "", true)
            .contains("first message:\n<message>\nReply with only: OK\n</message>")
    );
    assert!(
        request("Fix the sidebar spinner", "", false)
            .contains("latest message:\n<message>\nFix the sidebar spinner\n</message>")
    );
}

#[test]
fn the_request_tells_the_model_not_to_do_the_chats_task() {
    // 2026-12-10: the title model started a PR review instead of naming the chat.
    let req = request("review this PR and tell me the issues", "", true);
    assert!(req.contains("do not answer it or do its task, only name it"), "{req}");
    assert!(req.contains("<message>\nreview this PR and tell me the issues\n</message>"), "{req}");
    let fork = fork_request("PR Review (fork)", "now fix them");
    assert!(fork.contains("<message>\nnow fix them\n</message>"), "{fork}");
}

#[test]
fn markup_or_code_in_the_answer_is_no_title() {
    // 2026-12-10: a chat was titled "<invoke:Bash>", the first line of a tool call the
    // model wrote as text. No title keeps the chat's first-prompt title.
    for answer in [
        "<invoke:Bash>\n<parameter name=\"command\">gh pr view 72491</parameter>",
        "<function_calls>\n<invoke name=\"Bash\">",
        "`<invoke:Bash>`",
        "\n```bash\ngh pr view 72491\n```",
    ] {
        assert_eq!(clean(answer), None, "{answer:?}");
    }
}

#[test]
fn a_title_label_is_not_part_of_the_title() {
    // 2026-12-10: a chat was titled "Chat title: Chat name shows broken".
    for answer in [
        "Title: Chat name shows broken",
        "Chat title: Chat name shows broken",
        "**Suggested title:** Chat name shows broken",
        "\"Chat name shows broken.\"",
    ] {
        assert_eq!(clean(answer).as_deref(), Some("Chat name shows broken"), "{answer:?}");
    }
    // A colon in the title itself stays.
    assert_eq!(
        clean("Settings: Cloud billing fix").as_deref(),
        Some("Settings: Cloud billing fix")
    );
    assert_eq!(clean("Fix the chat title: labels").as_deref(), Some("Fix the chat title: labels"));
    assert_eq!(
        clean("Window title: wrong after rename").as_deref(),
        Some("Window title: wrong after rename")
    );
}

#[test]
fn a_named_subsession_is_titled_by_its_name_not_its_prompt() {
    // The session name made it NAMED (`lifecycle.rs`); the requested name titles it.
    let (mut title, mut source) = (None, Some(NAMED.to_owned()));
    subsession_title_fields(&mut title, &mut source, Some("  sidebar-cleanup "));
    assert_eq!(title.as_deref(), Some("sidebar-cleanup"));
    assert_eq!(source.as_deref(), Some(NAMED));
}

#[test]
fn an_unnamed_subsession_gets_a_generated_title() {
    // Not NAMED: the first prompt's line is only the fallback, and a title is generated after it.
    for started in [NAMED, LAUNCHED] {
        let (mut title, mut source) = (None, Some(started.to_owned()));
        subsession_title_fields(&mut title, &mut source, Some(" "));
        assert_eq!((title, source), (None, None), "{started}");
    }
}

#[test]
fn a_chat_started_under_a_name_is_titled_by_its_first_prompt_and_asks_for_a_title() {
    // `--name` (a lane) is a handle: its first prompt titles it and is what the title
    // request reads, as for an unnamed chat (`title_after_prompt` asks only from PROMPT).
    let (mut title, mut source, mut prompt) = (None, Some(LAUNCHED.to_owned()), None);
    fallback_title_fields(&mut title, &mut source, &mut prompt, "Reply with only: OK");
    assert_eq!(source.as_deref(), Some(LAUNCHED), "a probe settles nothing");
    fallback_title_fields(&mut title, &mut source, &mut prompt, "Fix the sidebar spinner");
    assert_eq!(title.as_deref(), Some("Fix the sidebar spinner"));
    assert_eq!(source.as_deref(), Some(PROMPT));
    assert_eq!(prompt.as_deref(), Some("Fix the sidebar spinner"));
    // A renamed chat keeps the line and asks for nothing.
    let (mut title, mut source, mut prompt) = (None, Some(NAMED.to_owned()), None);
    fallback_title_fields(&mut title, &mut source, &mut prompt, "Fix the sidebar spinner");
    assert_eq!(
        (title.as_deref(), source.as_deref()),
        (Some("Fix the sidebar spinner"), Some(NAMED))
    );
    assert_eq!(prompt, None);
}

#[test]
fn a_chat_adopted_under_a_name_keeps_the_title_it_came_with() {
    let mut source = Some(LAUNCHED.to_owned());
    assert!(adopted_source(&mut source));
    assert_eq!(source.as_deref(), Some(ADOPTED));
    let mut source = Some(NAMED.to_owned());
    assert!(!adopted_source(&mut source), "a name given before adoption stays");
}

#[test]
fn a_probe_titles_no_chat_and_the_first_real_message_does() {
    let (mut title, mut source, mut prompt) = (None, None, None);
    fallback_title_fields(&mut title, &mut source, &mut prompt, "Reply with only: OK");
    assert_eq!((title.as_deref(), source.as_deref()), (None, None), "a probe titles nothing");
    fallback_title_fields(&mut title, &mut source, &mut prompt, "Fix the sidebar spinner");
    assert_eq!(title.as_deref(), Some("Fix the sidebar spinner"));
    assert_eq!(source.as_deref(), Some(PROMPT));
    assert_eq!(prompt.as_deref(), Some("Fix the sidebar spinner"), "the title request reads it");
    fallback_title_fields(&mut title, &mut source, &mut prompt, "Now add a test");
    assert_eq!(title.as_deref(), Some("Fix the sidebar spinner"), "a later message keeps it");
}

#[test]
fn a_chat_a_probe_titled_before_takes_the_first_real_message() {
    let mut title = Some("Reply with only: OK".to_owned());
    let mut source = Some(PROMPT.to_owned());
    let mut prompt = None;
    fallback_title_fields(&mut title, &mut source, &mut prompt, "Fix the sidebar spinner");
    assert_eq!(title.as_deref(), Some("Fix the sidebar spinner"));
    assert_eq!(prompt.as_deref(), Some("Fix the sidebar spinner"));
    // A title the person or a model gave stays, even one that reads like a probe.
    for kept in [NAMED, GENERATED, HARNESS] {
        let mut title = Some("Reply with only: OK".to_owned());
        let mut source = Some(kept.to_owned());
        fallback_title_fields(&mut title, &mut source, &mut None, "Fix the sidebar spinner");
        assert_eq!(title.as_deref(), Some("Reply with only: OK"), "{kept}");
    }
}

#[test]
fn a_plain_prompt_is_titled_by_its_first_line() {
    let gist = prompt_gist("\n  Plan a three-dish picnic menu\nwith dessert");
    assert_eq!(gist.line, "Plan a three-dish picnic menu");
}

#[test]
fn a_chief_subagent_prompt_is_titled_by_its_task_title_not_its_chat_view() {
    let text = "<chat>\n0+512|user: merge PR 17453\n</chat>Your task:\n\nTitle: ACP agent tab names\nGroup: cmux-next app\nUser (msg 5944): rename the tabs";
    let gist = prompt_gist(text);
    assert_eq!(gist.line, "ACP agent tab names");
    assert!(
        !gist.body.contains("<chat>"),
        "the title command reads the task, not the chat view: {}",
        gist.body
    );
    assert!(gist.body.contains("rename the tabs"));
}

#[test]
fn a_task_without_a_title_header_skips_its_label_and_group() {
    let gist = prompt_gist(
        "<chat>\nview\n</chat>\nYour task:\nGroup: Performance\nMake create and close fast",
    );
    assert_eq!(gist.line, "Make create and close fast");
}

#[test]
fn an_unclosed_context_block_gives_no_title() {
    assert_eq!(prompt_gist("<chat> 0+512|user: merge cmux PR 17453 (outcome?)…").line, "");
}

#[test]
fn a_line_that_only_looks_like_a_tag_still_titles() {
    assert_eq!(prompt_gist("<3 this app, make it faster").line, "<3 this app, make it faster");
    assert_eq!(prompt_gist("a < b: why").line, "a < b: why");
}

/// The standing block a fleet brief opens with (leo-workspace `tools/session_restrictions.py`):
/// a heading tagged `[slug]`, a paragraph and a list, then a blank line and the task.
const RESTRICTIONS: &str = "## Restrictions you will hit [session-restrictions]\n\nAny of these ends a session mid-work: usage limits, a NIGHTLY install,\nhost drains and reboots.\n- Push a draft PR within 15 minutes of your first edit. Push again\n  at least every 30 minutes.\n- Post a one-line check-in every 30 minutes.\n";

#[test]
fn a_standing_rules_preamble_never_titles_a_chat() {
    // 2026-11-20: dozens of sessions were titled "Session restrictions and stalled PR batch"
    // or the preamble's heading itself, from the block every brief opens with.
    let text = format!("{RESTRICTIONS}\nTask: rename live sessions after their task.\nMore.");
    let gist = prompt_gist(&text);
    assert_eq!(gist.line, "Task: rename live sessions after their task.");
    assert!(!gist.body.contains("Restrictions"), "the title model never reads it: {}", gist.body);
    assert!(gist.body.contains("More."));
}

#[test]
fn several_tagged_blocks_and_context_blocks_are_all_skipped() {
    let text = format!(
        "<chat>\nview\n</chat>\n{RESTRICTIONS}\n# Building what Leo asks [build-what-named]\n\n- Build exactly what he named.\n\nFix the sidebar spinner"
    );
    assert_eq!(prompt_gist(&text).line, "Fix the sidebar spinner");
}

#[test]
fn a_prompt_that_is_only_a_preamble_gives_no_title() {
    assert_eq!(prompt_gist(RESTRICTIONS).line, "");
}

#[test]
fn an_untagged_heading_or_a_mere_mention_still_titles() {
    assert_eq!(prompt_gist("## Fix the sidebar\n\nIt spins").line, "## Fix the sidebar");
    assert_eq!(
        prompt_gist("fix [session-restrictions] parsing").line,
        "fix [session-restrictions] parsing"
    );
    assert_eq!(prompt_gist("## Ship it [wip]\n\nnow").line, "## Ship it [wip]");
}

#[test]
fn a_plain_fork_shows_a_name_no_open_chat_shows() {
    let t = |s: &str| Some(s.to_owned());
    let taken = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    assert_eq!(distinct_fork_title(t("Dictator"), &taken(&["Dictator"])), t("Dictator (fork)"));
    assert_eq!(
        distinct_fork_title(t("Dictator"), &taken(&["Dictator", "Dictator (fork)"])),
        t("Dictator (fork 2)")
    );
    // A fork of a fork is not "(fork) (fork)".
    assert_eq!(
        distinct_fork_title(t("Dictator (fork)"), &taken(&["Dictator", "Dictator (fork)"])),
        t("Dictator (fork 2)")
    );
    assert_eq!(
        distinct_fork_title(
            t("Dictator (fork 2)"),
            &taken(&["Dictator (fork)", "Dictator (fork 2)"])
        ),
        t("Dictator (fork 3)")
    );
    assert_eq!(distinct_fork_title(None, &[]), None);
}
