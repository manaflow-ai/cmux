//! Part of `Hub`; see `hub/mod.rs`. The idle pass's census of what runs under an idle harness:
//! what it judges by (the MCP servers, `LaunchServers`, `StoredLaunch`) is in `sidecar_census.rs`.

#![cfg_attr(not(unix), allow(dead_code))]

use super::*;
pub(crate) use crate::sidecar_census::Census;
pub(crate) use crate::sidecar_census::LaunchServers;
use crate::sidecar_census::{CENSUS_BUDGET, Servers, from_json, launch_only, resolved};
pub use crate::sidecar_census::{Sidecar, StoredLaunch};
#[cfg(unix)]
use crate::sidecar_census::{classify, unknowns, with_leader_configs};

/// A refusal is logged at most this often per session.
const REFUSAL_LOG_EVERY: std::time::Duration = std::time::Duration::from_secs(600);

/// How long an answer that came after its pass's budget stays usable. Past it a process may have
/// started under the harness since, so the pass reads again.
const LATE_FRESH: std::time::Duration = std::time::Duration::from_secs(90);

type Late = std::collections::HashMap<(u32, bool), (std::time::Instant, Census)>;

fn late_cache() -> &'static std::sync::Mutex<Late> {
    static LATE: std::sync::OnceLock<std::sync::Mutex<Late>> = std::sync::OnceLock::new();
    LATE.get_or_init(Default::default)
}

/// Keeps a census that finished after its budget, for the harness `pid`'s next pass.
fn late_put(pid: u32, handing: bool, census: Census) {
    let mut late = late_cache().lock().unwrap_or_else(|e| e.into_inner());
    late.retain(|_, (at, _)| at.elapsed() <= LATE_FRESH);
    late.insert((pid, handing), (std::time::Instant::now(), census));
}

/// The answer kept by [`late_put`] when it is still fresh; taken, so a pass uses it once.
fn late_take(pid: u32, handing: bool) -> Option<Census> {
    let mut late = late_cache().lock().unwrap_or_else(|e| e.into_inner());
    let (at, census) = late.remove(&(pid, handing))?;
    (at.elapsed() <= LATE_FRESH).then_some(census)
}

impl Hub {
    /// Lists what runs under `pid`, the session's harness, against `sidecars`, within
    /// [`CENSUS_BUDGET`].
    /// `handing`: the harness's running shells are waits handed to the daemon
    /// (`wait_handoff.rs`): a process under it that can be part of one counts as reported.
    pub(super) async fn idle_census(
        &self,
        pid: Option<u32>,
        sidecars: Option<Servers>,
        handing: bool,
    ) -> Census {
        #[cfg(unix)]
        if let (Some(pid), Some(sidecars)) = (pid, sidecars) {
            // The listing, each candidate's argv and the match all run in the bounded task.
            let census = tokio::task::spawn_blocking(move || {
                // A reading shared with the pass's other censuses (`agent_host/proc_table.rs`).
                let found = crate::agent_host::tree::under_shared(pid)?;
                let path = sidecars.path.as_deref();
                let identity = crate::agent_host::tree::identity;
                // Servers a wrapper added to the leader's argv after acpmux read its launch.
                let list = &match identity(pid) {
                    Some(leader) => with_leader_configs(sidecars.list.clone(), &leader, path),
                    None => sidecars.list.clone(),
                };
                if !handing {
                    return Some(classify(&found, pid, list, path, identity));
                }
                let left = unknowns(&found, pid, list, path, identity);
                Some(match left.into_iter().find(|p| !super::wait_handoff::covers(&p.args)) {
                    Some(p) => Census::Busy { pid: p.pid, comm: p.args.chars().take(64).collect() },
                    None => Census::Clear,
                })
            });
            // A census that missed its budget (a loaded host: `ps` alone took longer) goes on in its
            // task; its answer is kept for the session's next pass, so a host that never fits the
            // budget still gets an answer after one more pass rather than none forever.
            if let Some(late) = late_take(pid, handing) {
                return late;
            }
            let mut census = census;
            return match tokio::time::timeout(
                crate::sidecar_census::under_load(CENSUS_BUDGET),
                &mut census,
            )
            .await
            {
                Ok(Ok(Some(census))) => census,
                Err(_) => {
                    tokio::spawn(async move {
                        if let Ok(Some(done)) = census.await {
                            late_put(pid, handing, done);
                        }
                    });
                    Census::Unknown
                }
                _ => Census::Unknown,
            };
        }
        // Windows: no census, and closing the job ends everything under it.
        #[cfg(not(unix))]
        let _ = (pid, sidecars, handing);
        Census::Unknown
    }

    /// Logs why an idle harness stays up, once per [`REFUSAL_LOG_EVERY`] per session.
    pub(super) fn note_refusal(&self, session: &Session, census: &Census) {
        let now = self.clock_now();
        let last = session.idle_refusal_logged.load(Ordering::Relaxed);
        if last != 0 && now.saturating_sub(last) < REFUSAL_LOG_EVERY.as_nanos() as u64 {
            return;
        }
        session.idle_refusal_logged.store(now.max(1), Ordering::Relaxed);
        match census {
            Census::Busy { pid, comm } => tracing::info!(
                session = %session.id, pid, comm = %comm,
                "idle harness stays up: a process that is not one of its MCP servers runs under it"
            ),
            Census::Unknown => tracing::info!(
                session = %session.id,
                "idle harness stays up: its MCP servers or the processes under it are not known"
            ),
            Census::Clear => {}
        }
    }

    /// The MCP servers `child`, the session's harness, runs: what its configs named as it
    /// started (`LaunchServers::read`) and the `mcpServers` acpmux gave it. A start that missed
    /// its budget reads them again now (`LaunchServers::retry`), kept for later passes and, for
    /// a hosted harness, in `session`'s meta. None when they still cannot be read in time: the
    /// harness stays up until a later pass reads them. For a
    /// harness another daemon started none are known, so it ends only when nothing at all runs
    /// under it.
    pub(super) async fn sidecars(&self, session: &Session, child: &ChildAgent) -> Option<Servers> {
        let mut state = child.launch.lock().unwrap_or_else(|e| e.into_inner()).clone();
        if let Some(unknown @ LaunchServers::Unknown(_)) = &state {
            let known = unknown.retry().await?;
            tracing::info!(session = %session.id, "idle census: the MCP configs its start could not read in time are read now");
            child.record_launch(known.clone());
            // Only the session's current harness writes the meta: an old one whose retry ended
            // after a new start must not replace what that start kept for an adopting daemon.
            let current =
                session.child.lock().await.as_ref().is_some_and(|c| std::ptr::eq(&**c, child));
            if current {
                self.note_launch(session, child);
                self.save_meta(session);
            }
            state = Some(known);
        }
        let (mut servers, path, cwd) = match state {
            None => return Some(Servers { list: Vec::new(), path: None }),
            Some(LaunchServers::Known { servers, path, cwd }) => (servers, path, cwd),
            Some(LaunchServers::Unknown(_)) => return None,
        };
        let given = child.given_servers.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let read = tokio::task::spawn_blocking(move || {
            servers.extend(resolved(from_json(given.as_ref()), &path, &cwd));
            Servers { list: servers, path: Some(path) }
        });
        tokio::time::timeout(crate::sidecar_census::under_load(CENSUS_BUDGET), read)
            .await
            .ok()?
            .ok()
    }
}

impl ChildAgent {
    /// Records `servers`, what its configs named as it started (`LaunchServers::read`).
    pub(crate) fn record_launch(&self, servers: LaunchServers) {
        *self.launch.lock().unwrap_or_else(|e| e.into_inner()) = Some(servers);
    }
}

impl Hub {
    /// Keeps what the census knows of `child`'s servers in `session`'s meta (saved by the
    /// caller), or clears it: a direct child or one whose configs were not read leaves nothing
    /// for a next daemon.
    pub(super) fn note_launch(&self, session: &Session, child: &ChildAgent) {
        let launch = child.launch.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let stored = match (child.host_record(), launch) {
            (Some(record), Some(LaunchServers::Known { servers, path, cwd })) => {
                Some(StoredLaunch {
                    incarnation: record.incarnation,
                    servers,
                    path,
                    cwd,
                    given: launch_only(
                        child.given_servers.lock().unwrap_or_else(|e| e.into_inner()).as_ref(),
                    ),
                })
            }
            _ => None,
        };
        let all = child.all_tools.load(std::sync::atomic::Ordering::Relaxed);
        let given = child.given_servers.lock().unwrap_or_else(|e| e.into_inner()).clone();
        // Codex's answer this start used, with its digest (none while off or unsure).
        let codex = session
            .codex_answer
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get()
            .and_then(|asked| asked.record.clone());
        // The env its agent started with: its names are recorded, never its values.
        let env = session.launch_env.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let mut meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
        meta.idle_launch = stored;
        // The session's namespace, recorded once at its first start (`session_manifest.rs`).
        let on = crate::session_manifest::on();
        let manifest = crate::session_manifest::to_record(
            on,
            meta.manifest.as_ref(),
            &meta.cwd,
            all,
            given.as_ref(),
        );
        if manifest.is_some() {
            meta.manifest = manifest;
        }
        let cwd = meta.cwd.clone();
        crate::session_manifest::keep_codex(on, &mut meta.manifest, &cwd, codex);
        crate::session_manifest::keep_env(on, &mut meta.manifest, &cwd, env.as_ref());
    }

    /// An adopted host's servers, from its session's meta when they were kept for this
    /// `incarnation`: the idle census then judges it as the daemon that started it did. When
    /// none were kept (a host an older build started), they are read from the running harness
    /// (`LaunchServers::read_live`, for a profile of `kind`) and kept for the next daemon. Before,
    /// such a harness knew no server, so the one its user config names (a `.claude.json` server)
    /// kept it up for good: 27 idle harnesses, 8.3 GB, on one lane VM (2026-11-03).
    pub(super) async fn restore_launch(
        &self,
        session: &Session,
        child: &ChildAgent,
        incarnation: &str,
        kind: Option<crate::config::HarnessKind>,
    ) {
        if let Some(stored) =
            session.read_meta(|m| m.idle_launch.clone()).filter(|l| l.incarnation == incarnation)
        {
            child.record_launch(LaunchServers::Known {
                servers: stored.servers,
                path: stored.path,
                cwd: stored.cwd,
            });
            *child.given_servers.lock().unwrap_or_else(|e| e.into_inner()) = stored.given;
            return;
        }
        #[cfg(unix)]
        if let (Some(pid), Some(kind)) = (child.pid, kind) {
            let meta = session.meta();
            let family = meta.family.clone().unwrap_or_default();
            if let Some(read) = LaunchServers::read_live(pid, meta.cwd.clone(), family, kind).await
            {
                child.record_launch(read);
                self.note_launch(session, child);
                self.save_meta(session);
            }
        }
        #[cfg(not(unix))]
        let _ = kind;
    }
}
