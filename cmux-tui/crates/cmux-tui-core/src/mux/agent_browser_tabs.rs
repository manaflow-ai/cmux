//! Agent-opened browser tabs (`agent-browser-tabs-v1`).
//!
//! An agent that opens a browser tab with `--agent NAME`
//! (`browser.profile.open {agent}`) owns it: `browser list` shows the name as
//! `extra.agent`, a second open of the same page by the same agent gets the
//! tab it already has instead of a new one, and a tab the agent leaves idle
//! for [`AGENT_BROWSER_TAB_IDLE`] closes on the idle-close reaper's thread. A tab no agent opened (the person's) has
//! no entry here, so nothing here ever reuses, touches or closes it.
//!
//! The person comes first. A tab the app shows (`in_view`: the selected tab
//! of a pane on screen) is never closed, and its idle period starts again
//! only when it leaves the screen. A tab the person used (`person`: selected
//! it, focused it, clicked or typed in it) becomes the person's: it loses its
//! agent, and no agent may claim, reuse or close it again.
//!
//! The owners live in this owner process only. After a daemon restart the
//! tabs from before are nobody's: they are kept, never closed early.

use super::*;

/// How long an agent's tab may sit unused before the reaper closes it.
pub(crate) const AGENT_BROWSER_TAB_IDLE: Duration = Duration::from_secs(30 * 60);

const AGENT_BROWSER_TAB_REAP_ORIGIN: &str = "cmux-tui-agent-browser-tab-reap";

/// Longest agent name kept (the CLI's names are far shorter).
const MAX_AGENT_NAME_BYTES: usize = 128;

#[derive(Debug, Clone)]
struct AgentTab {
    agent: String,
    /// [`page_key`] of the URL the agent opened.
    opened: String,
    last_used: Instant,
}

/// Which agent opened which browser tab, and when it last used it.
#[derive(Debug, Default)]
pub(crate) struct AgentBrowserTabs {
    tabs: HashMap<SurfaceId, AgentTab>,
    /// Tabs the person used: no agent owns them again.
    persons: HashSet<SurfaceId>,
    /// Tabs the app shows now: never closed while shown.
    in_view: HashSet<SurfaceId>,
}

impl AgentBrowserTabs {
    /// `agent` owns the tab on `surface`, unless the person took it (false).
    pub(crate) fn record(
        &mut self,
        surface: SurfaceId,
        agent: &str,
        url: &str,
        now: Instant,
    ) -> bool {
        if self.persons.contains(&surface) {
            return false;
        }
        self.tabs.insert(
            surface,
            AgentTab { agent: agent.to_string(), opened: page_key(url), last_used: now },
        );
        true
    }

    /// The person used the tab on `surface`: it is theirs from now on, with
    /// no agent. True when an agent owned it until now.
    pub(crate) fn give_to_person(&mut self, surface: SurfaceId) -> bool {
        self.persons.insert(surface);
        self.tabs.remove(&surface).is_some()
    }

    #[cfg(test)]
    pub(crate) fn is_persons(&self, surface: SurfaceId) -> bool {
        self.persons.contains(&surface)
    }

    /// The app shows the tab on `surface` (`shown`) or stopped showing it.
    /// A shown tab is never due; one that leaves the screen starts its idle
    /// period again at `now`.
    pub(crate) fn set_in_view(&mut self, surface: SurfaceId, shown: bool, now: Instant) {
        if shown {
            self.in_view.insert(surface);
        } else if self.in_view.remove(&surface) {
            self.touch(surface, now);
        }
    }

    pub(crate) fn agent_of(&self, surface: SurfaceId) -> Option<&str> {
        self.tabs.get(&surface).map(|tab| tab.agent.as_str())
    }

    /// `agent`'s tab showing `url`, by the URL it opened or the one it shows
    /// now (`current`). The lowest surface id wins, so a pile from before
    /// always answers the same tab.
    pub(crate) fn find(
        &self,
        agent: &str,
        url: &str,
        current: impl Fn(SurfaceId) -> Option<String>,
    ) -> Option<SurfaceId> {
        let key = page_key(url);
        let mut found: Vec<SurfaceId> = self
            .tabs
            .iter()
            .filter(|(surface, tab)| {
                tab.agent == agent
                    && (tab.opened == key
                        || current(**surface).is_some_and(|now| page_key(&now) == key))
            })
            .map(|(surface, _)| *surface)
            .collect();
        found.sort();
        found.into_iter().next()
    }

    /// The agent used its tab (a reuse, a navigation): its idle period restarts.
    pub(crate) fn touch(&mut self, surface: SurfaceId, now: Instant) -> bool {
        match self.tabs.get_mut(&surface) {
            Some(tab) => {
                tab.last_used = now;
                true
            }
            None => false,
        }
    }

    pub(crate) fn forget(&mut self, surface: SurfaceId) {
        self.tabs.remove(&surface);
    }

    /// Drops tabs that are gone (`live` false) and returns the ones idle for
    /// `idle` or longer, oldest first. A tab the app shows is never due.
    pub(crate) fn due(
        &mut self,
        now: Instant,
        idle: Duration,
        live: impl Fn(SurfaceId) -> bool,
    ) -> Vec<SurfaceId> {
        self.tabs.retain(|surface, _| live(*surface));
        self.persons.retain(|surface| live(*surface));
        self.in_view.retain(|surface| live(*surface));
        let mut due: Vec<(Instant, SurfaceId)> = self
            .tabs
            .iter()
            .filter(|(surface, _)| !self.in_view.contains(surface))
            .filter(|(_, tab)| now.saturating_duration_since(tab.last_used) >= idle)
            .map(|(surface, tab)| (tab.last_used, *surface))
            .collect();
        due.sort();
        due.into_iter().map(|(_, surface)| surface).collect()
    }

    /// When the least recently used tab becomes due.
    pub(crate) fn next_deadline(&self, idle: Duration) -> Option<Instant> {
        self.tabs
            .iter()
            .filter(|(surface, _)| !self.in_view.contains(surface))
            .map(|(_, tab)| tab.last_used + idle)
            .min()
    }

    pub(crate) fn len(&self) -> usize {
        self.tabs.len()
    }
}

/// The page a URL names, for reuse: no fragment, no trailing slash, the
/// scheme and host in lower case. `https://github.com/o/r/pull/1/` and
/// `https://GitHub.com/o/r/pull/1#issuecomment-2` are one page; a different
/// query is a different page.
pub(crate) fn page_key(url: &str) -> String {
    let url = url.trim();
    let url = url.split_once('#').map_or(url, |(page, _)| page);
    let (page, query) = match url.split_once('?') {
        Some((page, query)) => (page, Some(query)),
        None => (url, None),
    };
    let page = match page.split_once("://") {
        Some((scheme, rest)) => {
            let (host, path) = rest.split_once('/').map_or((rest, ""), |(h, p)| (h, p));
            format!(
                "{}://{}/{}",
                scheme.to_ascii_lowercase(),
                host.to_ascii_lowercase(),
                path.trim_end_matches('/')
            )
        }
        None => page.to_string(),
    };
    let page = page.trim_end_matches('/').to_string();
    match query {
        Some(query) if !query.is_empty() => format!("{page}?{query}"),
        _ => page,
    }
}

/// A name `--agent` may give a tab: 1-128 bytes, no control characters.
pub(crate) fn valid_agent_name(agent: &str) -> bool {
    !agent.trim().is_empty()
        && agent.len() <= MAX_AGENT_NAME_BYTES
        && !agent.chars().any(char::is_control)
}

impl Mux {
    /// The agent tab table, kept beside the idle-close tracker on its lock.
    fn agent_tabs(&self) -> AgentTabsGuard<'_> {
        AgentTabsGuard(self.idle_close.lock().unwrap_or_else(PoisonError::into_inner))
    }

    /// A name `--agent` may give a tab (`browser.profile.open {agent}`).
    pub(crate) fn valid_browser_tab_agent(agent: &str) -> bool {
        valid_agent_name(agent)
    }

    /// `snapshot` (a `browser.list` row) with `extra.agent` when an agent
    /// opened the tab on `surface`; the person's tabs stay as they are.
    pub(crate) fn with_browser_agent(
        &self,
        mut snapshot: Value,
        surface: Option<&Arc<Surface>>,
    ) -> Value {
        if let Some(agent) = surface.and_then(|surface| self.agent_of_browser_tab(surface.id)) {
            snapshot["extra"] = serde_json::json!({"agent": agent});
        }
        snapshot
    }
    /// `agent` opened the browser tab on `surface` at `url`.
    pub(crate) fn record_agent_browser_tab(&self, surface: SurfaceId, agent: &str, url: &str) {
        if self.agent_tabs().record(surface, agent, url, Instant::now()) {
            self.wake_idle_close_reaper();
        }
    }

    /// `agent` uses the browser tab on `surface` as its own (the app's
    /// `browser right` tab): a tab it already owns is touched, so its idle
    /// period restarts and the page it opened stays its reuse key; any other
    /// tab becomes its own at `url`, except one the person took.
    pub(crate) fn claim_agent_browser_tab(&self, surface: SurfaceId, agent: &str, url: &str) {
        let mut tabs = self.agent_tabs();
        if tabs.agent_of(surface) == Some(agent) {
            tabs.touch(surface, Instant::now());
            return;
        }
        if !tabs.record(surface, agent, url, Instant::now()) {
            return;
        }
        drop(tabs);
        self.wake_idle_close_reaper();
    }

    /// The person used the browser tab on `surface` (the app's `person`):
    /// it becomes theirs, never an agent's again.
    pub(crate) fn give_browser_tab_to_person(&self, surface: SurfaceId) {
        self.agent_tabs().give_to_person(surface);
        self.wake_idle_close_reaper();
    }

    /// The app shows the browser tab on `surface`, or stopped (`in_view`).
    pub(crate) fn set_browser_tab_in_view(&self, surface: SurfaceId, shown: bool) {
        self.agent_tabs().set_in_view(surface, shown, Instant::now());
        self.wake_idle_close_reaper();
    }

    /// The live tab `agent` already has for `url`, its idle period restarted.
    pub(crate) fn reuse_agent_browser_tab(&self, agent: &str, url: &str) -> Option<SurfaceId> {
        let mut tabs = self.agent_tabs();
        tabs.tabs.retain(|surface, _| self.surface(*surface).is_some());
        let found = tabs.find(agent, url, |surface| {
            self.surface(surface).and_then(|runtime| runtime.browser_url())
        })?;
        tabs.touch(found, Instant::now());
        Some(found)
    }

    /// The agent that opened the tab on `surface`, if one did.
    pub(crate) fn agent_of_browser_tab(&self, surface: SurfaceId) -> Option<String> {
        self.agent_tabs().agent_of(surface).map(str::to_string)
    }

    /// An agent's tab was used (it navigated): its idle period restarts.
    pub(crate) fn touch_agent_browser_tab(&self, surface: SurfaceId) {
        self.agent_tabs().touch(surface, Instant::now());
    }

    /// One reaper pass over agent tabs: closes the ones idle past the
    /// bound and returns them, plus when the next one is due.
    pub(crate) fn reap_agent_browser_tabs_until_next(
        &self,
        now: Instant,
    ) -> (Vec<SurfaceId>, Option<Instant>) {
        if self.agent_tabs().len() == 0 {
            return (Vec::new(), None);
        }
        let idle = AGENT_BROWSER_TAB_IDLE;
        let due = self.agent_tabs().due(now, idle, |surface| self.surface(surface).is_some());
        let mut closed = Vec::with_capacity(due.len());
        for surface in due {
            // Closed or not, this entry is done: a failed close is not
            // retried on every pass.
            self.agent_tabs().forget(surface);
            match self.close_tabs_for(
                vec![surface],
                false,
                None,
                &WorkspaceMutation::daemon_local(AGENT_BROWSER_TAB_REAP_ORIGIN),
            ) {
                Ok(_) => closed.push(surface),
                Err(error) => self.report_internal_diagnostic(format!(
                    "agent browser tab reap of surface {surface} failed: {error}"
                )),
            }
        }
        let next = self.agent_tabs().next_deadline(idle);
        (closed, next)
    }
}

/// The idle-close tracker's lock, read as the agent tab table.
struct AgentTabsGuard<'a>(MutexGuard<'a, IdleCloseTracker>);

impl std::ops::Deref for AgentTabsGuard<'_> {
    type Target = AgentBrowserTabs;
    fn deref(&self) -> &AgentBrowserTabs {
        &self.0.agent_tabs
    }
}

impl std::ops::DerefMut for AgentTabsGuard<'_> {
    fn deref_mut(&mut self) -> &mut AgentBrowserTabs {
        &mut self.0.agent_tabs
    }
}

#[cfg(test)]
#[path = "agent_browser_tabs_tests.rs"]
mod tests;
