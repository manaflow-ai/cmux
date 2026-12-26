use super::*;

#[test]
fn every_safe_transport_operation_has_a_noun_first_path() {
    const SESSION: &str = "session_00000000000000000000000000000002";
    const WORKSPACE: &str = "ws_00000000000000000000000000000004";
    const PANE: &str = "pane_00000000000000000000000000000006";
    const TERMINAL: &str = "term_00000000000000000000000000000008";
    const TAB: &str = "tab_00000000000000000000000000000007";
    // The case list is shared with `cmux mcp`'s parity test (command/cases.rs).
    let cases = cases::safe_operation_cases();

    let catalog = operation_catalog();
    let mut seen = std::collections::BTreeSet::new();
    let mut covered_fields = BTreeMap::<&str, std::collections::BTreeSet<String>>::new();
    for (args, expected) in &cases {
        let plan = protocol(args);
        assert_eq!(operation(&plan), *expected, "{args:?}");
        assert_plan_matches_catalog(&plan, expected, &catalog);
        assert!(seen.insert(*expected), "duplicate operation case {expected}");
        record_covered_fields(&plan, expected, &catalog, &mut covered_fields);

        if catalog["operations"][expected]["params"]["fields"]["expected_revision"].is_object() {
            let mut with_revision = args.clone();
            let insert_at = with_revision
                .iter()
                .position(|value| *value == "--")
                .unwrap_or(with_revision.len());
            with_revision.splice(insert_at..insert_at, ["--expected-revision", "7"]);
            let revised = protocol(&with_revision);
            assert_eq!(
                revised.params["expected_revision"], "7",
                "{expected} did not expose optimistic concurrency"
            );
            assert_plan_matches_catalog(&revised, expected, &catalog);
            record_covered_fields(&revised, expected, &catalog, &mut covered_fields);
        }
    }
    for (args, expected) in [
        (vec!["settings", "undo", "--if-revision", "7"], "settings.undo"),
        (vec!["settings", "restore", "12", "--if-revision", "7"], "settings.restore"),
        (
            vec!["settings", "reset", "--group", "editor", "--if-revision", "7"],
            "settings.reset_group",
        ),
        (vec!["workspace", WORKSPACE, "run", "shell", "printf ok"], "workspace.run"),
        (vec!["notify", "--workspace", "current", "--desktop", "false"], "notification.create"),
        (vec!["notify", "--workspace", "current", "--reply"], "notification.create"),
        (vec!["workspace", "create", "--cwd", "/tmp", "--", "make", "watch"], "workspace.create"),
        (vec!["workspace", "create", "--shell", "make watch"], "workspace.create"),
        (vec!["workspace", "group", "g", "update", "--clear-top-index"], "workspace_group.update"),
        // A create that finds the space's group of that name instead of making one (#32097).
        (vec!["workspace", "group", "create", "--name", "n", "--reuse"], "workspace_group.create"),
        // closed.delete takes either a group (with members) or all, and all
        // takes retention bounds.
        (vec!["closed", "c1", "delete", "--members", "1"], "closed.delete"),
        (vec!["closed", "clear", "--before-ms", "5", "--keep-newest", "3"], "closed.delete"),
        // closed.reopen by a closed tab's id (its link), with the pane a tab
        // whose pane and workspace are gone opens in.
        (vec!["closed", "reopen", "--tab", TAB, "--fallback-pane", PANE], "closed.reopen"),
        // closed.reopen by a closed workspace's old id (its link, #25659).
        (vec!["closed", "reopen", "--workspace", WORKSPACE], "closed.reopen"),
        // Fields added since the case list last covered them: each one's CLI path.
        (
            vec![
                "git",
                "diff",
                "--path",
                "/repo",
                "--scope",
                "commits",
                "--base",
                "0123456789abcdef0123456789abcdef01234567",
                "--head",
                "89abcdef0123456789abcdef0123456789abcdef",
            ],
            "git.diff",
        ),
        (vec!["notification", "clear", "--workspace", WORKSPACE], "notification.clear"),
        (
            vec![
                "notification",
                "clear",
                "--notification",
                "notification_00000000000000000000000000000041",
            ],
            "notification.clear",
        ),
        (
            vec!["notification", "create", "--title", "t", "--body", "", "--workspace", WORKSPACE],
            "notification.create",
        ),
        // Review threads: a threaded send, then the agent closing one.
        (
            vec![
                "git",
                "comments",
                "send",
                "dc_1",
                "--root",
                "/repo",
                "--threads",
                "--acp-session",
                "ses_1",
            ],
            "diff.comments.send",
        ),
        (vec!["git", "comments", "resolve", "dc_1", "--root", "/repo"], "diff.comments.thread"),
        // The guarded end `worktree close` sends (#39092).
        (vec!["terminal", TERMINAL, "close", "--if-unplaced"], "terminal.close"),
        (vec!["pane", "create", "--shell", "make watch"], "pane.create"),
        (vec!["pane", "create", "--", "make", "watch"], "pane.create"),
        (vec!["screen", "create", "--shell", "make watch"], "screen.create"),
        (vec!["screen", "create", "--", "make", "watch"], "screen.create"),
        (vec!["screen", "create", "--focus"], "screen.create"),
        (vec!["tab", "create", "terminal", "--shell", "make watch"], "tab.create_terminal"),
        (vec!["tab", "create", "terminal", "--", "make", "watch"], "tab.create_terminal"),
        (
            vec!["tab", "create", "browser", "--url", "https://a.test", "--engine", "webkit"],
            "tab.create_browser",
        ),
        (vec!["tab", TAB, "update", "--marked-unread", "true"], "tab.update"),
        (vec!["attention", "request", "--tab", TAB, "--reason", "Confirm"], "tab.update"),
        (vec!["attention", "clear", "--tab", TAB], "tab.update"),
        // W5-P: pane.move's other destinations and the parents of a named one.
        (
            vec![
                "pane",
                PANE,
                "move",
                "--to-tab",
                TAB,
                "--to-workspace",
                WORKSPACE,
                "--to-screen",
                "screen_00000000000000000000000000000005",
                "--index",
                "1",
                "--focus",
            ],
            "pane.move",
        ),
        (vec!["pane", PANE, "move", "--new-screen", "--name", "logs"], "pane.move"),
        // W5-P: agent list --terminal takes any terminal selector.
        (vec!["agent", "list", "--terminal", "alpha"], "agent.list"),
        (vec!["workspace", WORKSPACE, "close", "--report-closed-ids"], "workspace.close"),
        (
            vec![
                "workspace",
                WORKSPACE,
                "rename",
                "--name",
                "logs",
                "--source",
                "user",
                "--expected-generation",
                "daemon",
                "--expected-name-revision",
                "3",
            ],
            "workspace.rename",
        ),
        (vec!["workspace", WORKSPACE, "rename", "--release-to-auto"], "workspace.rename"),
        (
            vec![
                "workspace",
                WORKSPACE,
                "update",
                "--description",
                "notes",
                "--task-status",
                "review",
            ],
            "workspace.update",
        ),
        // A finished turn's last message rides beside the event as live_reply.
        (
            vec![
                "agent",
                "hook",
                "emit",
                "--source",
                "claude",
                "--event",
                "Stop",
                "--terminal",
                TERMINAL,
                "--payload-json",
                r#"{"session_id":"s1","hook_event_name":"Stop","last_assistant_message":"done"}"#,
            ],
            "session.journal.append",
        ),
        // A terminal agent's question (Claude's AskUserQuestion) rides beside the event as
        // live_question.
        (
            vec![
                "agent",
                "hook",
                "emit",
                "--source",
                "claude",
                "--event",
                "PreToolUse",
                "--terminal",
                TERMINAL,
                "--payload-json",
                r#"{"session_id":"s1","hook_event_name":"PreToolUse","tool_name":"AskUserQuestion","tool_use_id":"toolu_1","tool_input":{"questions":[{"question":"Which branch?","header":"Branch","options":[{"label":"main"},{"label":"dev"}]}]}}"#,
            ],
            "session.journal.append",
        ),
        // A terminal agent's approval (Claude's PermissionRequest) rides beside the event as
        // live_approval.
        (
            vec![
                "agent",
                "hook",
                "emit",
                "--source",
                "claude",
                "--event",
                "PermissionRequest",
                "--terminal",
                TERMINAL,
                "--payload-json",
                r#"{"session_id":"s1","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"make","description":"Build"}}"#,
            ],
            "session.journal.append",
        ),
        // column.update: the pinned (Home) dock and whether it takes tabs (pinned-dock-v1).
        (
            vec![
                "screen",
                "current",
                "column",
                "split_00000000000000000000000000000011",
                "update",
                "--pinned",
                "true",
                "--allow-tabs",
                "false",
            ],
            "column.update",
        ),
        // machine.list and machine.get: the reader opts in to owner metadata
        // and admitted remote records.
        (vec!["machine", "list", "--catalog"], "machine.list"),
        (
            vec!["machine", "machine_00000000000000000000000000000001", "show", "--catalog"],
            "machine.get",
        ),
        (vec!["pane", PANE, "run", "shell", "printf ok"], "pane.run"),
        (vec!["pane", PANE, "split", "--down", "--shell", "make watch"], "pane.split"),
        (vec!["pane", PANE, "split", "--right", "--fit"], "pane.split"),
        (vec!["tab", TAB, "update", "--icon", "star.fill"], "tab.update"),
        (
            vec![
                "tab",
                TAB,
                "emulate",
                "--custom-json",
                r#"{"title":"Kiosk","screen":{"vertical":{"width":600,"height":1000},"horizontal":{"width":1000,"height":600},"device-pixel-ratio":2}}"#,
            ],
            "browser.tab.emulate",
        ),
        (vec!["tab", TAB, "emulate", "--fit", "16:9"], "browser.tab.emulate"),
        // layout.bulk: one case in cases.rs; the other levels and --end-terminals.
        (vec!["workspace", WORKSPACE, "close", "--others", "--end-terminals"], "layout.bulk"),
        (vec!["screen", "current", "close", "--to-right"], "layout.bulk"),
        (vec!["pane", PANE, "close", "--all"], "layout.bulk"),
        (
            vec![
                "session",
                SESSION,
                "journal",
                "subscribe",
                "--cursor-session",
                SESSION,
                "--sequence",
                "42",
            ],
            "session.journal.subscribe",
        ),
        // A turn-start hook's prompt rides beside the event as live_prompt (memory only, never
        // journaled: the event itself carries the prompt redacted).
        (
            vec![
                "agent",
                "hook",
                "emit",
                "--source",
                "claude",
                "--event",
                "UserPromptSubmit",
                "--terminal",
                TERMINAL,
                "--payload-json",
                r#"{"session_id":"s1","hook_event_name":"UserPromptSubmit","prompt":"fix the parser"}"#,
            ],
            "session.journal.append",
        ),
        (vec!["terminal", TERMINAL, "write", "--bytes-base64", "AA=="], "terminal.input.write"),
        (vec!["git", "checkpoint", "get", "--path", "/repo", "--key", "k1"], "git.checkpoint.get"),
        (
            vec![
                "conversation",
                "conv_01J00000000000000000000000",
                "send",
                "--parts-json",
                r#"[{"type":"text","text":"hi"}]"#,
            ],
            "conversation.send",
        ),
        (
            vec![
                "git",
                "commit",
                "--path",
                "/repo",
                "--message",
                "m",
                "--all",
                "--include-untracked",
            ],
            "git.commit",
        ),
        (
            vec![
                "terminal",
                TERMINAL,
                "mouse",
                "wheel",
                "--row",
                "4",
                "--column",
                "7",
                "--delta-rows",
                "-2",
            ],
            "terminal.input.mouse",
        ),
    ] {
        let plan = protocol(&args);
        record_covered_fields(&plan, expected, &catalog, &mut covered_fields);
    }
    let expected = catalog["operations"]
        .as_object()
        .unwrap()
        .keys()
        .filter(|name| !cases::MULTI_REQUEST_OPERATIONS.contains(&name.as_str()))
        .filter(|name| {
            !matches!(
                name.as_str(),
                "browser.viewer.release"
                        | "browser.viewer.resize"
                        | "request.cancel"
                        | "stream.cancel"
                        | "terminal.renderer_grant.create"
                        | "terminal.viewer.release"
                        | "terminal.viewer.resize"
                        // Window records have one writer, the app that hosts
                        // the window (OWNERSHIP-PRINCIPLES); the CLI reads app
                        // windows through `cmux window list`.
                        | "window_record.list"
                        | "window_record.put"
                        | "window_record.delete"
                        // The Mac app edits the sidebar layout through its
                        // own sidebar actions and intent log.
                        | "sidebar_layout.get"
                        // The Mac app's palette is the one client of the
                        // user's palette usage history.
                        | "palette_usage.get"
                        | "palette_usage.record"
                        | "palette_usage.import"
                        | "palette_usage.hide"
                        | "palette_usage.forget"
                        // A page's palette ranks its rows with it; the
                        // CLI has no palette.
                        | "palette.rank"
                        // The App Store chat list (extensibility-DESIGN.md step 3):
                        // `cmux chat list` is the Chief's verb, so the CLI reaches
                        // these through `cmux raw operation chat.list` for now.
                        | "chat.list"
                        | "chat.mark_read"
                        | "chat.pin"
                        // `cmux theme import/export/from-image` convert in
                        // process with the same crate (cmux-theme-tokens);
                        // the ops are for pages and extensions.
                        | "theme.scheme.convert"
                        | "theme.scheme.export"
                        | "theme.scheme.from_image"
                        | "theme.slots.resolve"
                        // Stash (stash-v1) is the app's native OneTab; the
                        // CLI has no stash verbs yet.
                        | "stash.create"
                        | "stash.list"
                        | "stash.restore"
                        | "stash.delete"
                        | "stash.import"
                        // The move from classic cmux is the app's: it reads
                        // the plan and records what it made.
                        | "classic_import.plan"
                        | "classic_import.record"
                        // Import from Conductor is the app's: it reads the
                        // plan and records what it made.
                        | "conductor_import.plan"
                        | "conductor_import.record"
                        // The browser import is the app's: it reads
                        // another browser's files, by path.
                        | "browser_import.read"
                        // The app's languages on first use: only the
                        // verified app asks, with its bundle's manifest.
                        | "language_packs.ensure"
                        // Cloud API calls carry the caller's access token;
                        // `cmux cloud` reaches them through its own stdin
                        // request, not a CLI verb per op.
                        | "cloud.artifacts.read"
                        | "cloud.machine.chat_access"
                        | "cloud.machine.personal_read"
                        | "cloud.machine.personal_change"
                        | "cloud.machine.io"
                        | "cloud.machine.share_chat"
                        | "cloud.machine.chat_secrets"
                        | "cloud.machine.chief_start"
                        | "cloud.machine.chief_resize"
                        | "cloud.machine.setup_desktop"
                        | "cloud.machine.fork"
                        | "cloud.owner.acpmux_keyed_start"
                        | "cloud.owner.acpmux_person_holds"
                        | "cloud.owner.fork_run"
                        | "cloud.owner.github_app"
                        | "cloud.owner.github_clone_token"
                        | "cloud.owner.github_complete"
                        | "cloud.owner.github_connect"
                        | "cloud.owner.github_list"
                        | "cloud.owner.github_repos"
                        | "cloud.owner.handoff_begin_turn"
                        | "cloud.owner.handoff_open"
                        | "cloud.owner.handoff_wait"
                        | "cloud.owner.handoffs"
                        | "cloud.owner.harness_login_copy"
                        | "cloud.owner.slack"
                        | "cloud.owner.slack_awake"
                        | "cloud.owner.account"
                        | "cloud.classic.vm"
                        | "cloud.owner.flags"
                        | "cloud.owner.op"
                        | "cloud.owner.turn_checkpoint"
                        | "cloud.owner.turn_rewind"
                        | "cloud.owner.turns"
                        | "cloud.previews.create_link"
                        | "cloud.previews.refresh"
                        | "cloud.previews.revoke_link"
                        | "cloud.runs.cancel"
                        | "cloud.runs.create"
                        | "cloud.runs.sandbox"
                        | "cloud.runs.start"
                        | "cloud.runs.wait"
                        | "cloud.vm.domains"
                        | "cloud.vm.firewall_create"
                        | "cloud.vm.firewall_delete"
                        | "cloud.vm.firewall_get"
                        | "cloud.vm.firewall_list"
                        | "cloud.vm.networks"
                        | "cloud.vm.provision_api"
                        | "cloud.vm.publication_api_keys"
                        | "cloud.vm.publications"
                        | "cloud.vm.revoke_publication_api_key"
                        | "cloud.vm.agent_key_create"
                        | "cloud.vm.scp_endpoint"
                        | "cloud.vm.tunnel_attach"
                        | "cloud.vm.tunnel_detach"
                        | "cloud.vm.tunnel_enroll"
                        | "cloud.vm.tunnel_revoke"
                        | "cloud.vm.tunnel_rotate_key"
                        | "sidebar_layout.update"
                        // The sidebar document (sidebar-doc-v1) is the app's
                        // too; the CLI sets only a section's scroll and row
                        // limit (`sidebar section-scroll`, `section-max-rows`,
                        // both sidebar.section.update with a partial patch).
                        | "sidebar.adopt"
                        | "sidebar.apply"
                        | "sidebar.get"
                        | "sidebar.group.create"
                        | "sidebar.group.ungroup"
                        | "sidebar.group.update"
                        | "sidebar.item.add"
                        | "sidebar.item.remove"
                        | "sidebar.item.remove_ref"
                        | "sidebar.item.update"
                        | "sidebar.move"
                        | "sidebar.pin"
                        | "sidebar.reset"
                        | "sidebar.section.add"
                        | "sidebar.section.move"
                        | "sidebar.section.remove"
                        | "sidebar.section.update"
                        | "sidebar.unpin"
                        // The project list is the app's and its importers'
                        // (plans/cmux-next/projects.md); no CLI verb yet.
                        | "project.list"
                        | "project.observe"
                        | "project.add"
                        | "project.update"
                        | "project.remove"
                        | "project.sync"
                        | "project.source.update"
                        // The hosting app creates its home workspace; the
                        // CLI never offers it (workspace-kind-v1).
                        | "workspace.ensure_home"
                        // The hosting app opens an app's workspace from its
                        // sidebar item (app-screens-v1); no CLI verb yet.
                        | "workspace.ensure_app"
                        // The verified app mints confirmations for its own
                        // page relay; the CLI is never that app.
                        | "origin.confirmation.issue"
                        // Only the user sets where a workspace's agents run,
                        // through the verified app (gate A2).
                        | "workspace.agent_folder.set"
                        // The app's agent pane asks where a new chat starts;
                        // an agent already runs in its folder (cx-9aps).
                        | "workspace.agent_start.get"
                        // Typing and live reply drafts are published by the
                        // participant's own client (the Chief's brain); the
                        // CLI's `cmux chief` only reads them.
                        | "conversation.typing"
                        // A review posts under the person's own GitHub
                        // account from the diff viewer; agents leave drafts
                        // (`git.review.comment`), as MCP's EXCLUDED says.
                        | "git.review.post"
                        | "conversation.draft"
                        // `cmux chief engine|stop` and the chat's /model,
                        // /effort and Ctrl+C send these (cli/chief), outside
                        // the noun grammar.
                        | "chief.engine.get"
                        | "chief.engine.set"
                        | "chief.stop"
                        // Home's Chief settings lists, pauses and deletes
                        // the Chief's automations; the Chief has its own
                        // `automation` tool (optchat-chief automations.rs).
                        | "chief.automation.list"
                        | "chief.automation.update"
                        | "chief.continue"
                        | "chief.retry"
                        // `cmux chief list|new|adopt|edit|delete` send these
                        // (cli/chief/registry.rs), outside the noun grammar.
                        | "chief.profile.list"
                        | "chief.profile.get"
                        | "chief.profile.create"
                        | "chief.profile.adopt"
                        | "chief.profile.update"
                        | "chief.profile.delete"
                        | "chief.profile.avatar.set"
                        | "chief.profile.avatar.get"
                        | "chief.profile.history"
                        | "chief.profile.undo"
                        // `cmux avatar set|get` and the Channels page send these.
                        | "participant.avatar.set"
                        | "participant.avatar.get"
                        // Launch credentials: acpmux and owners call these
                        // on the socket; an agent never mints or rotates.
                        | "credential.verify"
                        | "credential.mint"
                        | "credential.rotate"
                        // The cmux app asks this for a helper it verified.
                        | "closed.lookup"
                        // Apart from settings.list and the recovery verbs (history,
                        // undo, restore, reset --group), daemon settings ops have no
                        // noun-first CLI verb yet, as they have no MCP tool
                        // (83285ad2b3bf; cx-9ce.12, cx-ncc.32).
                        | "settings.edit"
                        | "settings.get"
                        | "settings.reset"
                        | "settings.reset_all"
                        | "settings.schema"
                        | "settings.set"
                        | "settings.snapshot"
                        // The daemon's keybindings ops (cx-9ce.17) are the
                        // Keyboard Shortcuts page's, with no CLI verb or MCP
                        // tool yet, like the settings ops.
                        | "keybindings.get"
                        | "keybindings.remove"
                        | "keybindings.reset"
                        | "keybindings.set"
                        // History ops are reached through `cmux history`
                        // (cx-gzh.15), not the noun grammar; the page and
                        // omnibox ops are the browser host's and the app's.
                        | "history.entries.list"
                        | "history.entries.remove"
                        | "history.site.remove"
                        | "history.clear"
                        | "history.restore"
                        | "history.backups.purge"
                        | "history.visit.record"
                        | "history.visit.title"
                        | "history.visit.import"
                        | "history.trail.record"
                        | "history.visit.remove"
                        | "history.visit.summaries"
            )
        })
        .map(String::as_str)
        .collect::<std::collections::BTreeSet<_>>();
    assert_eq!(seen, expected, "safe CLI operation coverage drifted from the catalog");
    // Fields only the app that hosts a browser page writes (its record's
    // owner and history list), and a connection's own capability set; the
    // CLI never sets them.
    let app_owned = [
        ("tab.update", "owner"),
        ("tab.update", "back"),
        ("tab.update", "forward"),
        // The guarded attention clear: an app acknowledging the mark it captured
        // (`extra.attention.request_id`) sends it with `attention:null`; the CLI
        // keeps the unconditional clear (docs/protocol.md, #27497).
        ("tab.update", "attention_request_id"),
        ("client.metadata.update", "capabilities"),
        // workspace.create's place hint comes from the terminal the CLI runs
        // in (CMUX_WORKSPACE_ID, command/workspace.rs), never from a flag.
        ("workspace.create", "created_by"),
        // layout.bulk: the CLI names the anchor by its selector and has no
        // selection; apps and MCP send anchor and ids.
        ("layout.bulk", "anchor"),
        ("layout.bulk", "ids"),
        // The settings recovery verbs declare no origin: the daemon CLI has no
        // fake approval path for user-only settings (cli.rs daemon_settings_scope);
        // the app and MCP send theirs.
        ("settings.undo", "origin"),
        ("settings.restore", "origin"),
        ("settings.reset_group", "origin"),
        // git.status's github: the Changes sidebar's pull request list asks for github_repo
        // (#44129); `cmux git status` prints the working tree's status and never sends it.
        ("git.status", "github"),
        // terminal.output_read's recovery token: a client that reconnects to a live terminal
        // echoes it to resume output (#43185); a one-shot `cmux terminal read` never sends it.
        ("terminal.output_read", "recovery"),
    ];
    // Every operation's drift at once, so one run names all of it.
    let mut drift = Vec::new();
    for operation in &expected {
        let catalog_fields = catalog["operations"][operation]["params"]["fields"]
            .as_object()
            .unwrap()
            .keys()
            .filter(|field| !app_owned.contains(&(*operation, field.as_str())))
            .cloned()
            .collect::<std::collections::BTreeSet<_>>();
        let covered = covered_fields.get(operation).cloned().unwrap_or_default();
        if covered != catalog_fields {
            let missing = catalog_fields.difference(&covered).cloned().collect::<Vec<_>>();
            let extra = covered.difference(&catalog_fields).cloned().collect::<Vec<_>>();
            drift.push(format!("{operation}: no exercised CLI representation for {missing:?}; not in the catalog: {extra:?}"));
        }
    }
    assert!(
        drift.is_empty(),
        "catalog fields with no exercised CLI representation:\n{}",
        drift.join("\n")
    );
}
