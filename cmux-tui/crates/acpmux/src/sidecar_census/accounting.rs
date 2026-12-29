//! Match descendants to this harness and its configured sidecars.

use super::*;

// npm's `npx`, as npm renames it (`npm_title.rs`).
#[path = "npm_title.rs"]
mod npm_title;
#[path = "tool_pack.rs"]
mod tool_pack;
pub(super) use tool_pack::display_comm;

/// Whether `who` is server `s` (`runs`), or an `npx` server npm renamed (`npm_title.rs`).
fn is_server(who: &crate::agent_host::tree::Identity, s: &Sidecar) -> bool {
    runs(who, s) || npm_title::retitled(who, s)
}

pub(super) fn unaccounted<'a>(
    found: &'a [crate::agent_host::tree::Under],
    leader: u32,
    sidecars: &[Sidecar],
    path: Option<&str>,
    identity_of: impl Fn(u32) -> Option<crate::agent_host::tree::Identity>,
    idle: bool,
) -> Vec<&'a crate::agent_host::tree::Under> {
    use crate::agent_host::tree::Identity;
    let leader_identity = identity_of(leader);
    let launched = leader_identity.as_ref().and_then(|who| launcher(who, path));
    let wrapped = match &launched {
        None => leader_identity.as_ref().and_then(|who| wrapper(who, path)),
        Some(_) => None,
    };
    let passed_on = leader_identity.as_ref().map(leader_args).unwrap_or_default();
    // The servers grow by those the wrapper gave its agent (below).
    let mut sidecars: Vec<Sidecar> = sidecars.to_vec();
    // The leader's sandboxes (`sandbox`) and, inside them, the launchers they run with the
    // leader's args (each with the `PATH` of its box): both are the harness.
    let mut boxes: Vec<(u32, Sandbox)> = Vec::new();
    let mut boxed_launchers: Vec<(u32, Identity, Option<String>)> = Vec::new();
    let mut harness: Vec<u32> = vec![leader];
    let mut harness_programs: Vec<String> = Vec::new();
    // A leader that is itself a native program in an npm install (the Codex launcher replaced by
    // `.../vendor/<triple>/bin/codex`) has its helpers beside it too (`codex-code-mode-host`),
    // as a relayed one does (`native_leader`).
    if launched.is_none()
        && wrapped.is_none()
        && let Some(program) = leader_identity.as_ref().and_then(native_leader)
    {
        harness_programs.push(program);
    }
    let mut parts: Vec<u32> = Vec::new();
    // Relays to a helper (`helper_relay`): the relay, the helper it runs and the args it passes.
    let mut helper_relays: Vec<(u32, String, Vec<String>)> = Vec::new();
    let mut allowed: Vec<u32> = Vec::new();
    // Each child's identity is read once, however many passes look at it.
    let mut identities: std::collections::HashMap<u32, Option<Identity>> =
        std::collections::HashMap::new();
    // A native wrapper whose agent does not carry its args unchanged (`relays_for` fails: a
    // wrapper whose `claude2 -p ...` runs `claude` with args of its own): the wrapper's only child, the agent it
    // names by its executable, whose own children are all the harness's servers, is the
    // harness. One wrapper level: what runs under that agent is judged as the harness's children.
    if let Some(w) = &wrapped
        && let [only] = found.iter().filter(|p| p.ppid == leader).collect::<Vec<_>>().as_slice()
    {
        let agent = identities
            .entry(only.pid)
            .or_insert_with(|| identity_of(only.pid))
            .as_ref()
            .is_some_and(|who| names_agent(who, w, path) && !names_other_session(who, w));
        let server = |pid: u32| {
            let who = identities.entry(pid).or_insert_with(|| identity_of(pid));
            who.as_ref().is_some_and(|who| sidecars.iter().any(|s| is_server(who, s)))
        };
        let below: Vec<u32> = found.iter().filter(|p| p.ppid == only.pid).map(|p| p.pid).collect();
        if agent && !below.is_empty() && below.into_iter().all(server) {
            harness.push(only.pid);
        }
    }
    let mut grew = true;
    while grew {
        grew = false;
        for p in found {
            if harness.contains(&p.pid) || parts.contains(&p.pid) || allowed.contains(&p.pid) {
                continue;
            }
            if idle && allowed.contains(&p.ppid) {
                allowed.push(p.pid);
                grew = true;
                continue;
            }
            // A relay's child running exactly the helper and args it relays to is that helper.
            if let Some((_, helper, args)) = helper_relays.iter().find(|(pid, ..)| *pid == p.ppid) {
                let who = identities.entry(p.pid).or_insert_with(|| identity_of(p.pid));
                if who.as_ref().is_some_and(|who| {
                    who.argv
                        .split_first()
                        .is_some_and(|(w, rest)| w == helper && rest == args.as_slice())
                        && runs_file(who, helper)
                }) {
                    parts.push(p.pid);
                    grew = true;
                }
                continue;
            }
            // The harness starts its servers, its relayed program and its helpers itself: only
            // its own children can be one.
            if !harness.contains(&p.ppid) {
                continue;
            }
            let Some(who) = &*identities.entry(p.pid).or_insert_with(|| identity_of(p.pid)) else {
                continue;
            };
            let in_box = boxes.iter().find(|(pid, _)| *pid == p.ppid).map(|(_, b)| b);
            let boxed_launcher = boxed_launchers
                .iter()
                .find(|(pid, ..)| *pid == p.ppid)
                .and_then(|(_, l, box_path)| launcher(l, box_path.as_deref()));
            if sidecars.iter().any(|s| is_server(who, s)) {
                allowed.push(p.pid);
            } else if (p.ppid == leader || in_box.is_some())
                && let Some(b) = sandbox(who, in_box.map_or(path, |b| b.path.as_deref()), passed_on)
            {
                // A sandbox the leader runs its agent in (the review box's `bwrap`, and bwrap's
                // own pid-namespace child), not one its agent runs a command in.
                harness.push(p.pid);
                boxes.push((p.pid, b));
            } else if boxes.iter().any(|(_, b)| runs_command(who, b)) {
                // The box's command itself, or a fork of it that kept its argv.
                harness.push(p.pid);
            } else if let Some(b) = in_box
                && launcher(who, b.path.as_deref()).is_some_and(|l| l.args == passed_on)
            {
                // What the box's command became (`exec node .../codex.js ARGS`): a launcher with
                // the leader's own args, whose relayed program is the agent (`relays`).
                harness.push(p.pid);
                boxed_launchers.push((p.pid, who.clone(), b.path.clone()));
            } else if launched.as_ref().is_some_and(|l| relays(who, l))
                || boxed_launcher.as_ref().is_some_and(|l| relays(who, l))
            {
                harness.push(p.pid);
                harness_programs.extend(who.argv.first().cloned());
            } else if p.ppid == leader
                && let Some(leader_who) = &leader_identity
                && tool_pack::relays(who, leader_who, path, runs_file, first_on_path)
            {
                // `cmux` invoked via a `bin/<tool>` link (`tool_packs::run_as`): its downloaded
                // tool-pack child is the harness itself.
                harness.push(p.pid);
            } else if p.ppid == leader
                && let (Some(l), Some(leader_who)) = (&launched, &leader_identity)
                && relaunches(who, leader_who, l)
            {
                // The launcher again with interpreter options (gemini-cli's relaunch): the agent.
                harness.push(p.pid);
            } else if let Some(w) =
                wrapped.as_ref().filter(|w| p.ppid == leader && relays_for(who, w, path))
            {
                // Only the wrapper's own child is its agent. A renamed agent (`cmux-codex` for
                // `sr codex`) has helpers beside it named after the agent the wrapper named
                // (`codex-code-mode-host`). An agent under its own name (`sr2 claude` runs
                // `/opt/homebrew/bin/claude`) gets none: its folder is often a shared `bin`,
                // where `claude-*` is any program.
                harness.push(p.pid);
                // The servers of each `--mcp-config` the wrapper put in its agent's argv, as the
                // kernel has it, count as the leader's do (`with_leader_configs`): a wrapper gives its
                // `claude` a per-chat tool server so, which read as work left running.
                let folder = who.cwd.clone().unwrap_or_default();
                let given = mcp_configs(who.argv.get(1..).unwrap_or_default(), who.cwd.as_deref());
                for s in resolved(given, path.unwrap_or_default(), &folder) {
                    if !sidecars.contains(&s) {
                        sidecars.push(s);
                    }
                }
                let program = who.argv.first().map(Path::new);
                if program.and_then(Path::file_name).is_some_and(|f| f != w.name && f != w.agent)
                    && let Some(program) = program
                {
                    let named = program.with_file_name(w.agent);
                    harness_programs.push(named.to_string_lossy().into_owned());
                }
            } else if idle && is_tool_shell(who) {
                // A leftover Bash-tool shell of the harness: ends with it, with what runs under it.
                allowed.push(p.pid);
            } else if part_of(who, &harness_programs) {
                parts.push(p.pid);
            } else if let Some((helper, args)) = helper_relay(who, &harness_programs) {
                parts.push(p.pid);
                helper_relays.push((p.pid, helper, args));
            } else {
                continue;
            }
            grew = true;
        }
    }
    let known = |pid: &u32| harness.contains(pid) || parts.contains(pid) || allowed.contains(pid);
    found.iter().filter(|p| !known(&p.pid)).collect()
}
