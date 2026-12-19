//! Process checks performed by the agent host for active and idle turns.

use super::*;

/// The idle pass's census for an agent host whose daemon is gone (`agent_host/host/orphan.rs`,
/// `agent_host::OrphanExit`): true when nothing but `pid`, the harness, and its MCP servers runs
/// under it. Its servers are `exit`'s, read before it started, and the ACP `given` ones its
/// sessions opened with. A census that fails or is not whole says false.
pub(crate) async fn host_census(
    pid: u32,
    exit: crate::agent_host::OrphanExit,
    given: Option<Value>,
) -> bool {
    let crate::agent_host::OrphanExit { mut servers, path, cwd, .. } = exit;
    // Off the host's one runtime thread, within the budget: resolving a server's name stats
    // each `PATH` folder, which a slow mount can hold.
    let found = tokio::task::spawn_blocking(move || {
        servers.extend(resolved(from_json(given.as_ref()), &path, &cwd));
        let found = crate::agent_host::tree::under(pid)?;
        let census =
            classify(&found, pid, &servers, Some(&path), crate::agent_host::tree::identity);
        Some(matches!(census, Census::Clear))
    });
    matches!(tokio::time::timeout(under_load(CENSUS_BUDGET), found).await, Ok(Ok(Some(true))))
}

/// A live turn cannot use the idle pass's exemption for finished
/// Bash wrappers or descendants of a known server. A shell under a
/// server can itself be work that the harness has yet to announce.
pub(crate) async fn clear_for_interrupt(
    pid: u32,
    spec: &crate::agent_host::SpawnSpec,
    given: Option<Value>,
    budget: std::time::Duration,
) -> bool {
    let (mut servers, path, cwd) = match &spec.orphan_exit {
        Some(exit) => (exit.servers.clone(), exit.path.clone(), exit.cwd.clone()),
        None => {
            // Hibernation is optional. Session-supplied servers still
            // resolve against the harness's own launch, never our PATH.
            let path = spec
                .env
                .iter()
                .rev()
                .find(|(k, _)| k == "PATH")
                .map(|(_, v)| v.clone())
                .unwrap_or_default();
            (spec.interrupt_servers.clone(), path, spec.cwd.clone())
        }
    };
    let read = tokio::task::spawn_blocking(move || {
        use crate::agent_host::tree;
        servers.extend(resolved(from_json(given.as_ref()), &path, &cwd));
        let path = Some(path.as_str());
        if let Some(leader) = tree::identity(pid) {
            servers = with_leader_configs(servers, &leader, path);
        }
        let clear = |found: &[tree::Under]| {
            unaccounted(found, pid, &servers, path, tree::identity, false).is_empty()
        };
        #[cfg(target_os = "macos")]
        return super::interrupt_tree::check(pid, clear);
        #[cfg(not(target_os = "macos"))]
        stable_census(|| tree::under(pid), clear)
    });
    matches!(tokio::time::timeout(budget.min(CENSUS_BUDGET), read).await, Ok(Ok(Some(true))))
}

#[cfg(not(target_os = "macos"))]
fn stable_census(
    mut read: impl FnMut() -> Option<Vec<crate::agent_host::tree::Under>>,
    clear: impl FnOnce(&[crate::agent_host::tree::Under]) -> bool,
) -> Option<bool> {
    let members = read()?;
    // Reading identities and MCP configurations takes time. A server
    // may have started an unannounced child in the meantime. A failed
    // second read, or any change in pid, parent or command, vetoes it.
    Some(clear(&members) && members == read()?)
}

#[cfg(all(test, acpmux_tests_rest, not(target_os = "macos")))]
#[test]
fn a_text_interrupt_rechecks_for_a_new_job_under_the_server() {
    use crate::agent_host::tree::Under;
    let working = std::cell::Cell::new(false);
    let read = || {
        let mut found = vec![Under { pid: 2, ppid: 1, args: "server".into() }];
        if working.get() {
            found.push(Under { pid: 3, ppid: 2, args: "new job".into() });
        }
        Some(found)
    };
    assert_eq!(stable_census(read, |_| true), Some(true));
    let clear = stable_census(read, |found| {
        working.set(true);
        found.len() == 1
    });
    assert_eq!(clear, Some(false));
    let mut once = std::iter::once(Vec::new());
    assert_eq!(stable_census(|| once.next(), |_| true), None);
}
