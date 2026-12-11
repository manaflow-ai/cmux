//! Part of `Hub`; see `hub/mod.rs`. One rule for the session a bare key names, on this machine
//! and its peers alike (Leo, 2026-10-30: "various not as ergonomic/one-command-y as i'd liike set
//! of commands for interacting with stuff"): a whole name or an id prefix names the one live
//! session that has it across this daemon and every peer it lists (a name prefix still names a
//! session here when nothing else matches, as it always did; a sub-session's short name, on any
//! host, comes next; last, the whole name without case or separators). A name in another case
//! comes right after an exact one (`crate::name_match`: Leo, 2026-11-05, "stuff like that should
//! work better yes"), and `HOST/NAME` reads its host the same way. Several live matches are
//! refused with each one's `HOST/NAME`; nothing is picked silently, and a session here does not
//! hide a peer's of the same name (as `locate.rs` already holds for control callers). Closed sessions
//! count only when no live one matches. A sub-session's whole name (`parent/child`) is routed
//! the same way. Keys this daemon already reads exactly (an id, a qualified id, `HOST/NAME` with
//! a peer's or this machine's name and a session's exact name) are left as they are.
//!
//! The request path (`server/requests.rs`, the unix socket only) asks [`Hub::key_route`] before
//! anything else reads the key, and swaps a name for the route it found, so every session
//! method, `send` (through the outbox) included, finds the same session.

use super::*;

/// The `reason` of the refusal for a key several live sessions match.
pub(crate) const AMBIGUOUS: &str = "session_ambiguous";

/// The `reason` of the refusal for a machine name several machines match (`--host`).
pub(crate) const HOST_AMBIGUOUS: &str = "host_ambiguous";

/// The most choices a refusal's message names; its data lists every one.
const SHOWN: usize = 10;

/// One session a bare key matches.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Candidate {
    /// Its machine: a peer's name, or this machine's.
    pub host: String,
    /// Its name without its peer's `peer/` prefix.
    pub name: String,
    /// What this daemon routes exactly: a local id, or the peer row's `peer/id`.
    pub route: String,
    pub closed: bool,
}

impl Hub {
    /// The live session here standing in for `key` (a bare name, or `HOST/NAME` with this
    /// machine's host) as its answering session, as `locate.rs` (`standing_in`) reads it: when no
    /// live session here has the name (or the name the reply-to table keeps it for) as its name
    /// or alias, the newest live one tagged `session.reply_to` with it. A Chief's seat is tagged
    /// `chief`; its turns' names are kept for it. So `send chief` reaches the session
    /// `resolve chief` names instead of refusing peers' Chiefs as a tie (Leo: "chiefs need to be
    /// aliased/aliasable and messageable and visible to all other agent sessions").
    fn answering_route(&self, key: &str) -> Option<String> {
        let name = match key.split_once('/') {
            None => key,
            Some((host, name))
                if !name.is_empty()
                    && !name.contains('/')
                    && (host == crate::session_identity::LOCAL_HOST_ID
                        || super::own_host::is_own_machine_name(host)) =>
            {
                name
            }
            Some(_) => return None,
        };
        let wanted = self.reply_to_name(name).unwrap_or_else(|| name.to_owned());
        let sessions: Vec<Arc<Session>> = self
            .sessions
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .values()
            .cloned()
            .collect();
        let mut newest: Option<String> = None;
        for s in &sessions {
            let (live, named, answers) = s.read_meta(|m| {
                let alias = m.tags.get("session.alias").map(|t| t.value.as_str());
                let is = |n: &str| m.name == n || alias == Some(n);
                let answers = m.tags.get(crate::reply_to::TAG).map(|t| t.value.trim());
                (
                    m.status != SessionStatus::Closed,
                    is(name) || is(&wanted),
                    answers == Some(&*wanted),
                )
            });
            if !live {
                continue;
            }
            if named {
                return None;
            }
            if answers && newest.as_deref().map_or(true, |n| s.id.as_str() > n) {
                newest = Some(s.id.clone());
            }
        }
        newest
    }

    /// The exact route `key` names, when it is a bare name or prefix: `Ok(None)` when it is
    /// already exact or matches nothing (the usual not-found answer follows), an error when
    /// several live sessions match.
    pub(crate) fn key_route(&self, key: &str) -> Result<Option<String>, RpcError> {
        if key.is_empty()
            || self
                .sessions
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .contains_key(key)
        {
            return Ok(None);
        }
        let own = crate::pairing::machine_name();
        // A harness's name (`claude`) no session has as its name or id is no one session's key,
        // whatever starts with it (`harness_key.rs`).
        if let Some(refusal) = self.harness_key_refusal(key, &own) {
            return Err(refusal);
        }
        // A session here that answers for the name (`session.reply_to`): the one `resolve` names
        // (`locate.rs`, `standing_in`), ahead of peers' sessions of that name.
        if let Some(route) = self.answering_route(key) {
            return Ok(Some(route));
        }
        if let Some((host, rest)) = key.split_once('/').filter(|(_, rest)| !rest.is_empty()) {
            // `HOST/NAME` with a peer's or this machine's exact name, and a qualified id: an
            // exact name or id is read as before (`own_host.rs`, `resolve_remote`); a name in
            // another case, a prefix or one without separators finds its one session there.
            if self.peer(host).is_some() {
                return self.name_on(&Machine::Peer(host.to_owned()), key, rest, true);
            }
            if host == crate::session_identity::LOCAL_HOST_ID
                || super::own_host::is_own_machine_name(host)
            {
                return self.name_on(&Machine::Here(own), key, rest, true);
            }
        }
        // A session as `acpmux ls` printed it (`HANDLE · NAME`, `ALIAS · NAME`, a cell cut
        // short with `…`): the one session that row is, here or on a peer.
        if let Some(found) = self.shown_candidates(key, &own) {
            return pick(key, &found).map(|c| c.map(|c| c.route.clone()));
        }
        let [named, cased, prefixed, short, short_cased, spaced] = self.key_candidates(key, &own);
        // No session anywhere has it as its name, in any case: one that had it before a rename
        // (`former_names.rs`), here or on a peer, ahead of prefixes and short names.
        if named.is_empty() && cased.is_empty() {
            if let Some(route) = self.former_route_here(key)? {
                return Ok(Some(route));
            }
            if let Some(route) = self.former_remote_route(key).transpose()? {
                return Ok(Some(route));
            }
        }
        let found = if let Some((host, rest)) = key.split_once('/') {
            // Any other `/` is a sub-session's whole name (`parent/child`) or a machine named
            // in another case or by a prefix (`LANE-VM/td2-a`): the whole name first, never a
            // prefix or a short name of it.
            let whole: Vec<Candidate> = named.into_iter().filter(|c| c.name == key).collect();
            if whole.is_empty()
                && !rest.is_empty()
                && let Some(machine) = self.machine_named(host, rest, &own)?
            {
                return self.name_on(&machine, key, rest, false);
            }
            [whole, cased, short_cased, spaced]
                .into_iter()
                .find(|tier| !tier.is_empty())
                .unwrap_or_default()
        } else {
            [named, cased, prefixed, short, short_cased, spaced]
                .into_iter()
                .find(|tier| !tier.is_empty())
                .unwrap_or_default()
        };
        pick(key, &found).map(|c| c.map(|c| c.route.clone()))
    }

    /// The machine `host` names by [`name_match`](crate::name_match) (this one or a peer this
    /// daemon lists), when it names one but not exactly; several are refused with `HOST/rest`
    /// for each.
    fn machine_named(
        &self,
        host: &str,
        rest: &str,
        own: &str,
    ) -> Result<Option<Machine>, RpcError> {
        let mut hosts: Vec<String> = self.peers.load().keys().cloned().collect();
        hosts.extend(self.remote_sessions.read().values().map(|r| r.peer.clone()));
        hosts.sort();
        hosts.dedup();
        let here = own.to_owned();
        let all = hosts.iter().map(|h| (h.as_str(), false)).chain([(here.as_str(), true)]);
        match crate::name_match::pick(all, host, |(name, _)| name) {
            Ok(None) => Ok(None),
            Ok(Some((_, true))) => Ok(Some(Machine::Here(here.clone()))),
            Ok(Some((name, false))) => Ok(Some(Machine::Peer(name.to_owned()))),
            Err(many) => {
                let names: Vec<&str> = many.iter().map(|(name, _)| *name).collect();
                let use_of =
                    |h: &str| if rest.is_empty() { h.to_owned() } else { format!("{h}/{rest}") };
                let choices: Vec<Value> = names
                    .iter()
                    .map(|h| json!({"host": h, "name": rest, "route": use_of(h), "use": use_of(h)}))
                    .collect();
                Err(RpcError::invalid_params(format!(
                    "{host:?} names {} machines: {}; name one of them",
                    names.len(),
                    names.join(", ")
                ))
                .with_data(json!({
                    "reason": if rest.is_empty() { HOST_AMBIGUOUS } else { AMBIGUOUS },
                    "session": use_of(host),
                    "count": names.len(),
                    "choices": choices,
                })))
            }
        }
    }

    /// The peer `host` names (`new --host`, `dispatch --host`) when it names one by
    /// [`name_match`](crate::name_match) but not exactly; several machines are refused with each.
    /// An exact peer, this machine, `local` and `auto` are left as they are.
    pub(crate) fn host_route(&self, host: &str) -> Result<Option<String>, RpcError> {
        if host.is_empty()
            || host == "auto"
            || host == crate::session_identity::LOCAL_HOST_ID
            || self.peer(host).is_some()
            || super::own_host::is_own_machine_name(host)
        {
            return Ok(None);
        }
        Ok(match self.machine_named(host, "", &crate::pairing::machine_name())? {
            Some(Machine::Peer(peer)) => Some(peer),
            Some(Machine::Here(_)) | None => None,
        })
    }

    /// The route of the session `rest` names on `machine` (`key` is `HOST/rest`): its whole name
    /// or an id prefix first, then [`name_match`](crate::name_match)'s other steps. `exact`
    /// (the key named the machine exactly) leaves a whole name, an id and no match at all to
    /// the usual lookup, as before; otherwise a key that names no session there reads
    /// `MACHINE/rest`, so the not-found answer names the machine meant.
    fn name_on(
        &self,
        machine: &Machine,
        key: &str,
        rest: &str,
        exact: bool,
    ) -> Result<Option<String>, RpcError> {
        use crate::name_match::Step;
        // The whole name's steps first, then a sub-session's short name by the same steps
        // (`short_step`): an exact short name beats a sibling's in another case, and the loose
        // short steps apply only when no short name matches exactly (review of #36919, F1).
        let mut found = Vec::new();
        let judge = |host: &str,
                     name: &str,
                     alias: Option<&str>,
                     id: &str,
                     handle: Option<&str>,
                     route: &str,
                     closed: bool| {
            let spoken = alias.map(crate::session_handle::spoken_alias);
            let legacy_exact = name == rest || alias == Some(rest) || id.starts_with(rest);
            let at = if legacy_exact
                || spoken.as_deref() == Some(rest)
                || crate::session_handle::matches(handle, id, rest)
            {
                Some((false, Step::Exact))
            } else {
                [
                    crate::name_match::step(name, rest),
                    spoken.as_deref().and_then(|alias| crate::name_match::step(alias, rest)),
                ]
                .into_iter()
                .flatten()
                .min()
                .map(|at| (false, at))
                .or_else(|| crate::name_match::short_step(name, rest).map(|at| (true, at)))
            };
            at.map(|at| {
                (
                    at,
                    legacy_exact,
                    Candidate {
                        host: host.to_owned(),
                        name: name.to_owned(),
                        route: route.to_owned(),
                        closed,
                    },
                )
            })
        };
        match machine {
            Machine::Here(own) => {
                for s in
                    self.sessions.lock().unwrap_or_else(std::sync::PoisonError::into_inner).values()
                {
                    let meta = s.meta.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                    found.extend(judge(
                        own,
                        &meta.name,
                        meta.tags.get("session.alias").map(|tag| tag.value.as_str()),
                        &s.id,
                        meta.handle.as_deref(),
                        &s.id,
                        meta.status == SessionStatus::Closed,
                    ));
                }
            }
            Machine::Peer(peer) => {
                let rows = self.remote_sessions.read();
                let prefix = format!("{peer}/");
                let row = |(route, r): (&String, &Arc<RemoteSession>)| {
                    let name = r.summary.name().unwrap_or_default();
                    let bare = name.strip_prefix(&prefix).unwrap_or(name);
                    judge(
                        peer,
                        bare,
                        r.summary.alias(),
                        &r.receipt.mux_session_id,
                        r.summary.handle(),
                        route,
                        r.summary.closed(),
                    )
                };
                // Every row `rest` names at the first step is in the exact index; a row outside
                // it names `rest` only at a later step, so only a key no row names exactly walks
                // the peer's rows (`RemoteRows::exact_of_peer`).
                found.extend(rows.exact_of_peer(peer, rest).into_iter().filter_map(&row));
                if !found.iter().any(|(at, _, _)| *at == (false, Step::Exact)) {
                    found.clear();
                    found.extend(rows.of_peer(peer).filter_map(&row));
                }
            }
        }
        let Some(first) = found.iter().map(|(at, _, _)| *at).min() else {
            return Ok(match machine {
                Machine::Peer(peer) if !exact => Some(format!("{peer}/{rest}")),
                _ => None,
            });
        };
        let best = found.into_iter().filter(|(at, _, _)| *at == first).collect::<Vec<_>>();
        if exact && best.iter().all(|(_, legacy_exact, _)| *legacy_exact) {
            return Ok(None);
        }
        let tier: Vec<Candidate> = best.into_iter().map(|(_, _, c)| c).collect();
        pick(key, &tier).map(|c| c.map(|c| c.route.clone()))
    }

    /// The sessions here and on peers that `key` names, in the tiers `key_route` tries in turn:
    /// a whole name or an id (a prefix of it), all in one tier, so a name never hides an id
    /// another session has; the whole name in another case; only for sessions here, a name that
    /// starts with `key` in any case (the rule this daemon always had); on any host, the
    /// sub-sessions whose short name `key` is (`mac-ci-3` for `claude-sr2/mac-ci-3`,
    /// `session_name::ends_with_segments`), then that short name in another case; last, the
    /// whole name or the short name without case or separators (`crate::name_match`), so
    /// `TD2-A` reaches `coord/td2-A` ahead of `coord/td2_a`. A prefix of a peer's name names nothing, as `resolve_remote` never
    /// matched one: a short key never reaches another machine's chat nobody named. Names are
    /// read under each session's meta lock, never cloned (`resolve_here`).
    fn key_candidates(&self, key: &str, own: &str) -> [Vec<Candidate>; 6] {
        use crate::name_match::Step;
        let mut tiers: [Vec<Candidate>; 6] = Default::default();
        let tier_of =
            |name: &str, alias: Option<&str>, id: &str, handle: Option<&str>, here: bool| {
                // A broker's alias tag spells its spaces `+`; `acpmux ls` prints the spaces.
                let spoken = alias.map(crate::session_handle::spoken_alias);
                if name == key
                    || alias == Some(key)
                    || spoken.as_deref() == Some(key)
                    || id.starts_with(key)
                    || crate::session_handle::matches(handle, id, key)
                {
                    return Some(0);
                }
                let at = [
                    crate::name_match::step(name, key),
                    spoken.as_deref().and_then(|alias| crate::name_match::step(alias, key)),
                ]
                .into_iter()
                .flatten()
                .min();
                if at == Some(Step::Case) {
                    Some(1)
                } else if here && at == Some(Step::Prefix) {
                    Some(2)
                } else if crate::session_name::ends_with_segments(name, key) {
                    Some(3)
                } else {
                    match (at, crate::name_match::short_step(name, key)) {
                        (_, Some(Step::Exact | Step::Case)) => Some(4),
                        (Some(Step::Separators), _) | (_, Some(_)) => Some(5),
                        _ => None,
                    }
                }
            };
        for s in self.sessions.lock().unwrap_or_else(std::sync::PoisonError::into_inner).values() {
            let meta = s.meta.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let Some(tier) = tier_of(
                &meta.name,
                meta.tags.get("session.alias").map(|tag| tag.value.as_str()),
                &s.id,
                meta.handle.as_deref(),
                true,
            )
            .and_then(|t| tiers.get_mut(t)) else {
                continue;
            };
            tier.push(Candidate {
                host: own.to_owned(),
                name: meta.name.clone(),
                route: s.id.clone(),
                closed: meta.status == SessionStatus::Closed,
            });
        }
        for (route, r) in self.remote_sessions.read().iter() {
            let name = r.summary.name().unwrap_or_default();
            let bare = name.strip_prefix(&format!("{}/", r.peer)).unwrap_or(name);
            let Some(tier) = tier_of(
                bare,
                r.summary.alias(),
                &r.receipt.mux_session_id,
                r.summary.handle(),
                false,
            )
            .and_then(|t| tiers.get_mut(t)) else {
                continue;
            };
            tier.push(Candidate {
                host: r.peer.clone(),
                name: bare.to_owned(),
                route: route.clone(),
                closed: r.summary.closed(),
            });
        }
        tiers
    }
}

impl Hub {
    /// The sessions `key` names when it is a row's first cell from `acpmux ls`
    /// (`cli/ls_table.rs`): `HANDLE · NAME` or `ALIAS · NAME` (both halves must name the same
    /// session; either may be cut short with `…`), or an alias or name cut short with `…`.
    /// `None` when `key` is no such cell or no session shows it, so the usual rules read it.
    fn shown_candidates(&self, key: &str, own: &str) -> Option<Vec<Candidate>> {
        use crate::session_handle::{matches, shown_matches, spoken_alias};
        let halves = key.split_once(" · ").map(|(l, r)| (l.trim(), r.trim()));
        if halves.is_none() && !key.ends_with('…') {
            return None;
        }
        let shows = |name: &str, alias: Option<&str>, id: &str, handle: Option<&str>| {
            let alias = alias.map(spoken_alias);
            match halves {
                Some((left, right)) => {
                    shown_matches(right, name)
                        && (matches(handle, id, left)
                            || alias.as_deref().is_some_and(|a| shown_matches(left, a)))
                }
                None => {
                    shown_matches(key, name)
                        || alias.as_deref().is_some_and(|a| shown_matches(key, a))
                }
            }
        };
        let mut found = Vec::new();
        for s in self.sessions.lock().unwrap_or_else(std::sync::PoisonError::into_inner).values() {
            let meta = s.meta.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let alias = meta.tags.get("session.alias").map(|tag| tag.value.as_str());
            if shows(&meta.name, alias, &s.id, meta.handle.as_deref()) {
                found.push(Candidate {
                    host: own.to_owned(),
                    name: meta.name.clone(),
                    route: s.id.clone(),
                    closed: meta.status == SessionStatus::Closed,
                });
            }
        }
        for (route, r) in self.remote_sessions.read().iter() {
            let name = r.summary.name().unwrap_or_default();
            let bare = name.strip_prefix(&format!("{}/", r.peer)).unwrap_or(name);
            if shows(bare, r.summary.alias(), &r.receipt.mux_session_id, r.summary.handle()) {
                found.push(Candidate {
                    host: r.peer.clone(),
                    name: bare.to_owned(),
                    route: route.clone(),
                    closed: r.summary.closed(),
                });
            }
        }
        (!found.is_empty()).then_some(found)
    }
}

/// The machine a `HOST/NAME` key names: this one (by its name) or a peer.
enum Machine {
    Here(String),
    Peer(String),
}

/// The one session of `found` a key names: the one live session, else (none live) the one
/// closed session; several are refused.
pub(crate) fn pick<'a>(
    key: &str,
    found: &'a [Candidate],
) -> Result<Option<&'a Candidate>, RpcError> {
    let live: Vec<&Candidate> = found.iter().filter(|c| !c.closed).collect();
    let choices: Vec<&Candidate> = if live.is_empty() { found.iter().collect() } else { live };
    match choices.as_slice() {
        [] => Ok(None),
        [one] => Ok(Some(one)),
        many => Err(ambiguous(key, many)),
    }
}

/// A refusal's `choices`: each candidate's host, name, route, status and the key to `use`
/// instead (its `HOST/NAME`, or its route when two share that).
pub(super) fn choices(many: &[&Candidate]) -> Vec<Value> {
    let qualified = |c: &Candidate| format!("{}/{}", c.host, c.name);
    many.iter()
        .map(|c| {
            let unique = many.iter().filter(|o| qualified(o) == qualified(c)).count() == 1;
            json!({
                "host": c.host,
                "name": c.name,
                "route": c.route,
                "status": if c.closed { "closed" } else { "live" },
                "use": if unique { qualified(c) } else { c.route.clone() },
            })
        })
        .collect()
}

/// The refusal for `key` naming several sessions: each as `HOST/NAME`, or its route when two
/// share that.
fn ambiguous(key: &str, many: &[&Candidate]) -> RpcError {
    let choices = choices(many);
    let mut list: Vec<String> =
        choices.iter().take(SHOWN).filter_map(|c| c["use"].as_str()).map(str::to_owned).collect();
    if many.len() > SHOWN {
        list.push(format!("and {} more (`--json` lists every one)", many.len() - SHOWN));
    }
    let live = if many.iter().all(|c| c.closed) { "closed" } else { "live" };
    RpcError::invalid_params(format!(
        "{key:?} names {} {live} sessions: {}; name one of them",
        many.len(),
        list.join(", ")
    ))
    .with_data(
        json!({"reason": AMBIGUOUS, "session": key, "count": many.len(), "choices": choices}),
    )
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "key_route_fold_tests.rs"]
mod fold_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "key_route_tests.rs"]
mod tests;
