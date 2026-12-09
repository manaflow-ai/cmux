//! Memory compaction on the harness the Chief's turns run on (Lucas
//! 2026-12-08: a Chief set to Codex or Antigravity compacts there too, not
//! on Claude Haiku). engine.json is read for each node, so a pick in the
//! Chief popover or Settings > Chief moves the next node with no host
//! restart. A Claude harness keeps Claude Haiku 5.5
//! (`compactor_model_for`); another harness builds with the model the turns
//! use, else its own default. A set compactor harness
//! (`OPTCHAT_COMPACTOR_HARNESS`, engine.json `compactor_harness`) wins.
//!
//! One compactor is built per route and kept: its warm sessions stay with
//! it, and every compactor shares the host's one `Slots` gate. A node stays
//! on the compactor its first call took until `end`, so a pick never moves a
//! node between harnesses in the middle of its size loop.
//!
//! Image descriptions, the reaction classifier and the nightly memory review
//! stay on the host's Claude route: their default models are Claude models.

use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use optchat_host::{CompactModel, CompactRequest, Followup, ModelError, NodeId, Reply};

use crate::acpmux::Family;
use crate::engine::EngineChoice;

/// The harness, family and model one compactor builds with.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Route {
    pub harness: String,
    pub family: Family,
    pub model: Option<String>,
}

/// What a route is chosen from, besides engine.json.
#[derive(Clone, Debug, Default)]
pub struct RouteInputs {
    /// `OPTCHAT_COMPACTOR_HARNESS`: the compactor's harness, always.
    pub set_harness: Option<String>,
    /// `OPTCHAT_COMPACTOR_MODEL`: the compactor's model, always.
    pub set_model: Option<String>,
    /// The harnesses compaction may follow: those acpmux admits, open-source
    /// brains left out (their own turn presets; a deny-all compactor session
    /// is not what they run).
    pub followable: BTreeMap<String, Family>,
    /// Every admitted harness's family, for a set harness.
    pub families: BTreeMap<String, Family>,
    /// The turns' harness when engine.json names none (the host's).
    pub turn: String,
    /// The Claude route a harness compaction cannot follow falls back to
    /// (`host::compactor_harness_for`).
    pub claude: String,
}

impl RouteInputs {
    fn family(&self, harness: &str) -> Family {
        self.followable
            .get(harness)
            .or_else(|| self.families.get(harness))
            .copied()
            .unwrap_or(Family::Other)
    }
}

/// The compactor's route for `choice`: the set harness, else the turns'
/// (engine.json's `harness`, else the host's) when compaction can follow it,
/// else the Claude route. The model: the set one; else engine.json's
/// `compactor_model` on a set compactor harness or a Claude route; else
/// Claude Haiku on a Claude route; else the turns' model on the turns' own
/// harness; else the harness's default.
pub fn route(choice: &EngineChoice, inputs: &RouteInputs) -> Route {
    // A set harness only when its presets are there: a followable one, or
    // the Claude route (an open-source brain or a family whose slots could
    // not be prepared compacts on the Claude route).
    let set = inputs
        .set_harness
        .clone()
        .or_else(|| choice.compactor_harness.clone())
        .filter(|h| inputs.followable.contains_key(h) || *h == inputs.claude);
    let turn = choice
        .harness
        .clone()
        .unwrap_or_else(|| inputs.turn.clone());
    let harness = set.clone().unwrap_or_else(|| {
        if inputs.followable.contains_key(&turn) {
            turn.clone()
        } else {
            inputs.claude.clone()
        }
    });
    let family = inputs.family(&harness);
    let claude = family == Family::Claude;
    let model = inputs
        .set_model
        .clone()
        .or_else(|| {
            (set.is_some() || claude)
                .then(|| choice.compactor_model.clone())
                .flatten()
        })
        .or_else(|| crate::compactor::compactor_model_for(family))
        .or_else(|| (harness == turn).then(|| choice.model.clone()).flatten());
    Route {
        harness,
        family,
        model,
    }
}

pub type Pick = Box<dyn Fn() -> Route + Send + Sync>;
pub type Build = Box<dyn Fn(&Route) -> Arc<dyn CompactModel> + Send + Sync>;

/// The compactor that follows the turns' harness: each node runs on the
/// compactor of the route `pick` gives at its first call.
pub struct FollowingCompactor {
    pick: Pick,
    build: Build,
    built: Mutex<Vec<(Route, Arc<dyn CompactModel>)>>,
    nodes: Mutex<HashMap<NodeId, Arc<dyn CompactModel>>>,
    last: Mutex<Option<Route>>,
    log: crate::compactor::Log,
}

impl FollowingCompactor {
    pub fn new(pick: Pick, build: Build, log: crate::compactor::Log) -> FollowingCompactor {
        FollowingCompactor {
            pick,
            build,
            built: Mutex::new(Vec::new()),
            nodes: Mutex::new(HashMap::new()),
            last: Mutex::new(None),
            log,
        }
    }

    /// `pick` reading engine.json at `engine` for each node.
    pub fn from_engine(
        engine: PathBuf,
        inputs: RouteInputs,
        build: Build,
        log: crate::compactor::Log,
    ) -> FollowingCompactor {
        let pick: Pick = Box::new(move || route(&crate::engine::load(&engine), &inputs));
        FollowingCompactor::new(pick, build, log)
    }

    /// Takes `compactor` as the one `route` builds with (the host's own,
    /// which also describes images and judges reactions).
    pub fn with_built(self, route: Route, compactor: Arc<dyn CompactModel>) -> FollowingCompactor {
        lock(&self.built).push((route.clone(), compactor));
        *lock(&self.last) = Some(route);
        self
    }

    /// The route the next node runs on.
    pub fn route(&self) -> Route {
        (self.pick)()
    }

    /// The compactor `node` runs on: the one it took, else the current
    /// route's (built the first time, and logged when the route changes).
    fn for_node(&self, node: NodeId) -> Arc<dyn CompactModel> {
        if let Some(model) = lock(&self.nodes).get(&node) {
            return model.clone();
        }
        let route = self.route();
        let model = {
            let mut built = lock(&self.built);
            match built.iter().find(|(r, _)| *r == route) {
                Some((_, model)) => model.clone(),
                None => {
                    let model = (self.build)(&route);
                    built.push((route.clone(), model.clone()));
                    model
                }
            }
        };
        {
            let mut last = lock(&self.last);
            if last.as_ref() != Some(&route) {
                (self.log)(&format!(
                    "compactor: follows the turns to {} ({})",
                    route.harness,
                    route
                        .model
                        .as_deref()
                        .unwrap_or("the harness's default model")
                ));
                *last = Some(route);
            }
        }
        lock(&self.nodes).insert(node, model.clone());
        model
    }
}

impl CompactModel for FollowingCompactor {
    fn call(&self, request: &CompactRequest, followups: &[Followup]) -> Result<Reply, ModelError> {
        self.for_node(request.node).call(request, followups)
    }

    fn call_started(
        &self,
        request: &CompactRequest,
        followups: &[Followup],
        started: &dyn Fn(),
    ) -> Result<Reply, ModelError> {
        self.for_node(request.node)
            .call_started(request, followups, started)
    }

    fn end(&self, request: &CompactRequest) {
        let taken = lock(&self.nodes).remove(&request.node);
        if let Some(model) = taken {
            model.end(request);
        }
    }
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn inputs() -> RouteInputs {
        let followable: BTreeMap<String, Family> = [
            ("claude", Family::Claude),
            ("claude-sr", Family::Claude),
            ("codex", Family::Codex),
            ("antigravity", Family::Other),
        ]
        .into_iter()
        .map(|(h, f)| (h.to_owned(), f))
        .collect();
        let mut families = followable.clone();
        families.insert("openclaw".to_owned(), Family::Other);
        RouteInputs {
            followable,
            families,
            turn: "claude".to_owned(),
            claude: "claude".to_owned(),
            ..RouteInputs::default()
        }
    }

    fn choice(harness: Option<&str>, model: Option<&str>) -> EngineChoice {
        EngineChoice {
            harness: harness.map(str::to_owned),
            model: model.map(str::to_owned),
            ..EngineChoice::default()
        }
    }

    fn haiku() -> Option<String> {
        Some(crate::compactor::CLAUDE_CODE_COMPACTOR_MODEL.to_owned())
    }

    #[test]
    fn a_claude_chief_compacts_on_its_claude_harness_with_haiku() {
        let r = route(&choice(None, None), &inputs());
        assert_eq!(
            (r.harness.as_str(), r.family, r.model),
            ("claude", Family::Claude, haiku())
        );
        // The turns' Opus never replaces Haiku on a Claude route.
        let r = route(
            &choice(Some("claude-sr"), Some("claude-opus-5-5")),
            &inputs(),
        );
        assert_eq!((r.harness.as_str(), r.model), ("claude-sr", haiku()));
    }

    #[test]
    fn a_codex_or_antigravity_chief_compacts_there_with_its_model() {
        let r = route(&choice(Some("codex"), Some("gpt-6.1-sol")), &inputs());
        assert_eq!(
            (r.harness.as_str(), r.family, r.model.as_deref()),
            ("codex", Family::Codex, Some("gpt-6.1-sol"))
        );
        let r = route(&choice(Some("antigravity"), None), &inputs());
        assert_eq!(
            (r.harness.as_str(), r.family, r.model),
            ("antigravity", Family::Other, None)
        );
    }

    #[test]
    fn a_harness_compaction_cannot_follow_falls_back_to_the_claude_route() {
        // An open-source brain, or a harness acpmux does not admit.
        for h in ["openclaw", "gone"] {
            let r = route(&choice(Some(h), Some("some-model")), &inputs());
            assert_eq!((r.harness.as_str(), r.model), ("claude", haiku()), "{h}");
        }
    }

    #[test]
    fn a_set_compactor_harness_and_model_win() {
        let mut c = choice(Some("codex"), Some("gpt-6.1-sol"));
        c.compactor_harness = Some("claude".to_owned());
        c.compactor_model = Some("claude-sonnet-5-5".to_owned());
        let r = route(&c, &inputs());
        assert_eq!(
            (r.harness.as_str(), r.model.as_deref()),
            ("claude", Some("claude-sonnet-5-5"))
        );
        let env = RouteInputs {
            set_harness: Some("antigravity".to_owned()),
            set_model: Some("gemini-4-carbon".to_owned()),
            ..inputs()
        };
        let r = route(&c, &env);
        assert_eq!(
            (r.harness.as_str(), r.model.as_deref()),
            ("antigravity", Some("gemini-4-carbon"))
        );
    }

    #[test]
    fn a_set_compactor_harness_with_no_presets_compacts_on_the_claude_route() {
        // An open-source brain, or codex after its slot homes failed.
        let mut c = choice(Some("claude"), None);
        c.compactor_harness = Some("openclaw".to_owned());
        let r = route(&c, &inputs());
        assert_eq!((r.harness.as_str(), r.model), ("claude", haiku()));
        let mut no_codex = inputs();
        no_codex.followable.remove("codex");
        let r = route(&choice(Some("codex"), Some("gpt-6.1-sol")), &no_codex);
        assert_eq!((r.harness.as_str(), r.model), ("claude", haiku()));
    }

    #[test]
    fn a_claude_compactor_model_never_follows_the_turns_to_codex() {
        // engine.json's compactor_model with no compactor harness was for the
        // Claude route; a Codex Chief builds with its own model instead.
        let mut c = choice(Some("codex"), Some("gpt-6.1-sol"));
        c.compactor_model = Some("claude-haiku-4-5".to_owned());
        assert_eq!(route(&c, &inputs()).model.as_deref(), Some("gpt-6.1-sol"));
        c.harness = Some("claude".to_owned());
        assert_eq!(
            route(&c, &inputs()).model.as_deref(),
            Some("claude-haiku-4-5")
        );
    }

    /// A fake compactor that records the calls and ends it saw.
    struct Fake {
        name: String,
        seen: Arc<Mutex<Vec<String>>>,
    }

    impl CompactModel for Fake {
        fn call(&self, request: &CompactRequest, _: &[Followup]) -> Result<Reply, ModelError> {
            lock(&self.seen).push(format!("{} call {}", self.name, request.node.name()));
            Ok(Reply::text(self.name.clone()))
        }

        fn end(&self, request: &CompactRequest) {
            lock(&self.seen).push(format!("{} end {}", self.name, request.node.name()));
        }
    }

    fn request(node: NodeId) -> CompactRequest {
        CompactRequest {
            node,
            system: String::new(),
            context: String::new(),
            step: String::new(),
            cut: None,
            imported: false,
        }
    }

    #[test]
    fn each_node_runs_on_the_route_of_its_first_call_and_a_pick_moves_the_next() {
        let pick = Arc::new(Mutex::new(choice(None, None)));
        let seen = Arc::new(Mutex::new(Vec::new()));
        let builds = Arc::new(Mutex::new(0));
        let logs = Arc::new(Mutex::new(Vec::<String>::new()));
        let follower = {
            let pick = pick.clone();
            let seen = seen.clone();
            let builds = builds.clone();
            let logs = logs.clone();
            FollowingCompactor::new(
                Box::new(move || route(&lock(&pick), &inputs())),
                Box::new(move |r: &Route| {
                    *lock(&builds) += 1;
                    Arc::new(Fake {
                        name: r.harness.clone(),
                        seen: seen.clone(),
                    }) as Arc<dyn CompactModel>
                }),
                Arc::new(move |line: &str| lock(&logs).push(line.to_owned())),
            )
        };
        let (a, b, c) = (NodeId::new(0, 1), NodeId::new(0, 2), NodeId::new(0, 3));
        assert_eq!(follower.call(&request(a), &[]).unwrap().text, "claude");
        // The person picks Codex while node a is in its size loop.
        *lock(&pick) = choice(Some("codex"), Some("gpt-6.1-sol"));
        assert_eq!(follower.call(&request(a), &[]).unwrap().text, "claude");
        follower.end(&request(a));
        assert_eq!(follower.call(&request(b), &[]).unwrap().text, "codex");
        follower.end(&request(b));
        // Back to Claude: the first compactor is used again, not built again.
        *lock(&pick) = choice(Some("claude"), None);
        assert_eq!(follower.call(&request(c), &[]).unwrap().text, "claude");
        follower.end(&request(c));
        assert_eq!(*lock(&builds), 2);
        let (an, bn, cn) = (a.name(), b.name(), c.name());
        assert_eq!(
            *lock(&seen),
            vec![
                format!("claude call {an}"),
                format!("claude call {an}"),
                format!("claude end {an}"),
                format!("codex call {bn}"),
                format!("codex end {bn}"),
                format!("claude call {cn}"),
                format!("claude end {cn}"),
            ]
        );
        assert_eq!(
            *lock(&logs),
            vec![
                format!(
                    "compactor: follows the turns to claude ({})",
                    haiku().unwrap()
                ),
                "compactor: follows the turns to codex (gpt-6.1-sol)".to_owned(),
                format!(
                    "compactor: follows the turns to claude ({})",
                    haiku().unwrap()
                ),
            ]
        );
    }

    #[test]
    fn the_host_compactor_serves_its_own_route_with_no_build() {
        let seen = Arc::new(Mutex::new(Vec::new()));
        let host = Arc::new(Fake {
            name: "host".to_owned(),
            seen: seen.clone(),
        }) as Arc<dyn CompactModel>;
        let start = route(&choice(None, None), &inputs());
        let follower = FollowingCompactor::new(
            Box::new(move || route(&choice(None, None), &inputs())),
            Box::new(|_: &Route| panic!("the host's route is built already")),
            Arc::new(|_: &str| {}),
        )
        .with_built(start, host);
        assert_eq!(
            follower
                .call(&request(NodeId::new(0, 1)), &[])
                .unwrap()
                .text,
            "host"
        );
    }
}

#[cfg(test)]
mod slot_range_tests {
    use crate::acpmux::Family;
    use crate::compactor::{MAX_PRESET_SLOT, compactor_presets_at, compactor_slot_count};

    /// acpmux fills a compactor preset's isolated env only for
    /// `optchat-compact-<id>-slot-<k>` with k up to 63: every followed
    /// family's range keeps that name, and codex's homes follow its range.
    #[test]
    fn each_family_range_keeps_acpmuxs_built_in_slot_names() {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().join("home");
        let paths = crate::paths::Paths::new(&home);
        let id = crate::paths::home_id(&home);
        let count = compactor_slot_count();
        assert!(
            3 * count <= MAX_PRESET_SLOT + 1,
            "three families fit by default"
        );
        let codex = compactor_presets_at(&paths, &home, "codex", Family::Codex, count);
        assert_eq!(codex.len(), count);
        for (i, preset) in codex.iter().enumerate() {
            let k = count + i;
            assert_eq!(preset.name, format!("optchat-compact-{id}-slot-{k}"));
            let want = crate::codex_home::codex_slot_home(&paths.compactor_codex, k);
            assert_eq!(
                preset.env.get("CODEX_HOME"),
                Some(&want.display().to_string())
            );
        }
        let other = compactor_presets_at(&paths, &home, "antigravity", Family::Other, 2 * count);
        assert_eq!(
            other.first().map(|p| p.name.clone()),
            Some(format!("optchat-compact-{id}-slot-{}", 2 * count))
        );
        assert!(
            other
                .iter()
                .all(|p| p.harness == "antigravity" && p.args.is_empty())
        );
    }
}
