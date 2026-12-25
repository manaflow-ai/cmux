//! The Chief's send-agents skill (https://github.com/manaflow-ai/cmux/issues/52990):
//! "send Claude" and "send Codex" start agent chats in the app, each in its own
//! workspace at the top named for its work, on the person's model, effort and approval mode
//! or the agent's own defaults (no model id that goes stale), no GitHub issue unless the person
//! asks (issue 73987), a follow-up line with the workspace link, and every
//! agent is told to open its pull request in the right split and keep going until it is
//! ready. It names no one person's setup.

use optchat_chief::skills;

fn shipped() -> String {
    let dir = tempfile::tempdir().unwrap();
    let shared = skills::shared_dir(&dir.path().join("default"));
    let written = skills::install_builtin(&shared).unwrap();
    assert!(written.contains(&"send-agents".to_owned()), "{written:?}");
    let loaded = skills::load(&shared, &skills::chief_dir(&dir.path().join("default")));
    let skill = loaded
        .iter()
        .find(|s| s.name == "send-agents")
        .expect("send-agents loads");
    assert!(
        skill.description.contains("send Claude"),
        "{}",
        skill.description
    );
    // Words, not line breaks: rewrapping the skill keeps the tests green.
    let text = std::fs::read_to_string(&skill.path).unwrap();
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[test]
fn the_send_agents_skill_ships_with_the_whole_recipe() {
    let text = shipped();
    for needle in [
        "cmux --json agents chat new --top --harness claude --cwd <repo>",
        "Without a rule, leave them out: the agent's own defaults (and `acpmux defaults`) apply",
        "The `agent-harnesses` skill has the approval modes",
        "--harness codex",
        "No GitHub issue by default",
        "only when the person asks for one",
        "LANDING_RULE",
        "never the person's raw prompt",
        "`<issue#>: <3-5 words>`",
        "the issue number with no `#`",
        "No repository search, issue lookup, skill reading or memory note before the start",
        "send one follow-up message, on its own, that links the workspace",
        "Never end the turn before that line posted.",
        "`PR #<number>: <3-5 words>`",
        "Never `cmux workspace create` first (it adds a terminal)",
        "no helper chat, subagent or workspace",
        "cmux --json workspace list",
        "Never start a second agent on the same issue.",
        "move --index 0",
        "cmux --json agents chat state <chat>",
        "cmux://workspace/ws_",
        "never start other agent chats or workspaces",
        "right split of your own workspace",
        "split --right --ratio 0.5",
        "Keep going until the pull request is ready",
        "quit it once you are done verifying",
        "Never move the person's focus.",
        "check it against real data",
        "Merge a ready pull request only when the person said that kind may merge",
        "squash-merge it (`gh pr merge <n> --squash`)",
        "Every other pull request waits for the person to review and merge.",
        "merge conflicts resolved and pushed into the pull request",
        "tell the person at once, unasked",
        "is theirs: tell the person instead of sending an agent on it",
        "close the workspace you made for it",
    ] {
        assert!(text.contains(needle), "send-agents lacks {needle:?}");
    }
}

#[test]
fn the_worker_prompt_keeps_progress_in_the_chat_the_person_opens() {
    let text = shipped();
    let prompt = text
        .split_once("## 3. The prompt")
        .unwrap()
        .1
        .split_once("```")
        .unwrap()
        .1
        .split_once("```")
        .unwrap()
        .0;
    assert!(prompt.contains("Keep any progress in this chat."));
    assert!(prompt.contains("Report the result to Chief once when done."));
    assert!(prompt.contains("Contact Chief sooner only if you need help to continue."));
    assert!(text.contains("Skip routine check-ins and requests for progress."));
}

/// One ask, one pull request. Leo's banner and composer-flash asks each got a second pull request
/// beside an open one (cmux #76696 then #77823, #76357 then #76508 and #77990): the first stalled
/// red, the ask came again, and a new agent opened its own. The person's repeated ask goes to the
/// pull request that already exists, and every agent looks for one before it writes code.
#[test]
fn the_send_agents_skill_finishes_an_open_pull_request_instead_of_opening_a_second() {
    let text = shipped();
    for needle in [
        "An ask an earlier agent already has an open pull request for",
        "finish that pull request: never start an agent that opens a second one beside it",
        "Before you write code, look for an open pull request on this same ask",
        "gh pr list --state open --search",
        "push your work to its branch instead of opening a second pull request",
        "superseded by #<number>",
    ] {
        assert!(text.contains(needle), "send-agents lacks {needle:?}");
    }
}

#[test]
fn the_send_agents_skill_names_no_person() {
    let text = shipped();
    for word in [
        "sr2",
        "gpt-",
        "--dangerously-skip-permissions",
        "Austin",
        "Andrii",
        "Stanford",
        "Ramp",
        "cmuxterm-hq",
        "feat-cmux-next",
        "#NEXT",
        "/Users/",
        "claude-opus-",
        "--model claude-",
    ] {
        assert!(!text.contains(word), "send-agents names {word:?}");
    }
}

fn shipped_skill(name: &str) -> String {
    let dir = tempfile::tempdir().unwrap();
    let shared = skills::shared_dir(&dir.path().join("default"));
    skills::install_builtin(&shared).unwrap();
    let loaded = skills::load(&shared, &skills::chief_dir(&dir.path().join("default")));
    let skill = loaded.iter().find(|s| s.name == name).expect("skill loads");
    let text = std::fs::read_to_string(&skill.path).unwrap();
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[test]
fn opencode_auto_is_listed_as_skipping_every_prompt() {
    let text = shipped_skill("agent-harnesses");
    let row = text
        .split("| OpenCode |")
        .nth(1)
        .and_then(|r| r.split(" | ").nth(2))
        .expect("an OpenCode row with three levels");
    assert!(row.contains("`--auto`"), "{row}");
}

/// Models and permission flags go stale, so the shipped harness skill names no model id,
/// gives every agent's three approval levels, asks the person once per agent and keeps
/// to the answer, and fixes its notes when a flag or model is refused.
#[test]
fn the_agent_harnesses_skill_learns_models_and_approval_modes() {
    let text = shipped_skill("agent-harnesses");
    for needle in [
        "pass no `--model` and no `--effort`: the agent's own default applies",
        "`acpmux daemon models`",
        "`--permission-mode auto`",
        "`--dangerously-skip-permissions`",
        "`--approve-for-me`",
        "`--yolo`",
        "`--mode auto`",
        "`--auto`",
        "`permissions.<family>=yolo`",
        "names the level it runs at now and every option in full",
        "pass no `--mode` or `--policy` over it",
        "`cmux settings explain agents.defaultPermissionMode`",
        "An `auto` answer has no setting value: pass `--mode auto` on each of its chats.",
        "Ask once per agent the person uses",
        "Never choose a level above these yourself.",
        "Never go above it",
        "When a flag is gone or renamed",
        "ask the person again which level they want",
    ] {
        assert!(text.contains(needle), "agent-harnesses lacks {needle:?}");
    }
    for word in [
        "claude-opus-",
        "claude-sonnet-",
        "gpt-",
        "gemini-",
        "sr2",
        "/Users/",
    ] {
        assert!(!text.contains(word), "agent-harnesses names {word:?}");
    }
}
