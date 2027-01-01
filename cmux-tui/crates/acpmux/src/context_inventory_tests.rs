use super::*;
use crate::config::ContextOverrides;

#[test]
fn inventory_preserves_harness_counts_and_marks_cmux_text_editable() {
    let mut meta: SessionMeta = serde_json::from_value(json!({"schema":"acpmux.session.v1","id":"s","name":"s","harness":"claude","cwd":"/repo","status":"idle","createdAt":0,"updatedAt":0})).unwrap();
    meta.context_breakdown = Some(
        json!({"categories":[{"id":"system_prompt","name":"System prompt","tokens":20,"kind":"used"}],"totalTokens":20,"maxTokens":100}).into(),
    );
    let mut cfg = Config::default();
    cfg.context_overrides.user = Some("read concurrently".into());
    meta.cmux_context = Some(snapshot(&cfg, &meta.cwd));
    let got = inventory(&meta, &cfg);
    assert_eq!(got.total_tokens, 20);
    assert_eq!(got.provider_total_tokens, Some(20));
    assert!(got.parts.iter().any(|p| p.source == "harness" && p.tokens == 20 && !p.editable));
    assert!(got.parts.iter().any(|p| p.source == "cmux-user" && p.editable));
}

#[test]
fn a_remote_viewer_gets_counts_but_no_local_paths_or_cmux_text() {
    let mut meta: SessionMeta = serde_json::from_value(json!({"schema":"acpmux.session.v1","id":"s","name":"s","harness":"claude","cwd":"/Users/me/repo","status":"idle","createdAt":0,"updatedAt":0})).unwrap();
    meta.context_breakdown = Some(
        json!({
            "categories":[{"id":"memory","name":"Memory files","tokens":30,"kind":"used"}],
            "memoryFiles":[{"path":"/Users/me/.claude/CLAUDE.md","tokens":30}],
            "totalTokens":30,"maxTokens":100
        })
        .into(),
    );
    let mut cfg = Config::default();
    cfg.context_overrides.user = Some("read concurrently".into());
    meta.cmux_context = Some(snapshot(&cfg, &meta.cwd));
    let mut got = inventory(&meta, &cfg);
    redact_for_remote(&mut got);
    let memory = got.parts.iter().find(|p| p.source == "memory").expect("memory part");
    assert_eq!(memory.tokens, 30);
    assert_eq!(memory.label, "CLAUDE.md");
    let wire = serde_json::to_string(&got).unwrap();
    assert!(!wire.contains("/Users/me"), "a local path reached a remote viewer: {wire}");
    assert!(!wire.contains("read concurrently"), "cmux text reached a remote viewer: {wire}");
    assert!(!got.can_edit_overrides);
}

#[test]
fn inventory_keeps_snapshot_and_does_not_sum_overlapping_details() {
    let mut meta: SessionMeta = serde_json::from_value(json!({"schema":"acpmux.session.v1","id":"s","name":"s","harness":"codex","cwd":"/repo","status":"idle","createdAt":0,"updatedAt":0})).unwrap();
    let mut cfg = Config::default();
    cfg.context_overrides.user = Some("user text".into());
    cfg.context_overrides.set("project", Some(&meta.cwd), Some("project text".into())).unwrap();
    meta.cmux_context = Some(snapshot(&cfg, &meta.cwd));
    cfg.context_overrides.set("project", Some(&meta.cwd), Some("future text".into())).unwrap();
    meta.context_breakdown = Some(
        json!({"categories":[{"id":"skills","name":"Skills","tokens":10}],"skills":[{"name":"reading","tokens":10}],"totalTokens":10}).into(),
    );
    let got = inventory(&meta, &cfg);
    assert_eq!(got.total_tokens, 10);
    assert_eq!(got.provider_total_tokens, Some(10));
    assert_eq!(got.cmux_tokens, estimated_tokens("project text"));
    assert!(got.parts.iter().any(|p| p.source == "skill" && p.tokens == 10));
    assert!(!got.parts.iter().any(|p| p.source == "cmux-user"));
    assert!(got.parts.iter().any(|p| p.text.as_deref() == Some("project text")));
    assert_eq!(got.overrides.project.as_deref(), Some("future text"));
    // ACP harnesses such as Codex can report aggregate usage without a breakdown.
    meta.context_breakdown = None;
    meta.usage = Some(json!({"used":42,"size":200000}).into());
    let usage = inventory(&meta, &cfg);
    assert_eq!(usage.provider_total_tokens, Some(42));
    assert_eq!(usage.total_tokens, 42);
    assert_eq!(usage.max_tokens, Some(200000));
    assert!(usage.parts.iter().any(|p| p.measurement == "unavailable"));
}

#[test]
fn override_block_is_hidden_context_and_has_approximate_tokens() {
    let mut cfg = Config::default();
    cfg.context_overrides.user = Some("read concurrently".into());
    let captured = snapshot(&cfg, Path::new("/repo"));
    let mut blocks = vec![json!({"type":"text", "text":"user words"})];
    append_snapshot(Some(&captured), &mut blocks);
    assert_eq!(blocks.len(), 2);
    let block = &blocks[1];
    assert!(crate::prompt_context::is_context(block));
    assert!(crate::prompt_context::is_context_text(block["text"].as_str().unwrap()));
    assert_eq!(estimated_tokens("12345678"), 2);
}

#[test]
fn project_override_uses_one_key_for_lexical_and_symlink_paths() {
    let dir = cmux_unix_socket::short_test_dir("context-project-key");
    let cwd = dir.path();
    let lexical = cwd.join(".");
    let mut overrides = ContextOverrides::default();
    overrides.set("project", Some(cwd), Some("project text".into())).unwrap();
    assert_eq!(overrides.for_project(&lexical), Some(("project", "project text")));
    #[cfg(unix)]
    {
        let link = cwd.join("link");
        std::os::unix::fs::symlink(cwd, &link).unwrap();
        assert_eq!(overrides.for_project(&link), Some(("project", "project text")));
    }
}

#[test]
fn new_sessions_inject_no_default_workflow_rule_and_keep_explicit_overrides() {
    let cfg = Config::default();
    let captured = snapshot(&cfg, Path::new("/repo"));
    assert_eq!(captured.len(), 1);
    assert_eq!(captured[0].source, "cmux-default");
    assert!(!captured[0].included);
    assert_eq!(captured[0].text.as_deref(), Some(""));
    let mut blocks = Vec::new();
    append_snapshot(Some(&captured), &mut blocks);
    assert!(blocks.is_empty());

    let mut enabled = Config::default();
    enabled.context_overrides.user = Some("explicit user rule".into());
    let captured = snapshot(&enabled, Path::new("/repo"));
    assert_eq!(captured[0].source, "cmux-user");
    assert!(captured[0].included);
    assert_eq!(captured[0].text.as_deref(), Some("explicit user rule"));
    let mut blocks = Vec::new();
    append_snapshot(Some(&captured), &mut blocks);
    assert_eq!(blocks.len(), 1);
    assert_eq!(captured[0].channel.as_deref(), Some("user-context"));
    assert!(blocks[0]["text"].as_str().unwrap().contains("explicit user rule"));

    let mut disabled = Config::default();
    disabled.context_overrides.user = Some(String::new());
    let captured = snapshot(&disabled, Path::new("/repo"));
    assert_eq!(captured[0].source, "cmux-user");
    assert!(!captured[0].included);
    assert_eq!(captured[0].text.as_deref(), Some(""));
    let mut blocks = Vec::new();
    append_snapshot(Some(&captured), &mut blocks);
    assert!(blocks.is_empty());
}

#[test]
fn chat_guidance_is_its_own_first_turn_block_beside_a_persons_override() {
    let mut cfg = Config::default();
    cfg.context_overrides.user = Some("my rule".into());
    let mut parts = snapshot(&cfg, Path::new("/repo"));
    parts.push(guidance_part(TEST_GUIDANCE.into()));
    let mut blocks = Vec::new();
    append_snapshot(Some(&parts), &mut blocks);
    assert_eq!(blocks.len(), 2, "{blocks:?}");
    let text = blocks[1]["text"].as_str().unwrap();
    assert!(text.starts_with("<cmux-guidance-context>") && text.contains(TEST_GUIDANCE), "{text}");
    assert_eq!(blocks[1]["_meta"]["acpmux"]["contextSource"], "cmux-guidance");
    assert!(blocks[0]["text"].as_str().unwrap().contains("my rule"));
}

#[test]
fn overrides_choose_project_over_user_and_clear() {
    let mut overrides = ContextOverrides { user: Some("u".into()), ..Default::default() };
    let cwd = Path::new("/repo");
    overrides.set("project", Some(cwd), Some("p".into())).unwrap();
    assert_eq!(overrides.for_project(cwd), Some(("project", "p")));
    overrides.set("project", Some(cwd), None).unwrap();
    assert_eq!(overrides.for_project(cwd), Some(("user", "u")));
}
#[test]
fn tool_source_snapshots_are_replaced_without_reinjecting_or_replacing_guidance() {
    let mut meta: SessionMeta = serde_json::from_value(json!({"schema":"acpmux.session.v1","id":"s","name":"s","harness":"claude","cwd":"/repo","status":"idle","createdAt":0,"updatedAt":0})).unwrap();
    let mut cfg = Config::default();
    cfg.context_overrides.user = Some("read concurrently".into());
    meta.cmux_context = Some(snapshot(&cfg, &meta.cwd));
    let mut description = meta.cmux_context.as_ref().unwrap()[0].clone();
    description.id = "cmux-source-skill-example".into();
    description.source = "cmux-skill-listing".into();
    description.editable = false;
    description.text = Some("name: example\ndescription: skill listing only".into());
    description.channel = Some("skill-listing".into());
    record_tool_sources(&mut meta, vec![description.clone()]);
    record_tool_sources(&mut meta, vec![description]);
    let snapshot = meta.cmux_context.as_deref().unwrap();
    assert_eq!(snapshot.len(), 2);
    let mut blocks = Vec::new();
    append_snapshot(Some(snapshot), &mut blocks);
    assert_eq!(blocks.len(), 1);
    assert!(blocks[0]["text"].as_str().unwrap().contains("read concurrently"));
    record_tool_sources(&mut meta, Vec::new());
    assert_eq!(meta.cmux_context.as_ref().unwrap().len(), 1);
}

#[test]
fn preset_context_follows_actual_launch_file_after_edits_and_removal() {
    let mut meta: SessionMeta = serde_json::from_value(json!({"schema":"acpmux.session.v1","id":"s","name":"s","harness":"claude","cwd":"/repo","status":"idle","createdAt":0,"updatedAt":0})).unwrap();
    let dir = std::env::temp_dir().join(format!("context-source-preset-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("prompt.md");
    let argv = vec!["claude".into(), "--system-prompt-file".into(), path.to_string_lossy().into()];
    std::fs::write(&path, "first preset").unwrap();
    record_preset_source(&mut meta, preset_source(&argv));
    assert_eq!(meta.cmux_context.as_ref().unwrap()[0].text.as_deref(), Some("first preset"));
    // A settings/file edit alone cannot change what the current launch received.
    std::fs::write(&path, "next preset").unwrap();
    assert_eq!(meta.cmux_context.as_ref().unwrap()[0].text.as_deref(), Some("first preset"));
    record_preset_source(&mut meta, preset_source(&argv));
    assert_eq!(meta.cmux_context.as_ref().unwrap()[0].text.as_deref(), Some("next preset"));
    record_preset_source(&mut meta, preset_source(&["claude".into()]));
    assert!(meta.cmux_context.as_ref().unwrap().is_empty());
    std::fs::remove_dir_all(&dir).unwrap();
}

fn profile(json: Value) -> crate::config::HarnessProfile {
    serde_json::from_value(json).unwrap()
}

const TEST_USER_RULE: &str = "explicit user rule";
const TEST_GUIDANCE: &str = "user skill index: deploy (/skills/deploy/SKILL.md)";

fn rules_on(channel: &str) -> Vec<ContextPart> {
    let mut cfg = Config::default();
    cfg.context_overrides.user = Some(TEST_USER_RULE.into());
    let mut parts = snapshot_on(&cfg, Path::new("/repo"), channel);
    parts.push(guidance_part_on(TEST_GUIDANCE.into(), channel));
    parts
}

#[test]
fn claude_gets_the_rules_in_its_system_prompt_and_none_after_the_prompt() {
    let claude = profile(json!({"kind":"claude-stdio","argv":["claude"]}));
    let mut cfg = Config::default();
    cfg.harnesses.insert("claude".into(), claude.clone());
    assert_eq!(rules_channel(&cfg, Path::new("/repo"), "claude"), APPEND_SYSTEM_PROMPT);
    let parts = rules_on(APPEND_SYSTEM_PROMPT);
    assert!(parts.iter().all(|p| p.label.ends_with("(system prompt)")), "{parts:?}");
    let mut blocks = vec![json!({"type":"text","text":"my words"})];
    append_snapshot(Some(&parts), &mut blocks);
    assert_eq!(blocks, vec![json!({"type":"text","text":"my words"})]);
    let want = format!("{}\n\n{}", TEST_USER_RULE, TEST_GUIDANCE);
    assert_eq!(
        launch_args(Some(&parts), &claude, Path::new("/repo")),
        vec!["--append-system-prompt".to_owned(), want]
    );
    // Not a Claude Code command line (the profile changed since): nothing it cannot read.
    let other = profile(json!({"argv":["python3","agent.py"]}));
    assert!(launch_args(Some(&parts), &other, Path::new("/repo")).is_empty());
    // The person's own appended prompt stays theirs, and the rules stay in the first message.
    let own =
        profile(json!({"kind":"claude-stdio","argv":["claude","--append-system-prompt","mine"]}));
    cfg.harnesses.insert("claude".into(), own.clone());
    assert_eq!(rules_channel(&cfg, Path::new("/repo"), "claude"), USER_CONTEXT);
    assert!(launch_args(Some(&parts), &own, Path::new("/repo")).is_empty());
}

#[test]
fn codex_gets_the_rules_as_developer_instructions_unless_it_has_its_own() {
    let home = tempfile::tempdir().unwrap();
    let codex = profile(json!({"argv":["codex","app-server"],
        "env":{"CODEX_HOME": home.path().to_string_lossy()}}));
    let mut cfg = Config::default();
    cfg.harnesses.insert("codex".into(), codex.clone());
    assert_eq!(rules_channel(&cfg, home.path(), "codex"), DEVELOPER_INSTRUCTIONS);
    let parts = rules_on(DEVELOPER_INSTRUCTIONS);
    let mut blocks = Vec::new();
    append_snapshot(Some(&parts), &mut blocks);
    assert!(blocks.is_empty(), "{blocks:?}");
    let args = launch_args(Some(&parts), &codex, home.path());
    assert_eq!(args[0], "-c");
    // Codex parses the value as TOML: it reads back as the rules, quotes and newlines intact.
    let table: toml::Table = args[1].parse().unwrap();
    let text = table["developer_instructions"].as_str().unwrap();
    assert!(text.starts_with(TEST_USER_RULE), "{text}");
    assert!(text.ends_with(TEST_GUIDANCE), "{text}");
    let mut argv = codex.argv.clone();
    argv.extend(args);
    assert!(crate::codex_app_server::is_profile_launch(&argv), "{argv:?}");
    // The start carried them: nothing is owed to a message.
    let mut blocks = Vec::new();
    assert!(
        !append_owed_rules(Some(&parts), Some(argv.as_slice()), false, &mut blocks),
        "{blocks:?}"
    );
    // The person's own developer instructions are never replaced, nor read into cmux's
    // value (a project's config may not be one Codex trusts): a new chat keeps the first
    // message, and a start that finds theirs (its real `CODEX_HOME`) carries no rules and
    // owes them to the next message.
    std::fs::write(home.path().join("config.toml"), "developer_instructions = \"mine\"\n").unwrap();
    assert_eq!(rules_channel(&cfg, home.path(), "codex"), USER_CONTEXT);
    assert!(launch_args(Some(&parts), &codex, home.path()).is_empty());
    assert!(append_owed_rules(Some(&parts), Some(codex.argv.as_slice()), false, &mut blocks));
    assert_eq!(blocks.len(), 2, "{blocks:?}");
    assert!(blocks[0]["text"].as_str().unwrap().starts_with("<cmux-user-context>"));
    // A moved chat's start (no command line recorded): owed too.
    let mut blocks = Vec::new();
    assert!(append_owed_rules(Some(&parts), None, false, &mut blocks));
    // Codex's compact `-ckey=value` form counts as their own too.
    let mut compact = codex.clone();
    std::fs::remove_file(home.path().join("config.toml")).unwrap();
    compact.argv.push("-cdeveloper_instructions=\"mine\"".into());
    cfg.harnesses.insert("codex".into(), compact.clone());
    assert_eq!(rules_channel(&cfg, home.path(), "codex"), USER_CONTEXT);
    assert!(launch_args(Some(&parts), &compact, home.path()).is_empty());
    // Any other ACP agent: the first message.
    cfg.harnesses.insert("fake".into(), profile(json!({"argv":["python3","agent.py"]})));
    assert_eq!(rules_channel(&cfg, Path::new("/repo"), "fake"), USER_CONTEXT);
    let parts = rules_on(USER_CONTEXT);
    assert!(parts.iter().all(|p| p.label.ends_with("(first-turn context)")), "{parts:?}");
    let mut blocks = vec![json!({"type":"text","text":"my words"})];
    append_snapshot(Some(&parts), &mut blocks);
    assert_eq!(blocks.len(), 3);
    assert_eq!(blocks[0]["text"], "my words");
    assert!(blocks[1]["text"].as_str().unwrap().starts_with("<cmux-user-context>"));
    assert!(launch_args(Some(&parts), &codex, home.path()).is_empty());
}

#[test]
fn antigravity_gets_the_rules_with_its_new_session_and_none_in_a_message() {
    let agy = profile(json!({"argv":["agy","acp"]}));
    let mut agy_multi = agy.clone();
    agy_multi.family = Some("antigravity-3".into());
    let mut cfg = Config::default();
    cfg.harnesses.insert("antigravity".into(), agy.clone());
    cfg.harnesses.insert("antigravity-3".into(), agy_multi.clone());
    assert_eq!(rules_channel(&cfg, Path::new("/repo"), "antigravity"), SESSION_SYSTEM_PROMPT);
    assert_eq!(rules_channel(&cfg, Path::new("/repo"), "antigravity-3"), SESSION_SYSTEM_PROMPT);
    let parts = rules_on(SESSION_SYSTEM_PROMPT);
    assert!(parts.iter().all(|p| p.label.ends_with("(system prompt)")), "{parts:?}");
    // Nothing goes beside the person's first prompt: `agy` draws a message as it was sent,
    // so a chat handed to a terminal would show the rules there.
    let mut blocks = Vec::new();
    append_snapshot(Some(&parts), &mut blocks);
    assert!(blocks.is_empty(), "{blocks:?}");
    assert!(launch_args(Some(&parts), &agy, Path::new("/repo")).is_empty());
    // The new session takes them as its system prompt addition, as one text.
    let rules = session_rules(Some(&parts), "antigravity", &agy).unwrap();
    assert!(rules.starts_with(TEST_USER_RULE), "{rules}");
    assert!(rules.ends_with(TEST_GUIDANCE), "{rules}");
    let mut params = json!({"cwd": "/repo", "mcpServers": []});
    assert!(!sends_session_rules(&params));
    send_session_rules(&mut params, rules.clone());
    assert_eq!(params["_meta"]["antigravity"]["systemPrompt"]["append"], rules);
    assert!(sends_session_rules(&params));
    // The session that carried them owes nothing. One this chat did not make (a conversation
    // taken from a terminal) gets them once, in its next message.
    let mut blocks = Vec::new();
    assert!(!append_owed_rules(Some(&parts), None, true, &mut blocks), "{blocks:?}");
    assert!(append_owed_rules(Some(&parts), None, false, &mut blocks));
    assert_eq!(blocks.len(), 2, "{blocks:?}");
    // Rules longer than a launch argument may carry still go with the session: it has no bound.
    cfg.context_overrides.user = Some("x".repeat(MAX_LAUNCH_RULES_BYTES + 1));
    let long = snapshot_for(&cfg, Path::new("/repo"), "antigravity", false);
    let channels: Vec<_> = long.iter().filter_map(|p| p.channel.as_deref()).collect();
    assert!(channels.iter().all(|c| *c == SESSION_SYSTEM_PROMPT), "{channels:?}");
    // Another agent takes no session rules, whatever its chat captured.
    let other = profile(json!({"argv":["python3","agent.py"]}));
    assert_eq!(session_rules(Some(&parts), "fake", &other), None);
}

#[test]
fn rules_too_long_for_one_launch_argument_stay_in_the_first_message() {
    let mut cfg = Config::default();
    cfg.harnesses
        .insert("claude".into(), profile(json!({"kind":"claude-stdio","argv":["claude"]})));
    cfg.context_overrides.user = Some("x".repeat(MAX_LAUNCH_RULES_BYTES + 1));
    let parts = snapshot_for(&cfg, Path::new("/repo"), "claude", false);
    assert!(parts.iter().all(|p| p.channel.as_deref() == Some(USER_CONTEXT)), "{parts:?}");
    let mut blocks = vec![json!({"type":"text","text":"my words"})];
    append_snapshot(Some(&parts), &mut blocks);
    assert!(blocks.len() >= 2, "{blocks:?}");
    assert!(launch_args(Some(&parts), &cfg.harnesses["claude"], Path::new("/repo")).is_empty());
}

#[test]
fn a_switched_off_rule_reaches_no_channel() {
    let claude = profile(json!({"kind":"claude-stdio","argv":["claude"]}));
    let mut cfg = Config::default();
    cfg.context_overrides.user = Some(String::new());
    let parts = snapshot_on(&cfg, Path::new("/repo"), APPEND_SYSTEM_PROMPT);
    assert!(!parts[0].included);
    assert!(launch_args(Some(&parts), &claude, Path::new("/repo")).is_empty());
    let mut blocks = Vec::new();
    append_snapshot(Some(&parts), &mut blocks);
    assert!(blocks.is_empty());
}

#[test]
fn a_fork_keeps_the_rules_only_when_cut_after_the_turn_that_carried_them() {
    let mut meta: SessionMeta = serde_json::from_value(json!({"schema":"acpmux.session.v1","id":"s","name":"s","harness":"claude","cwd":"/repo","status":"idle","createdAt":0,"updatedAt":0})).unwrap();
    assert!(!fork_keeps_rules(meta.cmux_rules_in_transcript, meta.cmux_rules_seq, 100));
    record_rules_in_transcript(&mut meta, 40);
    // A later message does not move where they entered.
    record_rules_in_transcript(&mut meta, 90);
    assert_eq!(meta.cmux_rules_seq, Some(40));
    assert!(fork_keeps_rules(meta.cmux_rules_in_transcript, meta.cmux_rules_seq, 100));
    assert!(fork_keeps_rules(meta.cmux_rules_in_transcript, meta.cmux_rules_seq, 40));
    // Cut through an earlier turn: its transcript has neither the rules nor their record.
    assert!(!fork_keeps_rules(meta.cmux_rules_in_transcript, meta.cmux_rules_seq, 39));
    // Recorded before the seq was kept: kept, as before.
    meta.cmux_rules_seq = None;
    assert!(fork_keeps_rules(meta.cmux_rules_in_transcript, meta.cmux_rules_seq, 0));
}

/// Every hidden `<cmux-X-context>` block acpmux sends is one each test agent knows what to do
/// with. A tag a fake does not know reaches its fixture commands and echoes: #56653's "where you
/// are" card turned 10 session-move matrix cells red (hq run 45953095553). The tags are the
/// literals under `src/`, the `"cmux-X-context"` names (btw.rs, forum.rs), and every
/// `…SOURCE: &str = "cmux-X"` part [`override_block`] wraps as `<cmux-X-context>`. A fake knows a
/// tag when its code (not a comment) quotes it or its `cmux-X` source: in what it hides
/// (`GUIDANCE_SOURCES`, the prefetch check), or in `CONTEXT_TAGS_SEEN_AS_IS`.
#[test]
fn every_hidden_context_tag_is_one_each_fake_agent_hides_or_passes_through() {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let literal = regex::Regex::new(r"<cmux-([a-z][a-z-]*?)-context>").unwrap();
    let named = regex::Regex::new(r#""cmux-([a-z][a-z-]*?)-context""#).unwrap();
    let source = regex::Regex::new(r#"SOURCE: &str = "cmux-([a-z][a-z-]*)";"#).unwrap();
    let mut emitted = std::collections::BTreeMap::<String, String>::new();
    let mut dirs = vec![root.join("src")];
    while let Some(dir) = dirs.pop() {
        for entry in std::fs::read_dir(&dir).unwrap().flatten() {
            let path = entry.path();
            if path.is_dir() {
                dirs.push(path);
                continue;
            }
            let name = path.file_name().unwrap().to_string_lossy().into_owned();
            if !name.ends_with(".rs") || name.ends_with("_tests.rs") {
                continue;
            }
            let text = std::fs::read_to_string(&path).unwrap();
            let rel = path.strip_prefix(root).unwrap().display().to_string();
            for re in [&literal, &named, &source] {
                for cap in re.captures_iter(&text) {
                    emitted
                        .entry(format!("<cmux-{}-context>", &cap[1]))
                        .or_insert_with(|| rel.clone());
                }
            }
        }
    }
    for known in ["<cmux-card-context>", "<cmux-btw-context>", "<cmux-folder-context>"] {
        assert!(emitted.contains_key(known), "the scan lost {known}: {emitted:?}");
    }
    let mut unknown = Vec::new();
    for fake in ["fake_agent.py", "fake_claude.py", "fake_workflow_agent.py"] {
        let text = std::fs::read_to_string(root.join("tests").join(fake)).unwrap();
        assert!(
            text.contains("\nCONTEXT_TAGS_SEEN_AS_IS = ("),
            "tests/{fake} has no CONTEXT_TAGS_SEEN_AS_IS"
        );
        let code: String = text
            .lines()
            .map(|line| line.split_once('#').map_or(line, |(code, _)| code))
            .collect::<Vec<_>>()
            .join("\n");
        for (tag, file) in &emitted {
            // Hidden through GUIDANCE_SOURCES (`"cmux-X"`, sent as `<cmux-X-context>`), or quoted whole.
            let source = tag.trim_start_matches('<').trim_end_matches("-context>");
            if !code.contains(&format!("\"{tag}\"")) && !code.contains(&format!("\"{source}\"")) {
                unknown.push(format!("{tag} (from {file}) in cmux-tui/crates/acpmux/tests/{fake}"));
            }
        }
    }
    assert!(
        unknown.is_empty(),
        "acpmux sends hidden context a test agent does not know: {unknown:#?}. In that fake, hide \
         the tag (its guidance tuple, and its contextSource) when fixtures must not see it, or add \
         it to CONTEXT_TAGS_SEEN_AS_IS when the agent reads it"
    );
}

/// The test fakes strip the hidden cmux blocks named on their `GUIDANCE_SOURCES` line; a
/// source the product sends that a fake lacks reaches it as a user line and every
/// session-move fixture stops matching (cmux#56653's `cmux-card`, fixed by cmux#60997). Each
/// fake carries the list inline because probes check out one fake file alone and run it: a
/// sibling data file crashed the stub at import and every throwaway-home start came back
/// `acpmux refused the request`.
#[test]
fn the_fakes_strip_every_hidden_block_the_product_sends() {
    let mut sent = RULE_SOURCES.to_vec();
    sent.sort_unstable();
    for (name, text) in [
        ("fake_agent.py", include_str!("../tests/fake_agent.py")),
        ("fake_claude.py", include_str!("../tests/fake_claude.py")),
        ("fake_workflow_agent.py", include_str!("../tests/fake_workflow_agent.py")),
    ] {
        let line = text
            .lines()
            .find(|l| l.starts_with("GUIDANCE_SOURCES = "))
            .unwrap_or_else(|| panic!("{name} has no GUIDANCE_SOURCES line"));
        let mut listed: Vec<&str> = line.split('"').skip(1).step_by(2).collect();
        listed.sort_unstable();
        assert_eq!(listed, sent, "update {name}'s GUIDANCE_SOURCES to the product's RULE_SOURCES");
    }
}

/// A fake runs from a lone copy: the fleet probes sparse-check-out `fake_agent.py` and
/// nothing beside it, so no fake may read a sibling file at import.
#[test]
fn the_fakes_read_no_sibling_file() {
    for (name, text) in [
        ("fake_agent.py", include_str!("../tests/fake_agent.py")),
        ("fake_claude.py", include_str!("../tests/fake_claude.py")),
        ("fake_workflow_agent.py", include_str!("../tests/fake_workflow_agent.py")),
    ] {
        assert!(
            !text.contains("os.path.dirname(os.path.abspath(__file__))"),
            "{name} reads a file beside itself; probes run it alone"
        );
    }
}

#[test]
fn antigravity_gets_no_default_prompt_steering_but_keeps_explicit_overrides()
-> Result<(), serde_json::Error> {
    let agy = profile(json!({"argv":["agy","acp"]}));
    let mut cfg = Config::default();
    cfg.harnesses.insert("antigravity".into(), agy.clone());

    let card = crate::agent_card::session_card(crate::agent_card::Place::here(false));
    let parts = snapshot_for(&cfg, Path::new("/repo"), "antigravity", false);
    assert_eq!(
        session_rules(Some(&parts), "antigravity", &agy).as_deref(),
        Some(card.as_str()),
        "{parts:?}"
    );
    let mut blocks = Vec::new();
    append_snapshot(Some(&parts), &mut blocks);
    assert!(blocks.is_empty(), "{blocks:?}");
    assert!(parts.iter().all(|p| p.source != GUIDANCE_SOURCE), "{parts:?}");
    assert_eq!(parts[0].source, "cmux-default");
    assert!(!parts[0].included);
    assert!(parts[0].editable);

    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": "acpmux.session.v1",
        "id": "agy-default",
        "name": "agy-default",
        "harness": "antigravity",
        "cwd": "/repo",
        "status": "idle",
        "createdAt": 0,
        "updatedAt": 0,
        "cmuxContext": parts,
    }))?;
    let inv = inventory(&meta, &cfg);
    assert_eq!(inv.overrides.default_text, None);
    assert_eq!(inv.cmux_tokens, estimated_tokens(&card));

    cfg.context_overrides.user = Some("explicit user rule".into());
    let with_override = snapshot_for(&cfg, Path::new("/repo"), "antigravity", false);
    let rules = session_rules(Some(&with_override), "antigravity", &agy).unwrap();
    assert!(rules.starts_with("explicit user rule"), "{rules}");
    assert!(rules.ends_with(&card), "{rules}");
    Ok(())
}

/// Release-blocker prompt-purity contract across Claude, Codex, Antigravity, Gemini CLI, and
/// OpenCode:
/// 1. Default sessions inject zero prescriptive guidance/workflow rules — only the compact 2-fact
///    `<where-you-are>` card (cmux chat + local/Cloud machine).
/// 2. cmux MCP instructions contain pure tool mechanics and zero behavioral directives.
/// 3. Native folder instruction files are never double-injected (including Claude `AGENTS.md`).
#[test]
fn cross_harness_default_prompt_purity_and_no_duplicate_folder_instructions() {
    let dir = tempfile::tempdir().unwrap();
    let home = tempfile::tempdir().unwrap();
    let mut cfg = Config::default();
    cfg.harnesses
        .insert("claude".into(), profile(json!({"kind":"claude-stdio","argv":["claude"]})));
    cfg.harnesses.insert(
        "codex".into(),
        profile(json!({"argv":["codex","app-server"],"env":{"CODEX_HOME": home.path().to_string_lossy()}})),
    );
    cfg.harnesses.insert("antigravity".into(), profile(json!({"argv":["agy","acp"]})));
    cfg.harnesses.insert("gemini".into(), profile(json!({"argv":["gemini","--experimental-acp"]})));
    cfg.harnesses.insert("opencode".into(), profile(json!({"argv":["opencode","acp"]})));

    let card = crate::agent_card::session_card(crate::agent_card::Place::here(false));
    assert!(card.len() < 300, "2-fact card grew too large: {} bytes", card.len());

    let defaults = crate::agent_guidance::Switches::default();
    for family in [
        crate::agent_guidance::Family::Claude,
        crate::agent_guidance::Family::Codex,
        crate::agent_guidance::Family::Other,
    ] {
        assert_eq!(crate::agent_guidance::first_turn_text(family, &defaults, &[]), None);
    }

    for harness in ["claude", "codex", "antigravity", "gemini", "opencode"] {
        let parts = snapshot_for(&cfg, dir.path(), harness, false);
        let non_skill: Vec<&ContextPart> =
            parts.iter().filter(|p| p.included && p.source != GUIDANCE_SOURCE).collect();
        assert_eq!(
            non_skill.len(),
            1,
            "{harness}: default session should include only the 2-fact card, got {non_skill:?}"
        );
        assert_eq!(non_skill[0].source, crate::agent_card::SOURCE, "{harness}");
        assert_eq!(non_skill[0].text.as_deref(), Some(card.as_str()), "{harness}");
    }

    // Native folder instruction files must never be double-injected.
    std::fs::write(dir.path().join("AGENTS.md"), "shared repo rules\n").unwrap();
    for family in ["claude", "codex", "opencode"] {
        assert!(
            crate::folder_instructions::part(family, dir.path()).is_none(),
            "{family} must not double-inject AGENTS.md"
        );
    }
    let gemini_dir = tempfile::tempdir().unwrap();
    std::fs::write(gemini_dir.path().join("GEMINI.md"), "gemini rules\n").unwrap();
    assert!(crate::folder_instructions::part("gemini", gemini_dir.path()).is_none());

    // MCP server instructions remain pure tool mechanics without behavioral directives.
    for text in [
        crate::agent_tools::prompt_sources::BASE_INSTRUCTIONS,
        crate::agent_tools::prompt_sources::CODE_MODE_INSTRUCTIONS,
    ] {
        assert!(text.contains("`current`") && text.contains("`focused`"), "{text}");
        for forbidden in ["Decide, say why", "product taste", "prefer it over", "never by id"] {
            assert!(!text.contains(forbidden), "directive {forbidden} leaked into {text}");
        }
    }
}
