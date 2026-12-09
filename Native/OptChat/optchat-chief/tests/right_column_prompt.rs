//! Every subagent shows what it opens in one column right of its chat
//! (Lawrence 2026-10-18: "always default to a split column to the right (so
//! it's left and right and easier to manage)"); the Chief opens it in a
//! workspace and links it (2026-10-31), puts the user's workspaces in their
//! topic (project) group while subagents make no groups (2026-12-03), and
//! lands work only the way the user's landing rule for the repository says;
//! until there is one, nothing is pushed (2026-12-03).

use optchat_chief::prompt::{Tools, chief_system_text, subagent_system_text};

fn prompts() -> Vec<(&'static str, String)> {
    let cli = Tools::Cli("/opt/chief".into());
    vec![
        (
            "chief mcp",
            chief_system_text(None, &Tools::Mcp, false, false),
        ),
        ("chief cli", chief_system_text(None, &cli, true, true)),
        ("subagent mcp", subagent_system_text(None, &Tools::Mcp)),
        ("subagent cli", subagent_system_text(None, &cli)),
    ]
}

/// A subagent shows what it opens in one column right of its own chat, in
/// its own workspace.
#[test]
fn every_subagent_prompt_keeps_one_column_right_of_the_chat() {
    for (name, text) in prompts()
        .into_iter()
        .filter(|(n, _)| n.starts_with("subagent"))
    {
        let flat = text.split_whitespace().collect::<Vec<_>>().join(" ");
        assert!(
            flat.contains("your chat on the left and one column"),
            "{name}: no right-column rule"
        );
        assert!(
            flat.contains("split --right --fit"),
            "{name}: no way to make the column"
        );
        assert!(
            flat.contains("split down or add another column unless the user asks"),
            "{name}: no limit to one column"
        );
    }
}

/// Lawrence 2026-10-31: "when u open new stuff u always open in a new column
/// which is not ideal, by default chief should link to workspaces, and 'set
/// up workspaces' properly". The Chief opens a diff, gallery, page or file in
/// the owning subagent's workspace, or in a new workspace named and set up
/// for the work, and links it; Home's right column is only for when the
/// user asks.
#[test]
fn every_chief_prompt_opens_things_in_workspaces_and_links_them() {
    for (name, text) in prompts()
        .into_iter()
        .filter(|(n, _)| n.starts_with("chief"))
    {
        let flat = text.split_whitespace().collect::<Vec<_>>().join(" ");
        let rule = flat
            .split("- Where to show things:")
            .nth(1)
            .and_then(|r| r.split(" - ").next())
            .unwrap_or_else(|| panic!("{name}: no show rule"));
        assert!(
            rule.contains("the subagent's own workspace"),
            "{name}: owner's workspace not first: {rule}"
        );
        assert!(
            rule.contains("cmux --json workspace create --name"),
            "{name}: no new, named workspace: {rule}"
        );
        assert!(
            rule.contains("cmux://workspace/ws_"),
            "{name}: no workspace link: {rule}"
        );
        assert!(
            rule.contains("only when the user asks"),
            "{name}: Home's column is not opt-in: {rule}"
        );
        assert!(
            !rule.contains("Open every file, page, terminal or preview there"),
            "{name}: still opens everything in Home's column: {rule}"
        );
        let after = flat
            .split("- After work:")
            .nth(1)
            .and_then(|r| r.split(" - ").next())
            .unwrap_or_else(|| panic!("{name}: no after-work rule"));
        assert!(
            !after.contains("else the column right of your chat"),
            "{name}: done work still falls back to Home's column: {after}"
        );
        assert!(
            after.contains("new workspace"),
            "{name}: no workspace fallback: {after}"
        );
    }
}

#[test]
fn every_agent_prompt_groups_by_topic_only_and_lands_by_the_users_rule() {
    // Lawrence 2026-12-03: the Chief puts the user's workspaces in their topic
    // (project) group; subagents make no groups. Landing is the user's choice,
    // learned once per repository; until then nothing is pushed.
    for (name, text) in prompts() {
        let flat = text.split_whitespace().collect::<Vec<_>>().join(" ");
        if name.starts_with("chief") {
            assert!(
                flat.contains("into its topic group"),
                "{name}: no group rule"
            );
        } else {
            assert!(
                flat.contains("never make a sidebar group"),
                "{name}: no group rule"
            );
        }
        for topic in [
            "by its topic",
            "sorted by topic",
            "workspace group create",
            "Agents & routing",
        ] {
            assert!(
                !flat.contains(topic),
                "{name}: still groups by topic ({topic})"
            );
        }
        assert!(
            flat.contains("Never close or rename the user's workspaces"),
            "{name}"
        );
        assert!(flat.contains("landing rule"), "{name}: no landing rule");
        assert!(
            flat.contains("commit on a work branch and push nothing"),
            "{name}: pushes before the user chose how work lands"
        );
        assert!(
            !flat.contains("no pull requests unless the user asks"),
            "{name}: still pushes straight to the branch"
        );
        assert!(flat.contains("never force"), "{name}");
    }
}

/// The default Chief makes no group for its own work (Lawrence 2026-12-05: "as default system
/// prompt we dont want chief workspace group anymore"): every subagent gets a normal sidebar
/// workspace, and neither the prompt nor the spawn tool offers the "Chief's workspaces" group or a
/// `Group:` line. The group stays only for a user who asks (the spawn `sidebar` field says so).
#[test]
fn the_default_chief_makes_no_group_for_its_own_work() {
    for (name, text) in prompts()
        .into_iter()
        .filter(|(n, _)| n.starts_with("chief"))
    {
        let flat = text.split_whitespace().collect::<Vec<_>>().join(" ");
        assert!(!flat.contains("Chief's workspaces"), "{name}");
        assert!(!flat.contains("`Group: "), "{name}");
        assert!(
            flat.contains("Every subagent gets a normal sidebar workspace"),
            "{name}"
        );
        assert!(
            flat.contains("set `chief.subagentSidebar` to `never`"),
            "{name}"
        );
    }
    let spawn = optchat_chief::prompt::SPAWN_DESCRIPTION;
    assert!(!spawn.contains("Chief's workspaces"), "{spawn}");
    assert!(spawn.contains("a normal sidebar workspace"), "{spawn}");
    let sidebar = optchat_chief::prompt::SPAWN_SIDEBAR_DESCRIPTION;
    assert!(sidebar.starts_with("Leave it out"), "{sidebar}");
    assert!(sidebar.contains("only when the user asked"), "{sidebar}");
}

#[test]
fn every_agent_prompt_counts_work_as_done_only_when_it_landed() {
    for (name, text) in prompts() {
        let flat = text.split_whitespace().collect::<Vec<_>>().join(" ");
        assert!(
            flat.contains("a scratch branch is not landed")
                || flat.contains("a red branch is not landed"),
            "{name}: no landing rule"
        );
        assert!(
            flat.contains("sha range"),
            "{name}: report has no landed sha range"
        );
    }
}

#[test]
fn each_rule_appears_once_in_each_prompt() {
    for (name, text) in prompts() {
        for rule in ["- Where to show things:", "- Sidebar groups:", "- Git:"] {
            assert_eq!(text.matches(rule).count(), 1, "{name}: {rule}");
        }
    }
}

/// Lawrence 2026-10-20: every Chief, local or cloud, operates "the browser on
/// the right", with a balance between doing browser steps itself and giving
/// them to subagents (plans/cmux-next/chief-browser-use-DESIGN.md).
#[test]
fn every_chief_prompt_drives_the_browser_on_the_right_and_splits_the_work() {
    for (name, text) in prompts()
        .into_iter()
        .filter(|(name, _)| name.starts_with("chief"))
    {
        let flat = text.split_whitespace().collect::<Vec<_>>().join(" ");
        assert!(
            flat.contains("cmux browser right"),
            "{name}: no right-browser verb"
        );
        assert!(flat.contains("--agent"), "{name}: the cursor is not named");
        assert!(
            flat.contains("under about 8 actions"),
            "{name}: no do-it-yourself bound"
        );
        assert!(flat.contains("to a subagent"), "{name}: no hand-off rule");
        assert!(
            flat.contains("lease_held"),
            "{name}: no one-driver-per-tab rule"
        );
    }
}

#[test]
fn every_agent_prompt_never_drives_a_tab_another_agent_holds() {
    for (name, text) in prompts() {
        let flat = text.split_whitespace().collect::<Vec<_>>().join(" ");
        assert!(
            flat.contains("Never drive a tab another agent drives"),
            "{name}"
        );
        assert_eq!(text.matches("- Browser:").count(), 1, "{name}");
    }
}

/// Lawrence 2026-10-20: when work is done, the Chief shows its diff, page or
/// file by default, from the report's `<show>` block (since 2026-10-31 in a
/// workspace it links, not beside its chat).
#[test]
fn the_chief_prompt_shows_done_work() {
    let text = chief_system_text(None, &Tools::Mcp, false, false);
    let flat = text.split_whitespace().collect::<Vec<_>>().join(" ");
    assert!(flat.contains("- After work:"), "no after-work rule");
    assert!(flat.contains("ends with a <show> block"), "no show block");
    assert!(flat.contains("show.afterReport"), "no setting named");
}

/// 2026-10-20: Chief subagents ran `git fetch origin feat-cmux-next` and
/// `git log --all` in the shared main checkout ~/Projects/cmux on the
/// person's Mac; on its partial clone each one fetched ~378k objects, the
/// Mac's biggest load that night. Every agent works in its own worktree and
/// reads remote state through the GitHub API.
#[test]
fn every_agent_prompt_keeps_git_off_the_shared_checkout() {
    for (name, text) in prompts() {
        let flat = text.split_whitespace().collect::<Vec<_>>().join(" ");
        assert!(
            flat.contains("in your own worktree"),
            "{name}: no own-worktree rule"
        );
        assert!(
            flat.contains("never in a repository's main checkout"),
            "{name}: no main-checkout rule"
        );
        assert!(
            flat.contains("gh pr view"),
            "{name}: no GitHub API for remote state"
        );
        assert!(
            flat.contains("never run `git log --all`"),
            "{name}: no whole-history rule"
        );
    }
}

/// 2026-10-20 on a fleet host: agents killed git processes they had found by
/// name, among them the clone's repair refetch, which another agent had
/// started. An agent signals only what it started and tracks.
#[test]
fn every_agent_prompt_kills_only_its_own_processes() {
    for (name, text) in prompts() {
        let flat = text.split_whitespace().collect::<Vec<_>>().join(" ");
        assert!(
            flat.contains("signal only a process you started and still track"),
            "{name}: no own-process rule"
        );
        assert!(
            flat.contains("never one found by name or command line"),
            "{name}: no rule against matching by name"
        );
        assert!(flat.contains("`pkill`"), "{name}: pkill not named");
    }
}
