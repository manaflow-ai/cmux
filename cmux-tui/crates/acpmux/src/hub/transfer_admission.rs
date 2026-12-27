//! Destination checks shared by transfer preflight and receive.
use super::*;

impl Hub {
    /// Every refusal this daemon can give a chat from its manifest alone, before one byte of the
    /// bundle: the one check behind `transfer_receive` and `transfer_preflight`, so a dry run
    /// and the move it previews hear the same answer. `preflight`: the source has not begun the
    /// move, so a manifest without an epoch has none yet and is not judged stale. Answers the
    /// harness here the chat lands on when it is not its own name's (`received_harness`).
    pub(in crate::hub) async fn receive_admission(
        &self,
        manifest: &Value,
        guard: Option<&Guard>,
        as_harness: Option<&str>,
        preflight: bool,
    ) -> Result<Option<String>, RpcError> {
        let incoming_epoch = manifest_epoch(manifest)?;
        let incoming_floor = incoming_epoch.unwrap_or(0);
        let schema = manifest["schema"].as_str().unwrap_or("");
        if schema != TRANSFER_SCHEMA && schema != DURABLE_TRANSFER_SCHEMA {
            return Err(transfer_error(
                "schema",
                format!("this daemon takes {TRANSFER_SCHEMA} or {DURABLE_TRANSFER_SCHEMA}"),
            ));
        }
        // Prompts the owner approved that still wait for their place (`transfer_out.rs`): taken
        // only by a daemon that runs them under the approved rules (`queue_approve.rs`).
        if let Some(ids) = manifest
            .get("approvedWaiting")
            .filter(|ids| ids.as_array().is_some_and(|a| !a.is_empty()))
            && !self.understands_queue_approval()
        {
            let why = "this daemon does not understand queue approval";
            return Err(crate::hub::approved_prompts_error(ids.clone(), why));
        }
        let id = manifest["sessionId"].as_str().unwrap_or("");
        if !crate::hub::transfer::is_plain_id(id) {
            return Err(RpcError::invalid_params(format!("transfer: bad session id {id:?}")));
        }
        // A chat that moved away from here may come back (`finish` replaces its closed copy).
        let here = self.session_get(id);
        if let Some(existing) = here.as_ref() {
            if !existing.ownership_epoch_is_valid() {
                return Err(transfer_error("epoch_unreadable", "ownership history is unreadable"));
            }
            // A delayed bundle for an older owner must not replace a newer moved copy.
            self.restore_ownership_epoch(existing)
                .map_err(|e| transfer_error("store", format!("ownership epoch unreadable: {e}")))?;
            let judged = if preflight {
                incoming_epoch.is_some()
            } else {
                incoming_floor != 0 || schema != TRANSFER_SCHEMA
            };
            if judged {
                reject_stale_epoch(existing.ownership_epoch(), incoming_floor)?;
            }
        }
        if here.is_some_and(|s| !self.moved_away(&s)) {
            return Err(transfer_error("exists", format!("chat {id} is here already")));
        }
        let harness = manifest["session"]["harness"].as_str().unwrap_or("");
        if harness == "cmux-harness" && schema != DURABLE_TRANSFER_SCHEMA {
            return Err(transfer_error(
                "schema",
                "cmux-harness durable transfers require acpmux.transfer.v2",
            ));
        }
        // `--as`: the chat lands on this machine's own harness for the same agent.
        let family = manifest["harnessFamily"].as_str();
        let agent = manifest["harnessAgent"].as_str();
        let lands = {
            let cfg = self.config.read().await;
            // A dry run's manifest comes from the chat's info, which does not say the agent its
            // harness runs: with `--as` and neither side knowing it, only the name is checked
            // here, and `transfer_receive` checks the agent with the real manifest.
            let unknown = preflight && family.is_none() && cfg.family(harness).is_none();
            let lands = match as_harness.filter(|_| unknown) {
                Some(name)
                    if cfg.family(name).is_some()
                        && !(configured_numbered_profile(&cfg, name).is_some()
                            && cfg.unavailable.contains_key(name)) =>
                {
                    Some(name.to_owned())
                }
                _ => received_harness(&cfg, harness, as_harness, family, agent)?,
            };
            // Check the selected profile again on receive, even if the client skipped preview.
            let target = lands.as_deref().unwrap_or(harness);
            if !preflight && configured_numbered_profile(&cfg, target).is_some() {
                self.preflight_auth_check(&cfg, manifest, lands.as_deref())?;
            }
            lands
        };
        self.own_login_here(lands.as_deref().unwrap_or(harness)).await?;
        let files = manifest["files"].as_array().cloned().unwrap_or_default();
        for f in &files {
            inside(Path::new("/"), f["path"].as_str().unwrap_or(""))?;
            if f["size"].as_u64().is_none() {
                return Err(RpcError::invalid_params("transfer: file size must be a u64"));
            }
        }
        if files.len() > MAX_FILES {
            return Err(transfer_error("size", format!("{} files", files.len())));
        }
        if let Some(g) = guard {
            self.guarded_receive_check(g, manifest, lands.as_deref().unwrap_or(harness)).await?;
        }
        Ok(lands)
    }
}

// A profile can have a local name like "work" and declare its account in its family.
// Older manifests may only have a numbered name. These are machine-local labels.
// Neither the manifest nor cached health proves the same Google identity on both machines.
fn numbered_antigravity_profile<'a>(name: &'a str, family: Option<&'a str>) -> Option<&'a str> {
    family
        .into_iter()
        .chain([name])
        .find(|&id| crate::config::canonical_antigravity_agent(id) != id)
}

pub(super) fn configured_numbered_profile<'a>(
    cfg: &'a crate::config::Config,
    name: &'a str,
) -> Option<&'a str> {
    let family = cfg.harnesses.get(name).and_then(|p| p.family.as_deref());
    numbered_antigravity_profile(name, family)
}

/// Where a chat on the source's harness `source` (of the family `family` and running the agent
/// program `agent`, when the source says) lands here: on `as_harness` (`session move --as`),
/// else on its own name, else on this machine's profile for the same agent. A custom profile
/// (`claude-router`, Claude Code through a router; `codex-work`) is the source
/// machine's own: the move runs the same agent on this machine's profile for it, under the
/// owner's login (`transfer_finish`), on any target (a Cloud machine, a VM, another Mac). The
/// agent is the source's word (`config::base_agent`), else its family, else the name's first
/// word. `Ok(None)`: it lands on its own name. `Ok(Some(name))`: on `name`, as `--as name`
/// would. Numbered Antigravity profiles never map implicitly to a different account.
pub(super) fn received_harness(
    cfg: &crate::config::Config,
    source: &str,
    as_harness: Option<&str>,
    family: Option<&str>,
    agent: Option<&str>,
) -> Result<Option<String>, RpcError> {
    let missing = |name: &str, hint: String| {
        // What to do next, for whoever reads it on the source: nothing here runs that agent,
        // so the machine it moves to needs a profile for it.
        let e = transfer_error(
            "harness",
            format!(
                "agent {name:?} is not configured here: this machine needs a harness profile \
                 named {name:?}, or one for the same agent (a `harnesses` entry in its acpmux \
                 config), before the chat can move to it{hint}"
            ),
        );
        e.with_data(json!({"harness": name}))
    };
    // A numbered Antigravity profile names an account. Only an explicit --as can map
    // it to a different profile, even when the same agent is installed on both machines.
    let requested = as_harness.unwrap_or(source);
    let from = numbered_antigravity_profile(source, family);
    let to = configured_numbered_profile(cfg, requested);
    // The same alias can name different accounts on different machines.
    let mismatch = requested == source && (family.is_some() || from.is_some()) && from != to;
    if mismatch
        || (to.is_some()
            && (!cfg.harnesses.contains_key(requested) || cfg.unavailable.contains_key(requested)))
    {
        return Err(transfer_error(
            "harness",
            format!("Antigravity profile {requested:?} is unavailable on this machine"),
        )
        .with_data(json!({"harness": requested})));
    }
    let Some(name) = as_harness else {
        if cfg.harnesses.contains_key(source) {
            return Ok(None);
        }
        let named = crate::config::name_agent(source);
        for want in [agent, family, Some(named.as_str())].into_iter().flatten() {
            // Profiles here, by name, that run that agent.
            let same: Vec<&String> = cfg
                .harnesses
                .iter()
                .filter(|(n, p)| {
                    numbered_antigravity_profile(n, p.family.as_deref()).is_none()
                        && crate::config::base_agent(n, p) == want
                })
                .map(|(n, _)| n)
                .collect();
            let Some(first) = same.first() else { continue };
            // The family's preferred profile here (`acpmux defaults FAMILY prefer=…`), else the
            // one named like the agent, else the first by name.
            let lands = cfg
                .resolve_harness(want)
                .ok()
                .filter(|n| same.contains(&n))
                .or_else(|| same.iter().find(|n| n.as_str() == want).map(|n| (*n).clone()))
                .unwrap_or_else(|| (*first).clone());
            return Ok(Some(lands));
        }
        return Err(missing(source, String::new()));
    };
    let Some(theirs) = cfg.family(name) else {
        return Err(missing(name, String::new()));
    };
    if name == source {
        return Ok(None);
    }
    // A source that does not say which agent runs its harness: judged by the same name here.
    let Some(ours) = family.map(str::to_owned).or_else(|| cfg.family(source)) else {
        let e = transfer_error(
            "harness",
            format!(
                "the source does not say which agent {source:?} runs, so --as {name} is not checked: update its acpmux"
            ),
        );
        return Err(e.with_data(json!({"harness": source, "as": name})));
    };
    let same_agent = crate::hub::transfer_guard::same_received_agent(cfg, name, &ours, agent);
    if ours != theirs && !same_agent {
        let e = transfer_error(
            "harness",
            format!(
                "--as {name}: {name:?} runs {theirs} here and the chat's {source:?} runs {ours}; a chat moves only onto a harness for the same agent"
            ),
        );
        return Err(e.with_data(json!({"harness": source, "as": name, "family": ours})));
    }
    Ok(Some(name.to_owned()))
}
