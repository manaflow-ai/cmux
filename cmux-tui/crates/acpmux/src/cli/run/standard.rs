//! Owns the primary session and prompt command dispatch arms.

use super::*;
use cmux_json::JsonSet as _;
use std::io::IsTerminal;
use std::sync::Arc;

pub(super) fn handles(cmd: &Command) -> bool {
    matches!(
        cmd,
        Command::Dispatch(..)
            | Command::Bg(..)
            | Command::Notices { .. }
            | Command::Open(..)
            | Command::OpenTab(..)
            | Command::Briefs(..)
            | Command::Wait { .. }
            | Command::Ensure { .. }
            | Command::Continue(..)
            | Command::History { .. }
            | Command::Search { .. }
            | Command::SessionSearch(..)
            | Command::TagCmd { .. }
            | Command::UnsettleCmd { .. }
            | Command::Archive { .. }
            | Command::Unarchive { .. }
            | Command::RulesCmd { .. }
            | Command::Compare { .. }
            | Command::Preset { .. }
            | Command::Models { .. }
            | Command::WarmHome { .. }
            | Command::SpareShapes
            | Command::Reload
            | Command::Schema
            | Command::Defaults { .. }
            | Command::Skill
            | Command::Last { .. }
            | Command::Pending
            | Command::Ls(..)
            | Command::New(..)
            | Command::Send { .. }
            | Command::Inbox(..)
            | Command::Listen { .. }
            | Command::Deliver { .. }
            | Command::Chats(..)
            | Command::Board
            | Command::Process(..)
            | Command::Gc { .. }
            | Command::Worktree(..)
            | Command::Care(..)
            | Command::Fetch(..)
            | Command::Group(..)
            | Command::Account(..)
            | Command::ShareHost(..)
            | Command::Attach { .. }
            | Command::ResumeHere { .. }
            | Command::Tail { .. }
            | Command::Info { .. }
    )
}

pub(super) async fn run(cmd: Command, json_out: bool, suppress_reads: bool) -> Result<()> {
    let deadline = caller_deadline(match &cmd {
        Command::New(args) => args.timeout,
        Command::Send { timeout, .. } => *timeout,
        _ => None,
    })?;
    match cmd {
        Command::Dispatch(args) => dispatch(connect(true).await?, args, json_out).await,
        Command::Bg(cmd) => {
            let client = connect(true).await?;
            crate::cli::bg::run(client.as_ref(), cmd, json_out).await
        }
        Command::Notices { session, thread, mark_read } => {
            let session = session
                .or_else(|| std::env::var(crate::acpmux_mcp::SESSION_ENV).ok())
                .filter(|id| !id.trim().is_empty())
                .ok_or_else(|| {
                    crate::cli::errors::AppError::usage(
                        "notices needs a session, or ACPMUX_SESSION_ID inside an agent session",
                    )
                })?;
            let client = connect(true).await?;
            crate::cli::session_inbox::run(
                client.as_ref(),
                &session,
                thread.as_deref(),
                mark_read,
                None,
                None,
                None,
                None,
                false,
                json_out,
            )
            .await
        }
        Command::Open(args) => crate::cli::app_bridge::run(args, false, json_out).await,
        Command::OpenTab(args) => crate::cli::app_bridge::run(args, true, json_out).await,
        Command::Briefs(cmd) => briefs(connect(true).await?, cmd, json_out).await,
        Command::Wait {
            sessions,
            timeout,
            all,
            any: _,
            print,
            until,
            match_text,
            regex,
            notify,
        } => {
            let client = connect(true).await?;
            let matcher = match (match_text, regex) {
                (Some(t), _) => Some(orchestrate::Matcher::Text(t)),
                (None, Some(r)) => {
                    Some(orchestrate::Matcher::Regex(regex::Regex::new(&r).map_err(|e| {
                        errors::AppError::new(errors::Code::Usage, "invalid_regex", e.to_string())
                    })?))
                }
                _ => None,
            };
            orchestrate::wait(
                client,
                orchestrate::WaitOpts {
                    sessions,
                    until,
                    all,
                    timeout: Some(timeout),
                    print,
                    notify,
                    matcher,
                },
                json_out,
            )
            .await
        }
        Command::Ensure {
            name,
            model,
            preset,
            host,
            cwd,
            policy,
            effort,
            tags,
            harness_from,
            full,
        } => {
            orchestrate::ensure(
                connect(true).await?,
                &name,
                model,
                preset,
                host,
                cwd,
                policy,
                effort,
                tags,
                harness_from,
                full,
                json_out,
            )
            .await
        }
        Command::Continue(args) => {
            crate::cli::handoff::run(connect(true).await?, args, json_out).await
        }
        Command::History { session, limit } => {
            orchestrate::history(connect(true).await?, &session, limit, json_out).await
        }
        Command::Search { query, limit } => {
            crate::cli::session_search::all(connect(true).await?, query.join(" "), limit, json_out)
                .await
        }
        Command::SessionSearch(args) => {
            crate::cli::session_search::run(connect(true).await?, args, json_out).await
        }
        Command::TagCmd { session, assignments, remove, ttl } => {
            orchestrate::tag(connect(true).await?, &session, assignments, remove, ttl, json_out)
                .await
        }
        Command::UnsettleCmd { session } => {
            orchestrate::unsettle(connect(true).await?, &session, json_out).await
        }
        Command::Archive { sessions } => {
            crate::cli::archive::run(connect(true).await?, sessions, true, json_out).await
        }
        Command::Unarchive { sessions } => {
            crate::cli::archive::run(connect(true).await?, sessions, false, json_out).await
        }
        Command::RulesCmd { session, rules, clear } => {
            orchestrate::rules(connect(true).await?, &session, rules, clear, json_out).await
        }
        Command::Compare { harnesses: agents, prompt, cwd, policy, timeout } => {
            let prompt = arg_or_stdin(&prompt)?;
            orchestrate::compare(
                connect(true).await?,
                agents,
                prompt,
                cwd,
                policy,
                timeout,
                json_out,
            )
            .await
        }
        Command::Preset { name, pairs, clear } => {
            orchestrate::preset(connect(true).await?, name, pairs, clear, json_out).await
        }
        Command::Models { refresh } => {
            let client = connect(true).await?;
            let v = client.request("_acpmux/models", json!({"refresh": refresh})).await?;
            if json_out {
                print_json(&v);
                return Ok(());
            }
            for h in v.get("harnesses").and_then(Value::as_array).into_iter().flatten() {
                let agent = h.get("harness").and_then(Value::as_str).unwrap_or("?");
                let ids: Vec<&str> = h
                    .get("models")
                    .and_then(Value::as_array)
                    .map(|a| a.iter().filter_map(|m| m.get("id").and_then(Value::as_str)).collect())
                    .unwrap_or_default();
                println!("{agent} ({})", ids.len());
                for id in ids {
                    println!("  {id}");
                }
            }
            Ok(())
        }
        Command::WarmHome { wait, shapes } => {
            let client = connect(true).await?;
            // `HARNESS[:MODEL]`: the model is everything after the first colon.
            let shapes: Vec<Value> = shapes
                .iter()
                .map(|s| match s.split_once(':') {
                    Some((h, m)) => json!({"harness": h, "model": m}),
                    None => json!({"harness": s}),
                })
                .collect();
            let v = client
                .request(
                    method::MUX_PREWARM,
                    json!({"reserveHome": true, "wait": wait, "shapes": shapes}),
                )
                .await?;
            if json_out {
                print_json(&v);
            } else {
                let state = v.get("state").and_then(Value::as_str).unwrap_or("not accepted");
                println!("home chat warm: {state}");
            }
            Ok(())
        }
        Command::SpareShapes => {
            // Read from this machine's own file, no daemon: the shapes a Cloud spare warms for
            // this person (`warm-home --shape`).
            print_json(&Value::Array(crate::hub::person_spare_shapes()));
            Ok(())
        }
        Command::Reload => {
            let client = connect(true).await?;
            let v = client.request(method::MUX_RELOAD_CONFIG, json!({})).await?;
            if json_out {
                print_json(&v);
            } else {
                let count = v.get("harnesses").and_then(Value::as_array).map(Vec::len).unwrap_or(0);
                println!("reloaded catalog ({count} harnesses; existing sessions kept running)");
            }
            Ok(())
        }
        Command::Schema => {
            use std::io::Write;
            let _ = std::io::stdout().write_all(crate::schema::SCHEMA.inflate().as_bytes());
            Ok(())
        }
        Command::Defaults { family, pairs, clear } => {
            orchestrate::defaults(connect(true).await?, family, pairs, clear, json_out).await
        }
        Command::Skill => {
            use std::io::Write;
            let _ = std::io::stdout().write_all(orchestrate::guide().as_bytes());
            Ok(())
        }
        Command::Last { session, count } => {
            let client = connect(true).await?;
            // The daemon connection is the liveness boundary: a live peer may
            // take as long as it needs to page a large transcript, while EOF
            // still fails the request promptly.
            let id = resolve_id(&client, &session).await?;
            let replies = crate::cli::slow_notice::noted(
                "the last replies",
                last_replies(&client, &id, count),
            )
            .await?;
            if json_out {
                print_json(&json!({"sessionId": id, "replies": replies}));
            } else {
                for (i, r) in replies.iter().enumerate() {
                    if i > 0 {
                        println!("\n---\n");
                    }
                    println!("{r}");
                }
            }
            Ok(())
        }
        Command::Pending => {
            let client = connect(true).await?;
            let via = crate::cli::list_read::Via::daemon();
            print!("{}", pending_output(&client, via, json_out).await?);
            Ok(())
        }
        Command::Ls(args) => super::ls::run(args, json_out).await,
        Command::New(args) => {
            let mut args = *args;
            for notice in args.apply_compat() {
                eprintln!("{notice}");
            }
            if args.parent.is_some() {
                return super::parent::run(args, json_out, deadline).await;
            }
            // Checked before connecting, so the error needs no daemon. Preparing first preserves
            // launch-file semantics and rejects whitespace-only prompt words like `new "  "`.
            let launch = launch::Launch::prepare(&args)?;
            // A promptless `new` opens the full-screen TUI. In a pipe (the
            // common agent/scripting case), refuse before connecting so the
            // caller gets an immediate, stable usage error.
            let promptless =
                args.prompt.join(" ").trim().is_empty() && launch.file_prompt.is_none();
            if new_requires_tty(
                json_out,
                promptless,
                args.detach,
                std::io::stdin().is_terminal(),
                std::io::stdout().is_terminal(),
            ) {
                return Err(errors::AppError::usage(
                    "acpmux new without a prompt needs a terminal; pass a prompt or -d",
                )
                .into());
            }
            // A name that reads as an id gets a one-line hint; it is never refused.
            if let Some(hint) = launch.name.as_deref().and_then(crate::session_name::naming_hint) {
                eprintln!("{hint}");
            }
            let setup_name = launch.name.as_deref().unwrap_or("new");
            let mut client = before_deadline(deadline, setup_name, connect(true)).await?;
            // A machine a person works at places command-line sessions on a fleet host
            // (`cli/place.rs` `new_target`); the app's chats never come through here.
            let interactive = crate::cli::place::here_is_interactive();
            let folder_named = args.cwd.is_some() || launch.worktree.is_some();
            let target =
                crate::cli::place::new_target(args.host.as_deref(), interactive, folder_named);
<<<<<<< ours
            // The work the pick placed, to place again after a refusal (`place::try_next`).
            let placed_work = match &target {
                crate::cli::place::Target::Place(work) => Some(*work),
                _ => None,
            };
            let placed = placed_work.is_some();
            let mut host = match target {
=======
            let placed = matches!(target, crate::cli::place::Target::Place(_));
            let host = match target {
>>>>>>> theirs
                crate::cli::place::Target::Place(work) => {
                    before_deadline(
                        deadline,
                        setup_name,
                        crate::cli::place::resolve(
                            &client,
                            work,
                            launch.name.as_deref(),
                            launch.reuse,
                            interactive,
                            args.host.is_none(),
<<<<<<< ours
                            &[],
                            args.host
                                .as_deref()
                                .is_some_and(|host| host.eq_ignore_ascii_case("auto")),
=======
                            args.host
                                .as_deref()
                                .is_some_and(|host| host.eq_ignore_ascii_case("auto")),
>>>>>>> theirs
                        ),
                    )
                    .await?
                }
                crate::cli::place::Target::Host(h) => Some(h),
                crate::cli::place::Target::Here => None,
                crate::cli::place::Target::HereForFolder => {
                    eprintln!("{}", crate::cli::place::FOLDER_HERE);
                    None
                }
            };
            let cwd = match &launch.worktree {
                Some((_, repo)) => Some(repo.clone()),
                None => new_session_cwd(host.as_deref(), args.cwd.clone())?,
            };
            let mut meta = json!({});
            if let Some(spec) = &args.model {
                let (h, m) = orchestrate::split_target(spec);
                meta["harness"] = json!(h);
                if let Some(m) = m {
                    meta["model"] = json!(m);
                }
            }
            if let Some(p) = &args.preset {
                meta["preset"] = json!(p);
            }
            if let Some(h) = &host {
                meta["peer"] = json!(h);
            }
            if placed {
                meta["autoPlace"] = json!(true);
            }
            if args.force_admit {
                meta["forceAdmit"] = json!(true);
            }
            if let Some(n) = &launch.name {
                meta.set("name", json!(n));
                // Placed or started on another machine, it keeps its name: a taken one gets a
                // `-N` suffix there, never the agent's name. `--reuse` finds the one running.
                if keeps_name_suffixed(placed, host.as_deref(), launch.reuse) {
                    meta.set("ifNameTaken", json!(crate::hub::SUFFIX_TAKEN_NAME));
                }
            }
            if let Some(p) = &args.policy {
                meta["policy"] = json!(p);
            }
            if let Some(m) = &args.mode {
                meta["mode"] = json!(m);
            }
            if args.require_asking {
                // A daemon that does not list it would start the session unchecked.
                if !client.daemon_lists(crate::hub::require_asking::FEATURE) {
                    anyhow::bail!(
                        "the running acpmux daemon is older than this CLI and cannot refuse a \
                         start that would not ask, so nothing started; `acpmux daemon restart` \
                         runs the installed one"
                    );
                }
                meta.set(crate::hub::require_asking::FIELD, json!(true));
            }
            if let Some(e) = &args.effort {
                meta["effort"] = json!(e);
            }
            launch::successor_meta(&args, &mut meta);
            meta["argv"] = json!(crate::cli::entry::original_args());
            if let Some(prompt) = &launch.file_prompt {
                meta["promptFileText"] = json!(prompt);
            }
            if !args.tags.is_empty() {
                meta["tags"] = orchestrate::parse_tags(&args.tags)?;
            }
            // A detached launch only queues its prompt, with --json too. Known
            // before the create (a prompt file or words make the first prompt).
            // `--ephemeral` is never such a launch: a throwaway's session goes once its
            // reply is printed, and a detached one had nothing left to purge it. `acpmux
            // run` and `exec` detach, and a prompt file made that a launch, so the
            // condition-trigger evaluator's `run --ephemeral --prompt-file -` (no
            // `--wait`) left 138 of its decision chats on a lane VM (2026-11-26).
            let one_shot = launch.first_prompt(&args, &Value::Null).is_some()
                && (args.quiet || json_out || args.ephemeral)
                && !(args.detach && launch.launches() && !args.ephemeral);
            // Checked before the session exists, so a bad value leaves none behind.
            let on_permission = OnPermission::parse(&args.on_permission)?;
            // A route check an agent runs from its shell ("Reply with only: OK",
            // `probe_prompt.rs`) is a throwaway, never the agent's subagent: a one-shot
            // one goes as an ephemeral chat does once its reply is printed. A named
            // one is kept, since the agent may check a worker is up before giving it
            // its task; only `--ephemeral` purges that.
            let probe = std::env::var("ACPMUX_SESSION_ID").is_ok_and(|id| !id.is_empty())
                && crate::probe_prompt::is_probe(&args.prompt.join(" "));
            let ephemeral = one_shot && (args.ephemeral || (probe && args.name.is_none()));
            // The daemon purges an ephemeral session when this connection ends
            // (`server/ephemeral.rs`), however the CLI exits: killed during the
            // turn, by a caller's timeout, or a lost connection. The kill after
            // the reply below stays the normal path.
            if ephemeral {
                meta["ephemeral"] = json!(true);
            }
            if let Some((w, _)) = &launch.worktree {
                meta["worktree"] = w.clone();
            }
            if let Some(tools) = launch.disallowed_tools() {
                meta["disallowedTools"] = tools;
            }
            // A session of this name already running is the one asked for:
            // found before the create, or after losing the create to another
            // launcher with the same name.
<<<<<<< ours
            let key_on = |host: &Option<String>| {
                launch.name.as_ref().map(|n| match host {
                    Some(h) => format!("{h}/{n}"),
                    None => n.clone(),
                })
            };
            let mut key = key_on(&host);
            // The machines whose remote chain refused this automatic start (`place::try_next`).
            let mut refused_here: Vec<String> = Vec::new();
            // A lane host with no room starts it on the peer its placement picks
            // (`hub/admission_redirect.rs`): asked only of a daemon that lists it, so an
            // older daemon gets the create it always did.
            if asks_place_redirect(
                host.as_deref(),
                placed,
                interactive,
                folder_named,
                ephemeral || probe,
                launch.reuse,
            ) && client.daemon_lists(crate::hub::admission_redirect::CAPABILITY)
            {
                meta.set(crate::hub::admission_redirect::FIELD, json!(1));
            }
            // This create's key (`hub/create_key.rs`): sent again with it after a restart, it
            // gets the session the first one made, or makes it, never a second one.
            meta.set(crate::hub::create_key::FIELD, json!(uuid::Uuid::now_v7().to_string()));
=======
            let key = launch.name.as_ref().map(|n| match &host {
                Some(h) => format!("{h}/{n}"),
                None => n.clone(),
            });
            // A lane host with no room starts it on the peer its placement picks
            // (`hub/admission_redirect.rs`): asked only of a daemon that lists it, so an
            // older daemon gets the create it always did.
            if asks_place_redirect(
                host.as_deref(),
                placed,
                interactive,
                folder_named,
                ephemeral || probe,
                launch.reuse,
            ) && client.daemon_lists(crate::hub::admission_redirect::CAPABILITY)
            {
                meta.set(crate::hub::admission_redirect::FIELD, json!(1));
            }
            // This create's key (`hub/create_key.rs`): sent again with it after a restart, it
            // gets the session the first one made, or makes it, never a second one.
            meta.set(crate::hub::create_key::FIELD, json!(uuid::Uuid::now_v7().to_string()));
>>>>>>> theirs
            let mut p = json!({"mcpServers": [], "_meta": {"acpmux": meta}});
            if let Some(cwd) = &cwd {
                p["cwd"] = json!(cwd);
            }
            let parentless = ephemeral || probe || args.no_parent;
            // A daemon restarted while this create waits (the app's keyed acpmux
            // start, a machine update) closes the connection with no reply, and the
            // create may already have happened. A named `--reuse` launch reconnects
            // and runs the whole find-or-create again, so it finds that session and
            // never makes a second one; a handover can happen twice in a row
            // (systemd's daemon taking over one the CLI started), hence two tries.
            // Any other create resends its create key (`hub/create_key.rs`) to a daemon that
            // keeps keys, when the one that closed kept them too: the next daemon answers
            // with the session the first made, or makes it. A restart while it waits (a
            // self-update under a benchmark's `new -d`, a lane VM 2026-11-21) then
            // never fails the create, and never makes two. Only to this daemon's own
            // sessions: one on a peer may run a daemon that ignores the key. Without a key
            // a retry could make a duplicate: no retry, except after the daemon's shutdown
            // refused the create before making anything (`refused_before_create`).
            let mut reconnects = 0;
            let (v, reused, lost_race) = loop {
                // An Auto start may wait for a machine being added: say so when it begins.
                if placed {
                    client.print_admission_waiting();
                }
                match find_or_create(
                    &client,
                    deadline,
                    setup_name,
                    key.as_deref().filter(|_| launch.reuse),
                    p.clone(),
                    parentless,
                )
                .await
                {
                    Err(error)
                        if reconnects < NEW_RECONNECTS
                            && ((launch.reuse && key.is_some() && daemon_closed_error(&error))
                                || refused_before_create(&error)
                                || (daemon_closed_error(&error)
                                    && keyed_resend(host.as_deref(), &client))) =>
                    {
                        reconnects += 1;
                        let named = launch.reuse && key.is_some();
                        let next =
                            before_deadline(deadline, setup_name, reconnect_after_update()).await?;
                        // A daemon that keeps no keys (a rollback) could make a second one.
                        if !named
                            && !refused_before_create(&error)
                            && !keyed_resend(host.as_deref(), &next)
                        {
                            return Err(error);
                        }
                        client = next;
                    }
<<<<<<< ours
                    // The pick's own remote chain refused the start, so nothing started there:
                    // place it again without that machine for the rest of this start, and start on the next one.
                    Err(error)
                        if crate::cli::place::try_next(
                            placed,
                            host.as_deref(),
                            refused_here.len() + 1,
                            &error,
                        ) =>
                    {
                        let refused = host.clone().unwrap_or_default();
                        refused_here.push(refused.clone());
                        let said = error.to_string();
                        eprintln!("{}", said.lines().next().unwrap_or_default());
                        eprintln!("{}", crate::cli::place::next_line(&refused));
                        let next = match before_deadline(
                            deadline,
                            setup_name,
                            crate::cli::place::resolve(
                                &client,
                                placed_work.unwrap_or("agent"),
                                launch.name.as_deref(),
                                launch.reuse,
                                interactive,
                                args.host.is_none(),
                                &refused_here,
                                args.host
                                    .as_deref()
                                    .is_some_and(|host| host.eq_ignore_ascii_case("auto")),
                            ),
                        )
                        .await
                        {
                            Ok(next) => next,
                            Err(none) => {
                                return Err(error.context(format!(
                                    "{refused} refused the start, and no next machine took it \
                                     ({none:#})"
                                )));
                            }
                        };
                        // A daemon without `skip` may pick it again: that is no next machine.
                        if next.as_ref().is_some_and(|n| refused_here.contains(n)) {
                            return Err(error);
                        }
                        host = next;
                        key = key_on(&host);
                        // `p` was built above as `{"_meta": {"acpmux": {..}}}`: both are objects.
                        if let Some(m) =
                            p.pointer_mut("/_meta/acpmux").and_then(Value::as_object_mut)
                        {
                            match &host {
                                Some(h) => {
                                    m.insert("peer".to_owned(), json!(h));
                                }
                                None => {
                                    m.remove("peer");
                                }
                            }
                        }
                        if launch.worktree.is_none() {
                            let cwd = new_session_cwd(host.as_deref(), args.cwd.clone())?;
                            if let Some(o) = p.as_object_mut() {
                                match cwd {
                                    Some(cwd) => {
                                        o.insert("cwd".to_owned(), json!(cwd));
                                    }
                                    None => {
                                        o.remove("cwd");
                                    }
                                }
                            }
                        }
                    }
                    // A machine this daemon has no peer for may still be reached by the
                    // configured new relay (`new_relay.rs`).
                    Err(error) => match crate::cli::new_relay::for_refusal(
                        host.as_deref(),
                        &error,
                        promptless,
                    ) {
                        Some((relay, machine, words)) => {
                            return crate::cli::new_relay::start(
                                relay, &machine, words, json_out, deadline,
                            )
                            .await;
                        }
                        None => return Err(error),
                    },
                    Ok(found) => break found,
=======
                    // A machine this daemon has no peer for may still be reached by the
                    // configured new relay (`new_relay.rs`).
                    Err(error) => match crate::cli::new_relay::for_refusal(
                        host.as_deref(),
                        &error,
                        promptless,
                    ) {
                        Some((relay, machine, words)) => {
                            return crate::cli::new_relay::start(
                                relay, &machine, words, json_out, deadline,
                            )
                            .await;
                        }
                        None => return Err(error),
                    },
                    Ok(found) => break found,
>>>>>>> theirs
                }
            };
            let id = crate::cli::resolve::routed_id(&v)?;
            let session_id = v["sessionId"].as_str().unwrap_or_default();
            let session_id = v["peer"]
                .as_str()
                .and_then(|peer| session_id.strip_prefix(&format!("{peer}/")))
                .unwrap_or(session_id);
            // Keep the host-qualified route for every follow-up request. A peer may
            // legitimately return the same raw id as a local session; using the raw id
            // here would send prompts, info and lifecycle controls to the local chat.
            let route_id = id.as_str();
            if reused.is_none() {
                launch::print_new_warnings(&v);
            }
            // Placed on a peer by the daemon: it runs there, as if `--host` had named it.
            let host = host.or_else(|| placed_on(&v));
            let name = v
                .pointer("/_meta/acpmux/name")
                .or_else(|| v.get("name"))
                .and_then(Value::as_str)
                .unwrap_or(session_id)
                .to_owned();
            // Its name was taken there: it runs under the suffixed one (`ifNameTaken`).
            if let Some(asked) = v.pointer("/_meta/acpmux/requestedName").and_then(Value::as_str) {
                eprintln!("{asked:?} is taken there, so the session is named {name:?}");
            }
            // A failed sidebar step is an error after the session has been
            // created, so scripts can retry only the exact open command.
            let daemon_cli_path = client.daemon_cli_path();
            let show = || -> Result<()> {
                if let Some(group) = &args.group {
                    // Only explicit names opt into the app's predecessor-row reuse.
                    // Generated names can be identical on independent peers.
                    let title =
                        launch.name.as_ref().map(|_| launch.title.as_deref().unwrap_or(&name));
                    // An unnamed launch still names its workspace for the session (never
                    // `workspace-N`), through an argument that reuses no predecessor row.
                    let peer = v.get("peer").and_then(Value::as_str);
                    let default_name = launch::default_workspace_name(&name, session_id, peer);
                    launch::show_in_group(
                        &id,
                        &name,
                        title,
                        default_name.as_deref(),
                        group,
                        daemon_cli_path.as_deref(),
                        deadline,
                    )?;
                }
                Ok(())
            };
            if let Some(info) = &reused {
                launch::check_reusable(
                    info,
                    &name,
                    launch.worktree.as_ref().map(|(_, r)| r.as_path()),
                )?;
                // Its first prompt went with the first run and is not sent
                // twice, unless that run stopped before sending it.
                let first = launch
                    .first_prompt(&args, &v)
                    .filter(|_| !lost_race && launch::never_prompted(info));
                if let Some(text) = &first {
                    let prompt = first_prompt_id(&args);
                    let accepted = before_deadline(
                        deadline,
                        route_id,
                        queue_prompt(client, route_id, text, false, None, &prompt),
                    )
                    .await?;
                    if !json_out {
                        warn_host_pressure(&accepted, crate::cli::host_budget::Done::Started);
                    }
                }
                show()?;
                if json_out {
                    let mut info = info.clone();
                    info["reused"] = json!(true);
                    info["prompted"] = json!(first.is_some());
                    print_json(&crate::cli::output::session_record(info, args.full));
                } else if first.is_some() {
                    println!(
                        "reused {name} ({}): it had no prompt yet, so its first prompt is queued",
                        session_id.get(..8).unwrap_or(session_id)
                    );
                } else {
                    println!(
                        "reused {name} ({}): it already runs, so the prompt was not sent again; \
                         use `{} send {name}` to give it more",
                        session_id.get(..8).unwrap_or(session_id),
                        crate::cli::entry::program()
                    );
                }
                return Ok(());
            }
            let first = launch.first_prompt(&args, &v);
            // A detached launch must already have its instructions if the CLI
            // is interrupted while the app is opening its workspace.
            let queue_before_open = args.detach && !one_shot;
            if queue_before_open && let Some(text) = &first {
                let prompt = first_prompt_id(&args);
                let accepted = before_deadline(
                    deadline,
                    route_id,
                    queue_prompt(client.clone(), route_id, text, false, None, &prompt),
                )
                .await?;
                if !json_out {
                    warn_host_pressure(&accepted, crate::cli::host_budget::Done::Started);
                }
            }
            if let Err(mut open_error) = show() {
                if !queue_before_open && let Some(text) = &first {
                    let prompt = first_prompt_id(&args);
                    if let Err(error) = before_deadline(
                        deadline,
                        route_id,
                        queue_prompt(client.clone(), route_id, text, false, None, &prompt),
                    )
                    .await
                    {
                        open_error =
                            anyhow!("{open_error}; first prompt was not confirmed: {error}");
                    }
                }
                if ephemeral
                    && host.is_none()
                    && let Err(error) = before_deadline(
                        deadline,
                        route_id,
                        client.request(method::MUX_KEEP, json!({"sessionId": route_id})),
                    )
                    .await
                {
                    open_error = anyhow!(
                        "{open_error}; the ephemeral session could not be retained: {error}; retry the launch without --ephemeral"
                    );
                }
                return Err(open_error);
            }
            if json_out && !one_shot {
                let mut info = before_deadline(deadline, route_id, async {
                    Ok(client
                        .request(method::MUX_INFO, json!({"sessionId": route_id}))
                        .await
                        .unwrap_or(v.clone()))
                })
                .await?;
                if let Some(w) = v.pointer("/_meta/acpmux/worktree") {
                    info["worktree"] = w.clone();
                }
                if let Some(a) = v.pointer("/_meta/acpmux/admission") {
                    info["admission"] = a.clone();
                }
                print_json(&crate::cli::output::session_record(info, args.full));
            } else if !one_shot {
                let folder = v.pointer("/_meta/acpmux/cwd").and_then(Value::as_str);
                let line = crate::cli::session_folder::created_line(
                    &name,
                    session_id,
                    host.as_deref(),
                    folder,
                );
                println!("{line}");
                if let Some(w) = v.pointer("/_meta/acpmux/worktree") {
                    let g = |k: &str| w.get(k).and_then(Value::as_str).unwrap_or_default();
                    println!("  worktree {} on {} from {}", g("root"), g("branch"), g("base"));
                }
                // Before it works: an allow it asks for is the app's alone.
                if on_permission == OnPermission::Wait
                    && let Ok(info) = before_deadline(deadline, route_id, async {
                        Ok(client.request(method::MUX_INFO, json!({"sessionId": route_id})).await)
                    })
                    .await?
                    && let Some(note) = crate::question_answer::app_allow_note(&info, &name)
                {
                    eprintln!("{note}");
                }
            }
            if let Some(text) = first {
                let prompt = first_prompt_id(&args);
                if one_shot {
                    let opts = CollectOpts {
                        timeout: args.timeout,
                        deadline,
                        on_permission,
                        stall_secs: args.stall,
                        retries: args.retries,
                        steer: false,
                    };
                    let outcome =
                        collect_reply(client.clone(), route_id, &text, opts, &prompt).await;
                    if ephemeral {
                        let _ = before_deadline(
                            deadline,
                            route_id,
                            client.request(
                                method::MUX_KILL,
                                json!({"sessionId": route_id, "purge": true}),
                            ),
                        )
                        .await;
                    }
                    let r = outcome?;
                    if json_out {
                        let mut out = json!({"sessionId": session_id, "name": name, "reply": r.reply, "stopReason": r.stop_reason, "permissions": r.permissions_asked, "permissionsDenied": r.permissions_denied, "ephemeral": ephemeral});
                        if v["peer"].is_string() {
                            out["peer"] = v["peer"].clone();
                            out["qualifiedSessionId"] = json!(id);
                        }
                        if let Some(a) = v.pointer("/_meta/acpmux/admission") {
                            out["admission"] = a.clone();
                        }
                        print_json(&out);
                    } else {
                        println!("{}", r.reply);
                    }
                    return Ok(());
                }
                if args.detach {
                    return Ok(());
                }
                let opts = CollectOpts {
                    timeout: args.timeout,
                    deadline,
                    on_permission,
                    stall_secs: args.stall,
                    retries: args.retries,
                    steer: false,
                };
                return stream_prompt(
                    client,
                    route_id,
                    &text,
                    false,
                    false,
                    json_out,
                    opts,
                    suppress_reads,
                    &prompt,
                )
                .await;
            }
            if args.detach || json_out {
                return Ok(());
            }
            crate::tui_entry::run(client, Some(route_id.to_owned())).await
        }
        Command::Send {
            session,
            prompt,
            steer,
            no_steer,
            no_wait,
            wait,
            quiet,
            timeout,
            on_permission,
            stall,
            prompt_id,
            from,
            sender_token_file,
            status,
            supersede,
            class,
            inbox,
            relay,
            attach,
            tag,
            dry_run,
            notice,
            gather,
            within,
        } => {
            if let Some(delivery) = status {
                let client = before_deadline(deadline, &delivery, connect(true)).await?;
                if delivery.is_empty() {
                    return super::send_async::list(&client, None, json_out).await;
                }
                return before_deadline(
                    deadline,
                    &delivery,
                    super::send_async::status(&client, &delivery, json_out),
                )
                .await;
            }
            let mut prompt_id = PromptId::new(prompt_id);
            // A tool's notice names its sender (`cli/send_notice.rs`), so it is a named sender's
            // message on any daemon, one that knows no notice too.
            let notice = crate::cli::send_notice::of_args(*notice, from.as_deref(), |k| {
                std::env::var(k).ok()
            })?;
            let from = from.or_else(|| notice.as_ref().map(|n| n.sender().to_owned()));
            // A relay names its sender by where it came from when it gave no --from: another
            // agent's message, which queues and steers as one, never the person's. The label fits
            // `fromAgent`; the relay record (`relay_fields`) carries the whole name. The thread key
            // comes from that cut label, so two relayed names sharing their first 64 characters
            // share a thread (the record still tells them apart).
            let relayed = relay
                .relayed_from
                .as_deref()
                .filter(|_| relay.relay.is_some())
                .map(crate::prompt_provenance::relayed_label)
                .filter(|label| !label.is_empty());
            // A Claude Code chat acpmux did not start, sending as no one: nothing can reply to it
            // until it registers, so the send starts that (`cli/reply_address.rs`).
            let auto_register =
                crate::cli::reply_address::of_this_process(from.is_some() || relayed.is_some());
            // The harness or app it runs in says where it came from: provenance beside the prompt,
            // self-reported (Leo, 2026-11-07: "ACPMux should also auto-detect that you sent it
            // from...").
            (prompt_id.from_agent, prompt_id.sender_harness) =
                crate::sender_harness::of_this_send(from.or(relayed));
            prompt_id.from_harness =
                crate::cli::sender::harness_of_this_process().map(str::to_owned);
            prompt_id.cli_host = crate::cli::sender::person_host(prompt_id.from_agent.is_some());
            // This host's sender token, which proves a named sender is one the owner set up
            // (`sender_token.rs`). Read before connecting, so a missing file fails the send at once.
            prompt_id.sender_token =
                crate::sender_token::of_this_send(sender_token_file.as_deref())?;
            let superseding = supersede.is_some();
            prompt_id.supersede = supersede;
            let classed = class.is_some();
            // Clap already validated the explicit class. Keep it separate from inferred defaults.
            let relay_class = class.as_deref().and_then(crate::prompt_class::PromptClass::parse);
            prompt_id.class = class;
            prompt_id.within = within;
            prompt_id.notice = notice.as_ref().map(|n| n.0.clone());
            (prompt_id.pr, prompt_id.thread) = (inbox.pr, inbox.thread);
            prompt_id.relay = relay_fields(relay);
            // An agent's send and a message (--no-wait) steer; the person's waiting send queues.
            let agent = crate::cli::sender::from_an_agent(prompt_id.from_agent.is_some());
            // An agent's send, or one with --class, goes to this daemon's outbox and returns
            // once it is on disk there; the daemon delivers it however slow the peer or loaded
            // the machine (`send_queues`).
            // `--gather` (`hub/cold_wake.rs`): a named sender's message that can wait for the
            // receiver's batch, refused here as the daemon would refuse it.
            if gather {
                let fire =
                    notice.as_ref().and_then(|n| n.0.get("severity")).and_then(Value::as_str)
                        == Some("fire");
                if let Some(refused) =
                    crate::hub::cold_wake::gather_refusal(agent, relay_class, fire, false)
                {
                    return Err(errors::AppError::usage(refused.message).into());
                }
                prompt_id.gather = true;
            }
            let no_wait = send_queues(SendWait {
                no_wait: no_wait || gather,
                wait: wait || quiet || timeout.is_some(),
                classed,
                agent: agent || crate::cli::sender::in_an_agent_harness(),
            });
            // The sender this send goes out as: printed, so an agent knows who the receiver
            // will answer (a subagent sent as its lead's chat before the hook marked it).
            let harness_agent = agent || crate::cli::sender::in_an_agent_harness();
            if harness_agent {
                prompt_id.subagent =
                    crate::cli::sender::subagent_of_this_process().map(|s| s.to_value());
            }
            let announce = harness_agent && !json_out;
            // An agent that waits for the reply asks a question, which wakes an idle receiver
            // (`prompt_class.rs`); a class it names stays. A message that would still not wake
            // the receiver is refused at once instead of waiting for a turn that never comes.
            if harness_agent && !no_wait && tag.is_none() {
                prompt_id.class.get_or_insert_with(|| "question".to_owned());
                prompt_id.wake_or_fail = true;
            }
            let steer = send_steers(steer, no_steer, no_wait, agent);
            if let Some(tag) = tag {
                if !attach.is_empty() {
                    return Err(errors::AppError::usage(
                        "send --tag carries text only, not --attach",
                    )
                    .into());
                }
                // No SESSION with --tag: clap read the prompt's first word as one.
                let words: Vec<String> = session.into_iter().chain(prompt).collect();
                let text = arg_or_stdin(&words)?;
                let text = crate::cli::send_notice::text(notice.as_ref(), &text);
                let steer = send_steers(false, no_steer, true, agent);
                return super::fanout::send_to_tag(
                    &tag, &text, &prompt_id, steer, dry_run, json_out,
                )
                .await;
            }
            let session = session.ok_or_else(|| anyhow!("a session is required"))?;
            let text = arg_or_stdin(&prompt)?;
            let text = crate::cli::send_notice::text(notice.as_ref(), &text);
            // A team address (`@member/agent`, `@team/role`); a bare `@` is the caller's own
            // session (`orchestrate::expand_session_key`), never the team path.
            if session.strip_prefix('@').is_some_and(|rest| !rest.is_empty()) {
                if !attach.is_empty() || superseding || classed {
                    return Err(anyhow!(
                        "team messages currently carry text only and do not support --supersede or --class"
                    ));
                }
                let client = connect(true).await?;
                let receipt = client
                    .request(
                        method::MUX_TEAM_SEND,
                        json!({"to": session, "body": text, "idempotencyKey": prompt_id.id}),
                    )
                    .await?;
                if json_out {
                    print_json(&receipt);
                } else {
                    println!("{}", team_receipt_line(&receipt));
                }
                return Ok(());
            }
            // A target nobody here resolves goes to the configured relay, if any (`send_relay.rs`).
            let relay = crate::cli::send_relay::configured();
            let relaying = relay.is_some();
            let relay_from = crate::cli::send_relay::sender(prompt_id.from_agent.as_deref(), |k| {
                std::env::var(k).ok()
            });
            // The Claude Code subagent this shell runs for (the Bash hook's mark), a label only.
            let relay_sub = crate::cli::sender::subagent_of_this_process().map(|s| s.to_value());
            let relay_from = crate::cli::send_relay::RelayMetadata::new(
                relay_from,
                relay_sub.as_ref(),
                relay_class,
            );
            let (relay_session, relay_text, attaching) =
                (session.clone(), text.clone(), !attach.is_empty());
            // A send that waits, to a name nobody here resolves, goes to this daemon's outbox once
            // more when config.json names a mesh hub: the hub delivers it (`server/mesh_send.rs`).
            let (mesh_prompt, mesh_steer) = (prompt_id.clone(), steer);
            // The fan-out note runs beside the send and is never waited on (`send_fanout.rs`).
            let fanout = Arc::new(std::sync::Mutex::new(None));
            let fanout_slot = fanout.clone();
            // Set when the name resolved to a chat only the mesh hub reaches: the send goes
            // through the hub even when a send relay is configured, as `last`, `info` and
            // `look` reach it, never to the relay as mail for a name nothing resolves.
            let hub_reached = Arc::new(std::sync::atomic::AtomicBool::new(false));
            let hub_reached_slot = hub_reached.clone();
            let sent = async move {
                let client = before_deadline(deadline, &session, connect(true)).await?;
                let note = note_fanout(&client, &session, &text, prompt_id.from_agent.as_deref());
                *fanout_slot.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
                    Some(note);
                if harness_agent {
                    let named = prompt_id.from_agent.as_deref();
                    let sender = crate::cli::sender::sending_as_on(&client, named).await;
                    // A Codex subagent is told by its thread, which only the daemon can compare
                    // with the session's own (`cli/sender.rs` `codex_thread_in`).
                    if let Some(sub) = &sender.subagent {
                        prompt_id.subagent = Some(sub.to_value());
                    }
                    if announce && let Some(shown) = sender.shown {
                        eprintln!("sending as {shown}");
                    }
                }
                if let Some(want) = &auto_register {
                    crate::cli::reply_address::start(&client, want, deadline).await;
                }
                // Any size and number: inline when they fit one message with the text, else uploaded
                // to the chat first and named by reference (`attach.rs`).
                if !attach.is_empty() {
                    prompt_id.attachments = before_deadline(deadline, &session, crate::attach::blocks_for(&client, &session, &text, &attach, &|line| {
                        eprintln!("{line}");
                    }))
                    .await
                        .map_err(|e| crate::cli::send_relay::attach_error(e, relaying, &session))?;
                }
                // A sub-session's send to its parent steers like any agent's, as its send_message
                // does (`hub/subsession_send.rs`): a busy parent reads it at its next tool step.
                // Leo, 2026-10-29, of a lane's report left behind its coordinator's 15-minute
                // turn: "the drain guy came back but it's still not doing the right thing".
                if no_wait {
                    let _ = tokio::time::timeout(PRE_QUEUE_WAIT, announce_machine_wake(&client, &session)).await;
                    return super::send_async::queue(
                        &client,
                        &session,
                        &text,
                        steer,
                        &prompt_id,
                        superseding,
                        json_out,
                        deadline,
                    )
                    .await;
                }
                let id = before_deadline(deadline, &session, resolve_id(&client, &session)).await?;
                let on_permission = OnPermission::parse(&on_permission)?;
                // Never refuse: report what the prompt queues behind.
                // Read from a peer chat's mirrored row while its link's rows are current (`ROW_WILL_DO`).
                let info = before_deadline(deadline, &id, client.request(method::MUX_INFO, json!({"sessionId": id, "row": true}))).await?;
                // A session only the mesh hub reaches answers its info through the hub
                // (`server/mesh_read.rs`), with no turn to follow here: the send goes through
                // the hub as one to a name nobody here runs (below).
                if read_through_hub(&info) {
                    hub_reached_slot.store(true, std::sync::atomic::Ordering::SeqCst);
                    return Err(errors::AppError::no_session(&session).into());
                }
                announce_machine_wake_value(&info);
                let running = info.get("status").and_then(Value::as_str) == Some("running")
                    || info.get("turn").map(|t| !t.is_null()).unwrap_or(false);
                let pending = info.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0);
                let queued = info.get("queued").and_then(Value::as_u64).unwrap_or(0);
                let behind =
                    json!({"permissions": pending, "turns": if running { 1 + queued } else { queued }});
                // As the hub decides: a running turn of an agent that steers, pending permission or not.
                let steers_now = steer && running && steering(&info);
                if (running || pending > 0) && !steers_now {
                    let mut parts = Vec::new();
                    if pending > 0 {
                        parts.push(format!(
                            "{pending} pending permission{}",
                            if pending == 1 { "" } else { "s" }
                        ));
                    }
                    if running {
                        parts.push(format!(
                            "{} running turn{}",
                            1 + queued,
                            if queued == 0 { "" } else { "s" }
                        ));
                    }
                    eprintln!("queued behind {}", parts.join(" and "));
                }
                // Before its first turn: an allow it asks for is the app's alone.
                if !(quiet || json_out)
                    && on_permission == OnPermission::Wait
                    && info.get("turnCount").and_then(Value::as_u64) == Some(0)
                    && let Some(note) = crate::question_answer::app_allow_note(&info, &session)
                {
                    eprintln!("{note}");
                }
                let opts = CollectOpts { timeout, deadline, on_permission, stall_secs: stall, retries: 0, steer };
                if quiet || json_out {
                    let r = collect_reply(client, &id, &text, opts, &prompt_id).await?;
                    if json_out {
                        print_json(
                            &json!({"sessionId": id, "reply": r.reply, "stopReason": r.stop_reason, "queuedBehind": behind, "permissions": r.permissions_asked, "permissionsDenied": r.permissions_denied}),
                        );
                    } else {
                        println!("{}", r.reply);
                    }
                    return Ok(());
                }
                stream_prompt(
                    client,
                    &id,
                    &text,
                    steer,
                    quiet,
                    json_out,
                    opts,
                    suppress_reads,
                    &prompt_id,
                )
                .await
            }
            .await;
            let note = fanout.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take();
            if let Some(line) = note.and_then(fanout_warning_if_known) {
                eprintln!("{line}");
            }
            let through_hub = hub_reached.load(std::sync::atomic::Ordering::SeqCst);
            match (sent, relay) {
                (Err(e), Some(relay))
                    if crate::cli::send_relay::no_such_session(&e)
                        && !hub_send_first(through_hub, no_wait, attaching) =>
                {
                    crate::cli::send_relay::send_with_deadline(
                        &relay,
                        &relay_session,
                        &relay_text,
                        &relay_from,
                        attaching,
                        json_out,
                        deadline,
                    )
                }
                (Err(e), relay)
                    if !no_wait
                        && !attaching
                        && crate::cli::send_relay::no_such_session(&e)
                        && (relay.is_none() || hub_send_first(through_hub, no_wait, attaching))
                        && crate::mesh_http::configured() =>
                {
                    let client = before_deadline(deadline, &relay_session, connect(true)).await?;
                    super::send_async::queue(
                        &client,
                        &relay_session,
                        &relay_text,
                        mesh_steer,
                        &mesh_prompt,
                        superseding,
                        json_out,
                        deadline,
                    )
                    .await
                }
                // The target's machine is down: the message goes to this daemon's outbox, which
                // tries it again and, for an `ssh://` machine, carries it over ssh
                // (`server/ssh_carry.rs`). Said, so the sender knows no reply is streamed.
                (Err(e), _)
                    if !no_wait
                        && !attaching
                        && crate::cli::errors::classify(&e).detail == "peer_unreachable" =>
                {
                    eprintln!(
                        "acpmux: {relay_session}'s machine is unreachable; queued here instead of waiting for the reply (an ssh machine gets it over ssh)"
                    );
                    let client = before_deadline(deadline, &relay_session, connect(true)).await?;
                    super::send_async::queue(
                        &client,
                        &relay_session,
                        &relay_text,
                        mesh_steer,
                        &mesh_prompt,
                        superseding,
                        json_out,
                        deadline,
                    )
                    .await
                }
                (sent, _) => sent,
            }
        }
        Command::Inbox(args) => {
            let client = connect(true).await?;
            let (method, params) = match args.command.unwrap_or(crate::cli::command::InboxCmd::List)
            {
                crate::cli::command::InboxCmd::List => {
                    (method::MUX_TEAM_INBOX, json!({"unreadOnly": false, "before": args.before}))
                }
                crate::cli::command::InboxCmd::Read { id } => {
                    (method::MUX_TEAM_READ, json!({"id": id}))
                }
                crate::cli::command::InboxCmd::Ack { id } => {
                    (method::MUX_TEAM_ACK, json!({"id": id}))
                }
            };
            let value = client.request(method, params).await?;
            if json_out {
                print_json(&value);
            } else if method == method::MUX_TEAM_INBOX {
                let messages = value.get("messages").and_then(Value::as_array);
                if messages.is_none_or(Vec::is_empty) {
                    println!("team inbox is empty");
                } else {
                    for message in messages.into_iter().flatten() {
                        print_team_message(message);
                    }
                }
                if let Some(next) = value.get("next").and_then(Value::as_u64) {
                    let program = crate::cli::entry::program();
                    let verb = if program == "cmux agent" { "team-inbox" } else { "inbox" };
                    println!("More: {program} {verb} --before {next}");
                }
            } else if method == method::MUX_TEAM_READ {
                println!(
                    "{}",
                    value.pointer("/message/body").and_then(Value::as_str).unwrap_or("")
                );
            } else {
                println!("ok");
            }
            Ok(())
        }
        Command::Listen { command } => {
            use crate::cli::command::ListenCmd;
            let client = connect(true).await?;
            let params = match &command {
                ListenCmd::Open { address, ttl } => {
                    json!({"op": "open", "to": address, "ttlSeconds": ttl})
                }
                ListenCmd::Ls => json!({"op": "ls"}),
                ListenCmd::Close { id } => json!({"op": "close", "id": id}),
                ListenCmd::Read { address, before } => {
                    json!({"op": "read", "to": address, "before": before})
                }
            };
            let value = client.request(method::MUX_TEAM_LISTEN, params).await?;
            if json_out {
                print_json(&value);
                return Ok(());
            }
            match command {
                ListenCmd::Open { .. } => print_listen(&value),
                ListenCmd::Ls | ListenCmd::Close { .. } => {
                    let all = ["listening", "listeners"]
                        .into_iter()
                        .filter_map(|key| value.get(key).and_then(Value::as_array))
                        .flatten()
                        .collect::<Vec<_>>();
                    if all.is_empty() {
                        println!("no open listens");
                    }
                    for listen in all {
                        print_listen(listen);
                    }
                }
                ListenCmd::Read { address, .. } => {
                    let messages = value.get("messages").and_then(Value::as_array);
                    if messages.is_none_or(Vec::is_empty) {
                        println!("no messages for {address}");
                    }
                    for message in messages.into_iter().flatten() {
                        print_team_message(message);
                    }
                    if let Some(next) = value.get("next").and_then(Value::as_u64) {
                        println!(
                            "More: {} listen read {address} --before {next}",
                            crate::cli::entry::program()
                        );
                    }
                }
            }
            Ok(())
        }
        Command::Deliver { target, prompt, id, audience } => {
            if !target.starts_with("reports:") {
                return Err(anyhow!("--target must start with reports:"));
            }
            if !matches!(audience.as_str(), "leo" | "coordinator" | "silent") {
                return Err(anyhow!("--audience must be leo, coordinator, or silent"));
            }
            let text = arg_or_stdin(&prompt)?;
            let sender = std::env::var("ACPMUX_SESSION_ID")
                .map_err(|_| anyhow!("acpmux deliver must run from an attached agent session"))?;
            let id = id.unwrap_or_else(|| format!("report-{}", uuid::Uuid::now_v7()));
            let client = connect(true).await?;
            // The daemon only accepts a sender identity that is bound to this
            // connection. `deliver` is a session-local CLI, so attach before
            // the quiet write. Keep the view hidden so attaching does not mark
            // the agent seen or publish a visible status event.
            client
                .request(
                    method::MUX_ATTACH,
                    json!({"sessionId": sender, "limit": 0, "visible": false}),
                )
                .await?;
            let value = client
                .request(
                    method::MUX_MAIL_SEND,
                    json!({
                        "id": id,
                        "sender": sender,
                        "target": target,
                        "body": text,
                        "metadata": {"audience": audience, "kind": "report"},
                    }),
                )
                .await?;
            if json_out {
                print_json(&value);
            } else {
                let message_id =
                    value.pointer("/message/id").and_then(Value::as_str).unwrap_or("?");
                println!("delivered {message_id} to reports basket (woke=false)");
            }
            Ok(())
        }
        Command::Chats(cmd) => crate::cli::chats::run(cmd, json_out).await,
        Command::Board => super::board::run(json_out).await,
        Command::Process(args) => crate::cli::process::run_args(args, json_out).await,
        #[cfg(unix)]
        Command::Gc { apply } => crate::cli::process_census::gc(apply, json_out).await,
        #[cfg(not(unix))]
        Command::Gc { .. } => Err(anyhow::anyhow!("acpmux gc: not supported on this platform")),
        Command::Worktree(cmd) => crate::cli::worktree::run(cmd, json_out),
        Command::Care(cmd) => crate::cli::care::run(cmd, json_out),
        Command::Fetch(args) => crate::cli::fetch::run(args, json_out).await,
        Command::Group(cmd) => crate::cli::group::run(cmd, json_out).await,
        Command::Account(cmd) => crate::cli::account::run(cmd, json_out).await,
        Command::ShareHost(cmd) => crate::share_host::cli::run(cmd, json_out).await,
        Command::Attach { session, plain } => {
            let client = connect(true).await?;
            let id = match &session {
                Some(s) => Some(resolve_id(&client, s).await?),
                None => None,
            };
            if plain {
                let id = id.ok_or_else(|| anyhow!("--plain needs a session"))?;
                return plain_attach(client, &id).await;
            }
            crate::tui_entry::run(client, id).await
        }
        Command::ResumeHere { session, print } => {
            crate::cli::resume_here::run(connect(true).await?, &session, print, json_out).await
        }
        Command::Tail { session, last, follow, since } => {
            crate::cli::session_tail::tail(
                connect(true).await?,
                &session,
                last,
                since,
                follow,
                suppress_reads,
            )
            .await
        }
        Command::Info { session, fields } => {
            let client = connect(true).await?;
            let v = match crate::cli::slow_notice::noted(
                "the session's details",
                session_info(&client, &session, false),
            )
            .await
            {
                Ok(record) => record,
                // A row only the send relay lists: its details are the relay's row, `via: relay`.
                Err(e) => match crate::cli::send_relay::relayed_row(&e) {
                    Some(row) => row.clone(),
                    None => return Err(e),
                },
            };
            if let Some(fields) = fields {
                return super::fanout::print_info_fields(&v, &fields, json_out);
            }
            if json_out {
                print_json(&v);
                return Ok(());
            }
            let g = |k: &str| {
                v.get(k)
                    .map(|x| match x {
                        Value::String(s) => s.clone(),
                        Value::Null => "-".into(),
                        o => o.to_string(),
                    })
                    .unwrap_or_default()
            };
            println!("name:      {}", g("name"));
            println!("id:        {}", g("sessionId"));
            println!("agent:     {}  (agent session {})", g("harness"), g("agentSessionId"));
            println!("cwd:       {}", g("cwd"));
            // Its agent restarts on its profile's new launch when the turn ends.
            let respawn = v
                .get("respawnPending")
                .and_then(Value::as_str)
                .map(|why| format!("  (respawn pending: {why})"))
                .unwrap_or_default();
            println!("status:    {}{respawn}", g("status"));
            // Its CPU class now and the time it spent demoted (`hub/cpu_pressure.rs`).
            if let Some(line) = cpu_class_line(&v) {
                println!("cpu:       {line}");
            }
            if let Some(line) = crate::hub::views::other_build_host_line(&v) {
                println!("{line}");
            }
            println!("mode:      {}", g("currentModeId"));
            println!("model:     {}", g("model"));
            println!("policy:    {}", g("policy"));
            println!(
                "turns:     {}   events: {}   last seq: {}",
                g("turnCount"),
                g("eventCount"),
                g("lastSeq")
            );
            if let Some(line) = super::transfer::move_progress_line(&v) {
                println!("{line}");
            }
            let now_ms = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX));
            if let Some(line) = super::transfer::move_undecided_line(&v, now_ms) {
                println!("{line}");
            }
            if let Some(modes) = v.pointer("/modes/availableModes").and_then(Value::as_array) {
                let names: Vec<String> = modes
                    .iter()
                    .filter_map(|m| m.get("id").and_then(Value::as_str).map(str::to_owned))
                    .collect();
                println!("modes:     {}", names.join(", "));
            }
            if let Some(opts) = v.get("configOptions").and_then(Value::as_array) {
                for o in opts {
                    let id = o.get("id").and_then(Value::as_str).unwrap_or("?");
                    let cur = o.get("currentValue").map(|x| x.to_string()).unwrap_or_default();
                    let choices: Vec<String> = o
                        .get("options")
                        .and_then(Value::as_array)
                        .map(|a| {
                            a.iter()
                                .filter_map(|c| {
                                    c.get("value").and_then(Value::as_str).map(str::to_owned)
                                })
                                .collect()
                        })
                        .unwrap_or_default();
                    println!("config:    {id} = {cur}   [{}]", choices.join(", "));
                }
            }
            if let Some(p) = v.get("pending").and_then(Value::as_array) {
                for perm in p {
                    println!(
                        "PENDING:   {} ({})",
                        perm.pointer("/request/toolCall/title")
                            .and_then(Value::as_str)
                            .unwrap_or("permission"),
                        perm.get("permissionId").and_then(Value::as_str).unwrap_or("")
                    );
                }
            }
            Ok(())
        }
        _ => Err(anyhow!("command routed to the wrong dispatch family")),
    }
}

/// Whether a create whose connection `client` closed may be sent again with its create key
/// (`hub/create_key.rs`): a session on this daemon, which lists that it keeps the key.
fn keyed_resend(host: Option<&str>, client: &Client) -> bool {
    host.is_none() && client.daemon_lists(crate::hub::create_key::FEATURE)
}

/// Whether a named `new` asks the creating daemon to keep a taken name with a `-N` suffix
/// (`ifNameTaken`): a start placed (`--machine auto`) or sent to another machine, unless it
/// is `--reuse`, which finds the running session by that name instead.
fn keeps_name_suffixed(placed: bool, host: Option<&str>, reuse: bool) -> bool {
    !reuse && (placed || host.is_some())
}

/// Whether `new` asks a lane host with no room to start it on a peer
/// (`_meta.acpmux.placeRedirect`, `hub/admission_redirect.rs`): a start here with no
/// machine, folder or worktree named, no `--reuse` (which finds the session by name here),
/// no throwaway run, and never one a person types at a terminal.
fn asks_place_redirect(
    host: Option<&str>,
    placed: bool,
    interactive: bool,
    folder_named: bool,
    throwaway: bool,
    reuse: bool,
) -> bool {
    host.is_none() && !placed && !interactive && !folder_named && !throwaway && !reuse
}

/// The peer the daemon placed a create on (`_meta.acpmux.placedOn`): the `peer` its
/// answer routes to. None for an answer of a daemon that placed nothing (any older one).
fn placed_on(created: &Value) -> Option<String> {
    created.pointer("/_meta/acpmux/placedOn")?.as_str()?;
    created.get("peer").and_then(Value::as_str).map(str::to_owned)
}

/// How many times a named `new --reuse` reconnects after the daemon closed its
/// connection during the find-or-create.
const NEW_RECONNECTS: usize = 2;

/// `new`'s find-or-create: the session named `reuse_key` if it runs, else a new
/// one; a create that loses to another launcher of that name finds the winner.
/// Returns the session, the found session (`None` when this call made it), and
/// whether it was found only after a lost create.
async fn find_or_create(
    client: &Arc<Client>,
    deadline: Option<tokio::time::Instant>,
    setup_name: &str,
    reuse_key: Option<&str>,
    p: Value,
    parentless: bool,
) -> Result<(Value, Option<Value>, bool)> {
    if let Some(key) = reuse_key
        && let Some(info) = before_deadline(deadline, key, launch::existing(client, key)).await?
    {
        return Ok((info.clone(), Some(info), false));
    }
    let created = if parentless {
        before_deadline(deadline, setup_name, client.request_parentless(method::SESSION_NEW, p))
            .await
    } else {
        before_deadline(deadline, setup_name, client.request(method::SESSION_NEW, p)).await
    };
    match created {
        Ok(v) => Ok((v, None, false)),
        Err(e) => {
            let found = match reuse_key {
                Some(key) if launch::name_taken(&e) => {
                    before_deadline(deadline, key, launch::existing(client, key)).await?
                }
                _ => None,
            };
            let info = found.ok_or(e)?;
            Ok((info.clone(), Some(info), true))
        }
    }
}

async fn announce_machine_wake(client: &Arc<crate::client::Client>, session: &str) {
    if !machine_wake_enabled() {
        return;
    }
    if let Ok(info) = client.request(method::MUX_INFO, json!({"sessionId": session})).await {
        announce_machine_wake_value(&info);
    }
}

fn announce_machine_wake_value(info: &Value) {
    if machine_wake_enabled() && crate::machine_wake::has_paused_lease(info) {
        eprintln!("Waking machine…");
    }
}

fn machine_wake_enabled() -> bool {
    crate::config::Config::load()
        .ok()
        .and_then(|config| config.machine_wake)
        .is_some_and(|config| config.enabled)
}

async fn dispatch(client: Arc<Client>, args: DispatchArgs, json_out: bool) -> Result<()> {
    let brief = if args.brief.as_os_str() == "-" {
        arg_or_stdin(&[])?
    } else {
        std::fs::read_to_string(&args.brief)?
    };
    let mut obj = serde_json::Map::from_iter([
        ("brief".into(), json!(brief)),
        ("host".into(), json!(args.host)),
    ]);
    for (key, value) in [
        ("title", args.title),
        ("to", args.to),
        ("stopCondition", args.stop_condition),
        ("model", args.model),
        ("preset", args.preset),
        ("policy", args.policy),
    ] {
        if let Some(value) = value {
            obj.insert(key.into(), json!(value));
        }
    }
    if let Some(cwd) = args.cwd {
        obj.insert("cwd".into(), json!(cwd));
    }
    let v = client.request(crate::rpc::method::MUX_DISPATCH, Value::Object(obj)).await?;
    if json_out {
        print_json(&v);
    } else {
        if let Some(warning) = v.get("warning").and_then(Value::as_str) {
            eprintln!("warning: {warning}");
        }
        if let Some(host) = v.get("suggestedHost").and_then(Value::as_str) {
            eprintln!("suggestion: dispatch the next brief to {host}");
        }
        let b = v.get("brief").unwrap_or(&v);
        println!(
            "sent brief {:?} → {} on {}",
            b.get("title").and_then(Value::as_str).unwrap_or("brief"),
            b.get("to").and_then(Value::as_str).unwrap_or("agent"),
            b.get("host").and_then(Value::as_str).unwrap_or("local")
        );
    }
    Ok(())
}

async fn briefs(client: Arc<Client>, cmd: BriefsCmd, json_out: bool) -> Result<()> {
    let v =
        match cmd {
            BriefsCmd::Ls { status, limit } => {
                client
                    .request(crate::rpc::method::MUX_BRIEFS, json!({"status":status,"limit":limit}))
                    .await?
            }
            BriefsCmd::Steer { brief_id, text } => {
                client
                    .request(
                        crate::rpc::method::MUX_STEER,
                        json!({"briefId":brief_id,"text":arg_or_stdin(&text)?}),
                    )
                    .await?
            }
            BriefsCmd::Report { brief_id, summary, status } => client
                .request(
                    crate::rpc::method::MUX_REPORT,
                    json!({"briefId":brief_id,"summary":arg_or_stdin(&summary)?,"status":status}),
                )
                .await?,
        };
    if json_out {
        print_json(&v);
        return Ok(());
    }
    if let Some(rows) = v.get("briefs").and_then(Value::as_array) {
        for b in rows {
            println!(
                "{:<24} {:<9} {}",
                b.get("briefId").and_then(Value::as_str).unwrap_or("?"),
                b.get("status").and_then(Value::as_str).unwrap_or("?"),
                b.get("title").and_then(Value::as_str).unwrap_or("")
            );
        }
        // Peers whose briefs are missing from the list, and why (`server/requests/briefs.rs`).
        for f in v.get("peersFailed").and_then(Value::as_array).into_iter().flatten() {
            eprintln!(
                "left out {}: {}",
                f.get("peer").and_then(Value::as_str).unwrap_or("?"),
                f.get("error").and_then(Value::as_str).unwrap_or("?")
            );
        }
    } else {
        println!(
            "{}",
            v.get("brief")
                .and_then(|b| b.get("status"))
                .and_then(Value::as_str)
                .unwrap_or("updated")
        );
    }
    Ok(())
}

/// The longest a queued send waits on a question to the daemon before it queues the message:
/// whether the target's machine is paused. It may go to
/// a peer that is slow or down; on 2026-11-02 sends from a Mac at load 380 hit `timeout 100`
/// waiting on peers.
const PRE_QUEUE_WAIT: std::time::Duration = std::time::Duration::from_millis(300);

/// How `acpmux send` was asked to wait.
#[derive(Clone, Copy, Debug, Default)]
struct SendWait {
    /// `--no-wait`.
    no_wait: bool,
    /// `--wait`, `--quiet` or `--timeout`: the caller reads the reply.
    wait: bool,
    /// `--class`: a message between agents.
    classed: bool,
    /// An agent sends it (`--from`, an acpmux session, an agent harness's shell).
    agent: bool,
}

/// Whether a send that failed as "no such session" goes through the mesh hub ahead of a
/// configured send relay: only when the name resolved to a chat the hub reaches
/// (`read_through_hub`), so a moved chat's `HOST/NAME` gets the prompt in its own chat, not as
/// relay mail. `--no-wait` and `--attach` sends never reach the hub check.
fn hub_send_first(through_hub: bool, no_wait: bool, attaching: bool) -> bool {
    through_hub && !no_wait && !attaching
}

/// Whether `info` is a session this daemon read through the mesh hub (`server/mesh_read.rs`).
fn read_through_hub(info: &Value) -> bool {
    info.get("via").and_then(Value::as_str) == Some("hub")
}

/// Whether the send goes to this daemon's outbox and returns once the message is on disk there,
/// in milliseconds whatever the load or the peer (`send_async.rs`). An agent's message and a
/// classed one do unless the caller waits for the reply; the person's own send streams the
/// reply as before. Leo, 2026-11-02: "sends shouldn't time out just bc of load".
fn send_queues(w: SendWait) -> bool {
    w.no_wait || (!w.wait && (w.classed || w.agent))
}

/// Whether `acpmux send` steers: `--steer` always, `--no-steer` never, else an agent's send
/// (`agent`: `--from`, `ACPMUX_FROM`, or one in an acpmux session) and a message sent with
/// `--no-wait` do, so inter-session messages land in the running turn instead of waiting
/// minutes for it to end (Leo, 2026-10-25: "I don't know why these things are queued up").
/// The person's send that waits for its reply queues, as Cmd-Return does. A send that waits
/// and steers answers with the reply of the turn it went into (`steer_reply.rs`). A steer never
/// stops a turn: the agent reads it at its next tool boundary, and to an agent that does not
/// steer it queues.
fn send_steers(steer: bool, no_steer: bool, no_wait: bool, agent: bool) -> bool {
    !no_steer && (steer || no_wait || agent)
}

/// The agent of the session `info` describes takes a prompt mid-turn.
fn steering(info: &Value) -> bool {
    info.get("steering").and_then(Value::as_bool) == Some(true)
}

fn new_without_prompt_requires_tty(
    no_prompt: bool,
    detach: bool,
    stdin_terminal: bool,
    stdout_terminal: bool,
) -> bool {
    no_prompt && !detach && (!stdin_terminal || !stdout_terminal)
}

fn new_requires_tty(
    json_out: bool,
    no_prompt: bool,
    detach: bool,
    stdin_terminal: bool,
    stdout_terminal: bool,
) -> bool {
    !json_out && new_without_prompt_requires_tty(no_prompt, detach, stdin_terminal, stdout_terminal)
}

/// What `acpmux pending` prints: each pending permission of a listed session (read with one
/// `_acpmux/info` a session that has one) and the messages a listed session's Claude Code holds.
/// `via` the v2 list it reads every live row, fetched as the list writes it; else the v1 list.
pub(crate) async fn pending_output(
    client: &Arc<Client>,
    via: crate::cli::list_read::Via,
    json_out: bool,
) -> Result<String> {
    let source = via.open(client).await?;
    let sessions = match source {
        Some(mut source) => source.rows(acpmux_client::wire::ListView::Live, &|_| true).await?,
        None => {
            let v = client.whole_list(method::MUX_SESSIONS, json!({})).await?;
            v.get("sessions").and_then(Value::as_array).cloned().unwrap_or_default()
        }
    };
    let mut out = Vec::new();
    // Other sessions' messages a chat's Claude Code holds (`hub/native_messaging.rs`).
    let held = held_messages(&sessions);
    for s in sessions {
        if s.get("pendingPermissions").and_then(Value::as_u64).unwrap_or(0) == 0 {
            continue;
        }
        let id = s.get("sessionId").and_then(Value::as_str).unwrap_or("").to_owned();
        let name = s.get("name").and_then(Value::as_str).unwrap_or("").to_owned();
        let d = client.request(method::MUX_INFO, json!({"sessionId": id})).await?;
        for p in d.get("pending").and_then(Value::as_array).cloned().unwrap_or_default() {
            let req = p.get("request").cloned().unwrap_or(Value::Null);
            let title = req
                .pointer("/toolCall/title")
                .and_then(Value::as_str)
                .unwrap_or("permission")
                .to_owned();
            let kind =
                req.pointer("/toolCall/kind").and_then(Value::as_str).unwrap_or("").to_owned();
            let options: Vec<Value> =
                req.get("options").and_then(Value::as_array).cloned().unwrap_or_default();
            let hint = crate::question_answer::pending_hint(&req, &name);
            let is_question = crate::question_answer::question(&req).is_some();
            // The ask's Needs you link: an agent writes it in a reply instead of restating
            // the ask, and the pane draws it as a chip that opens the list on this ask.
            let needs_you = p
                .get("permissionId")
                .and_then(Value::as_str)
                .map(|pid| format!("cmux://needs-you/{pid}"));
            out.push(json!({"session": name, "sessionId": id, "permissionId": p.get("permissionId"), "title": title, "kind": kind, "options": options, "question": is_question, "answer": hint, "needsYou": needs_you}));
        }
    }
    let mut text = String::new();
    if json_out {
        let v = json!({"pending": out, "heldMessages": held});
        text.push_str(&serde_json::to_string_pretty(&v).unwrap_or_default());
        text.push('\n');
    } else if out.is_empty() && held.is_empty() {
        text.push_str("no pending permissions\n");
    } else {
        for p in &out {
            let g = |k: &str| p.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
            text.push_str(&format!(
                "{:<24} {} [{}]  answer: {}\n",
                g("session"),
                g("title"),
                g("kind"),
                g("answer")
            ));
        }
        for h in &held {
            text.push_str(&held_message_line(h));
            text.push('\n');
        }
    }
    Ok(text)
}

/// The messages each listed session's Claude Code holds (`heldMessages` of its row), as
/// `pending` lists them: each with its session's name and id, and what the person can do.
fn held_messages(sessions: &[Value]) -> Vec<Value> {
    let mut out = Vec::new();
    for s in sessions {
        let name = s.get("name").cloned().unwrap_or(Value::Null);
        let id = s.get("sessionId").cloned().unwrap_or(Value::Null);
        for h in s.get("heldMessages").and_then(Value::as_array).into_iter().flatten() {
            let mut row = h.clone();
            row.set("session", name.clone());
            row.set("sessionId", id.clone());
            row.set("answer", json!(format!(
                "Claude Code holds it for approval (it expires); acpmux cannot release it. Have the sender send it again with {} send",
                crate::cli::entry::program()
            )));
            out.push(row);
        }
    }
    out
}

/// One `pending` line for a held message.
fn held_message_line(h: &Value) -> String {
    let g = |k: &str| h.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
    let from = Some(g("fromName")).filter(|n| !n.is_empty()).unwrap_or_else(|| g("from"));
    let from = if from.is_empty() { "another session".to_owned() } else { from };
    let cause = g("cause");
    let cause = if cause.is_empty() { String::new() } else { format!(" ({cause})") };
    format!(
        "{:<24} message from {from} held by Claude Code{cause}  answer: {}",
        g("session"),
        g("answer")
    )
}

/// Notes this send with the daemon (`send_fanout.rs`) on a task of its own, started before
/// the send's own requests on the same connection and never waited on: the send adds no
/// latency for it (the prompt's sha256 aside, microseconds). Its answer is read when the send is done ([`fanout_warning_if_known`]).
fn note_fanout(
    client: &Arc<crate::client::Client>,
    session: &str,
    text: &str,
    from: Option<&str>,
) -> tokio::task::JoinHandle<Option<String>> {
    let params = json!({
        "hash": crate::send_fanout::prompt_hash(text),
        "session": session,
        "machine": crate::send_fanout::machine_of(session),
        "from": from,
    });
    let client = client.clone();
    FANOUT_NOTES.spawn_named("send fan-out note", async move {
        let reply = client.request(method::MUX_SEND_FANOUT, params).await.ok()?;
        crate::send_fanout::warning(&reply)
    })
}

/// The owner of the send's fan-out notes: the CLI process, which ends them when it exits.
static FANOUT_NOTES: std::sync::LazyLock<cmux_scope::Scope> =
    std::sync::LazyLock::new(|| cmux_scope::Scope::new("acpmux send fan-out notes"));

/// The fan-out warning, if the daemon has already answered the note; else none, and the send
/// does not wait for it (a daemon without the method answers an error: none too).
fn fanout_warning_if_known(note: tokio::task::JoinHandle<Option<String>>) -> Option<String> {
    use futures::FutureExt as _;
    if !note.is_finished() {
        // Dropped, not aborted: the note still reaches the daemon while the process lives.
        return None;
    }
    note.now_or_never()?.ok().flatten()
}

/// Parse the compact durations accepted by `ls --since` (`30m`, `24h`, `7d`, or combinations).
fn team_receipt_line(receipt: &Value) -> String {
    let canonical =
        receipt.pointer("/to/teamAddress").and_then(Value::as_str).unwrap_or("unresolved");
    let decision = receipt.get("startWork").and_then(Value::as_str).unwrap_or("information");
    let state = receipt.get("state").and_then(Value::as_str).unwrap_or("queued");
    let id = receipt.get("messageId").and_then(Value::as_str).unwrap_or("?");
    format!(
        "{state} to {canonical}; startWork={decision} ({} send --status mesh:{id})",
        crate::cli::entry::program()
    )
}

/// The id of a `new`'s first prompt: it names the Claude Code subagent that sends it
/// (`naming_this_caller`), and the sender `--from` names, whose message it then is
/// (`fromAgent`): never the person's words, whatever the connection declared (a guest's `new`,
/// `acpmux_mcp_guest.rs`).
fn first_prompt_id(args: &crate::cli::command::NewArgs) -> PromptId {
    let mut prompt = PromptId::new(args.prompt_id.clone()).naming_this_caller();
    prompt.from_agent =
        args.from.as_deref().map(str::trim).filter(|f| !f.is_empty()).map(str::to_owned);
    // A named first prompt proves its sender as `send --from` does (`sender_token.rs`).
    if prompt.from_agent.is_some() {
        prompt.sender_token = crate::sender_token::of_this_send(None).ok().flatten();
    }
    prompt
}

/// `--relay NAME --relayed-from MACHINE[/SESSION] [--relayed-harness FAMILY]` as the daemon reads
/// them (`_meta.acpmux.fromRelay` and `fromHarness`, `prompt_provenance::relay_sender`).
fn relay_fields(relay: crate::cli::command::SendRelay) -> Option<Value> {
    let (by, from) = (relay.relay?, relay.relayed_from?);
    let (machine, session) = match from.split_once('/') {
        Some((machine, session)) => (machine.to_owned(), Some(session.to_owned())),
        None => (from, None),
    };
    let mut fields = json!({"fromRelay": {"by": by, "machine": machine, "session": session}});
    if let Some(harness) = relay.relayed_harness {
        fields.set("fromHarness", json!(harness));
    }
    Some(fields)
}

<<<<<<< ours
/// One team message as `acpmux inbox` lists it: id, from, to, state and its first line.
fn print_team_message(message: &Value) {
    let id = message.get("messageId").and_then(Value::as_str).unwrap_or("?");
    let from = message
        .pointer("/from/teamAddress")
        .and_then(Value::as_str)
        .or_else(|| message.pointer("/from/user").and_then(Value::as_str))
        .or_else(|| message.pointer("/from/name").and_then(Value::as_str))
        .unwrap_or("teammate");
    let to = message.pointer("/to/teamAddress").and_then(Value::as_str).unwrap_or("?");
    let state = message.get("state").and_then(Value::as_str).unwrap_or("queued");
    let subject = message
        .get("subject")
        .and_then(Value::as_str)
        .or_else(|| message.get("body").and_then(Value::as_str))
        .unwrap_or("");
    println!("{id}\t{from}\t{to}\t{state}\t{}", subject.lines().next().unwrap_or(""));
}
=======
/// One team message as `acpmux inbox` lists it: id, from, to, state and its first line.
fn print_team_message(message: &Value) {
    let id = message.get("messageId").and_then(Value::as_str).unwrap_or("?");
    let from = message
        .pointer("/from/teamAddress")
        .and_then(Value::as_str)
        .or_else(|| message.pointer("/from/user").and_then(Value::as_str))
        .or_else(|| message.pointer("/from/name").and_then(Value::as_str))
        .unwrap_or("teammate");
    let to = message.pointer("/to/teamAddress").and_then(Value::as_str).unwrap_or("?");
    let state = message.get("state").and_then(Value::as_str).unwrap_or("queued");
    let subject = message
        .get("subject")
        .and_then(Value::as_str)
        .or_else(|| message.get("body").and_then(Value::as_str))
        .unwrap_or("");
    println!("{id}\t{from}\t{to}\t{state}\t{}", subject.lines().next().unwrap_or(""));
}

/// One listen as `acpmux listen ls` lists it: id, address, listener and how long it stays open.
fn print_listen(listen: &Value) {
    let field = |key: &str| listen.get(key).and_then(Value::as_str).unwrap_or("?");
    let expires = listen
        .get("expiresAt")
        .and_then(Value::as_u64)
        .map_or_else(|| "?".to_owned(), |at| crate::cli::ls_table::ago(at, crate::store::now_ms()));
    println!("{}\t{}\t{}\t{expires}", field("id"), field("teamAddress"), field("listener"));
}

/// `session info`'s CPU line from its `cpuClass`: the class asked for, the one it runs at now,
/// and the time it spent demoted. None when the chat has no live harness.
pub(crate) fn cpu_class_line(v: &Value) -> Option<String> {
    let c = v.get("cpuClass").filter(|c| c.is_object())?;
    let ms = c.get("demotedMs").and_then(Value::as_u64).unwrap_or(0);
    let spells = c.get("demotions").and_then(Value::as_u64).unwrap_or(0);
    let mut line = format!(
        "{}, now {} (demoted {:.0} s in {spells} spell{})",
        c.get("class").and_then(Value::as_str).unwrap_or("-"),
        c.get("now").and_then(Value::as_str).unwrap_or("-"),
        ms as f64 / 1000.0,
        if spells == 1 { "" } else { "s" },
    );
    if c.get("waitedOn").and_then(Value::as_bool) == Some(true) {
        line.push_str("; the person waits on its turn");
    }
    if c.pointer("/host/yielding").and_then(Value::as_bool) == Some(true) {
        line.push_str("; the host is contended");
    }
    Some(line)
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_named_start_on_another_machine_keeps_its_name_when_taken() {
        // `--machine HOST` and `--machine auto` keep a taken name, suffixed, never the agent's.
        assert!(super::keeps_name_suffixed(false, Some("far-host"), false));
        assert!(super::keeps_name_suffixed(true, None, false));
        assert!(super::keeps_name_suffixed(true, Some("far-host"), false));
        // `--reuse` finds the running session by that name; a start here is refused as before.
        assert!(!super::keeps_name_suffixed(true, Some("far-host"), true));
        assert!(!super::keeps_name_suffixed(false, None, false));
    }

    /// Only an agent's plain start here asks a full lane host to place it on a peer.
    #[test]
    fn only_a_plain_agent_start_here_asks_to_be_placed() {
        use super::asks_place_redirect as asks;
        assert!(asks(None, false, false, false, false, false));
        assert!(!asks(Some("far"), false, false, false, false, false), "a machine named");
        assert!(!asks(None, true, false, false, false, false), "already placed (--machine auto)");
        assert!(!asks(None, false, true, false, false, false), "a person at a terminal");
        assert!(!asks(None, false, false, true, false, false), "a folder or worktree named");
        assert!(!asks(None, false, false, false, true, false), "an ephemeral run or probe");
        assert!(!asks(None, false, false, false, false, true), "--reuse finds it here");
    }

    /// An old daemon's answer (no `placedOn`) runs here; a new one's runs on its `peer`.
    #[test]
    fn an_answer_runs_where_it_says_and_an_old_one_here() {
        use serde_json::json;
        let old = json!({"sessionId": "s1", "_meta": {"acpmux": {"admission": {
            "warning": "at its cap", "suggestedHost": "far"}}}});
        assert_eq!(super::placed_on(&old), None);
        let peer = json!({"sessionId": "s1", "peer": "far"});
        assert_eq!(super::placed_on(&peer), None, "a --host start says so itself");
        let placed = json!({"sessionId": "s1", "peer": "far", "_meta": {"acpmux": {
            "placedOn": "far", "placement": {"version": 1, "reason": "over-cap"}}}});
        assert_eq!(super::placed_on(&placed).as_deref(), Some("far"));
        assert_eq!(crate::cli::resolve::routed_id(&placed).unwrap(), "far/s1");
    }

    #[test]
    fn relay_flags_are_the_relay_record_the_daemon_reads() {
        use crate::cli::command::{Cli, Command};
        use clap::Parser;
        let args = [
            "acpmux",
            "send",
            "--relay",
            "lane-gh",
            "--relayed-from",
            "vm-1/lane",
            "--relayed-harness",
            "codex",
            "coord",
            "-",
        ];
        let Ok(Cli { command: Some(Command::Send { relay, .. }), .. }) = Cli::try_parse_from(args)
        else {
            panic!("did not parse")
        };
        let fields = super::relay_fields(relay).unwrap();
        assert_eq!(
            fields,
            json!({"fromRelay": {"by": "lane-gh", "machine": "vm-1", "session": "lane"}, "fromHarness": "codex"})
        );
        // A relay names where the message came from, or it is no relay.
        assert!(
            Cli::try_parse_from(["acpmux", "send", "--relay", "lane-gh", "coord", "-"]).is_err()
        );
    }

    #[test]
    fn team_receipt_shows_the_hubs_canonical_resolution() {
        let receipt = serde_json::json!({"to":{"teamAddress":"@user_42/coordinator"},"startWork":"information","state":"queued","messageId":"message-1"});
        let line = super::team_receipt_line(&receipt);
        assert!(line.contains("@user_42/coordinator"));
        assert!(line.contains("startWork=information"));
    }
    use super::{new_requires_tty, new_without_prompt_requires_tty, send_steers};
    use serde_json::json;

    /// The send never waits on its fan-out note: an unanswered note yields nothing at once, an
    /// answered one its warning.
    #[tokio::test]
    async fn a_fanout_note_is_read_only_if_already_answered() {
        let (tx, rx) = tokio::sync::oneshot::channel::<()>();
        let pending = super::FANOUT_NOTES.spawn(async move {
            let _ = rx.await;
            Some("late".to_owned())
        });
        let started = std::time::Instant::now();
        assert_eq!(super::fanout_warning_if_known(pending), None);
        assert!(started.elapsed() < std::time::Duration::from_millis(50));
        drop(tx);
        let done = super::FANOUT_NOTES.spawn(async { Some("warned".to_owned()) });
        while !done.is_finished() {
            tokio::task::yield_now().await;
        }
        assert_eq!(super::fanout_warning_if_known(done).as_deref(), Some("warned"));
    }

    #[test]
    fn an_agents_or_classed_send_is_queued_unless_it_waits_for_the_reply() {
        use super::{SendWait, send_queues};
        let w =
            |no_wait, wait, classed, agent| send_queues(SendWait { no_wait, wait, classed, agent });
        assert!(!w(false, false, false, false), "the person's plain send streams the reply");
        assert!(w(true, false, false, false), "--no-wait queues");
        assert!(w(false, false, true, false), "--class queues");
        assert!(w(false, false, false, true), "an agent's send queues");
        assert!(!w(false, true, true, true), "--wait (or --quiet, --timeout) waits");
        assert!(w(true, true, false, false), "--no-wait wins where clap lets both through");
    }

    #[test]
    fn send_steers_messages_by_default_and_queues_the_persons_waiting_sends() {
        assert!(send_steers(false, false, true, false), "--no-wait steers by default");
        assert!(!send_steers(false, true, true, false), "--no-steer opts out");
        assert!(!send_steers(false, false, false, false), "the person's send that waits queues");
        assert!(send_steers(true, false, false, false), "--steer steers a waiting send");
    }

    /// Leo, 2026-10-25: "I don't know why these things are queued up." An agent's send steers
    /// whether or not it waits for the reply; `--no-steer` still queues it.
    #[test]
    fn an_agents_send_steers_by_default_even_when_it_waits() {
        assert!(send_steers(false, false, false, true), "an agent's waiting send steers");
        assert!(send_steers(false, false, true, true), "and so does its --no-wait send");
        assert!(!send_steers(false, true, false, true), "--no-steer opts out");
        assert!(!send_steers(false, true, true, true), "--no-steer opts out with --no-wait too");
    }
>>>>>>> theirs

/// One listen as `acpmux listen ls` lists it: id, address, listener and how long it stays open.
fn print_listen(listen: &Value) {
    let field = |key: &str| listen.get(key).and_then(Value::as_str).unwrap_or("?");
    let expires = listen
        .get("expiresAt")
        .and_then(Value::as_u64)
        .map_or_else(|| "?".to_owned(), |at| crate::cli::ls_table::ago(at, crate::store::now_ms()));
    println!("{}\t{}\t{}\t{expires}", field("id"), field("teamAddress"), field("listener"));
}

<<<<<<< ours
/// `session info`'s CPU line from its `cpuClass`: the class asked for, the one it runs at now,
/// and the time it spent demoted. None when the chat has no live harness.
pub(crate) fn cpu_class_line(v: &Value) -> Option<String> {
    let c = v.get("cpuClass").filter(|c| c.is_object())?;
    let ms = c.get("demotedMs").and_then(Value::as_u64).unwrap_or(0);
    let spells = c.get("demotions").and_then(Value::as_u64).unwrap_or(0);
    let mut line = format!(
        "{}, now {} (demoted {:.0} s in {spells} spell{})",
        c.get("class").and_then(Value::as_str).unwrap_or("-"),
        c.get("now").and_then(Value::as_str).unwrap_or("-"),
        ms as f64 / 1000.0,
        if spells == 1 { "" } else { "s" },
    );
    if c.get("waitedOn").and_then(Value::as_bool) == Some(true) {
        line.push_str("; the person waits on its turn");
=======
    /// A waiting send to a chat the hub reaches goes through the hub even where a send relay is
    /// configured (a lane VM's lane-gh): the prompt runs in that chat, as `last` reads it, not
    /// as relay mail for a name nothing resolves (session-move-gcp, 2026-11-26).
    #[test]
    fn a_hub_reached_send_goes_through_the_hub_ahead_of_the_send_relay() {
        use super::hub_send_first as first;
        assert!(first(true, false, false));
        assert!(!first(false, false, false), "a name nothing resolves keeps the relay");
        assert!(!first(true, true, false), "--no-wait queues before the hub check");
        assert!(!first(true, false, true), "--attach goes to the relay as before");
>>>>>>> theirs
    }
    if c.pointer("/host/yielding").and_then(Value::as_bool) == Some(true) {
        line.push_str("; the host is contended");
    }
    Some(line)
}

#[cfg(test)]
#[path = "standard_tests.rs"]
mod tests;
