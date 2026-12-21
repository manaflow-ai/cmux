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
//! Image descriptions, the reaction classifier, and the nightly memory review
//! also follow the turns' harness through [`FollowingCompactor`]: a Claude
//! route keeps its Claude defaults (Haiku for compaction/reactions, Opus for
//! the nightly review), while Codex and other harnesses run on their own
//! model/default with no Claude-only models or env.

use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use optchat_host::{CompactModel, CompactRequest, Followup, ModelError, NodeId, Reply};

use crate::acpmux::Family;
use crate::engine::EngineChoice;

/// A compactor and its warm sessions keep the model and service tier they started with.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Route {
    pub harness: String,
    pub family: Family,
    pub model: Option<String>,
    pub fast: bool,
}

impl Route {
    /// A summary-only model (saved or in the environment) cannot choose
    /// the provider of a Pi review. The startup default belongs only
    /// to the startup harness, as in Brain::resolve_engine.
    pub(crate) fn use_pi_turn(
        &mut self,
        choice: &EngineChoice,
        default_harness: &str,
        default_model: Option<&str>,
    ) {
        if self.harness == "pi" {
            self.model = if choice.harness.as_deref().unwrap_or(default_harness) == "pi" {
                choice.model.clone().or_else(|| {
                    default_model
                        .filter(|_| default_harness == "pi")
                        .map(str::to_owned)
                })
            } else {
                None
            };
        }
    }
}

/// What a route is chosen from, besides engine.json.
#[derive(Clone, Debug, Default)]
pub struct RouteInputs {
    /// `OPTCHAT_COMPACTOR_HARNESS`: the compactor's harness, always.
    pub set_harness: Option<String>,
    /// `OPTCHAT_COMPACTOR_MODEL`: the compactor's model, always.
    pub set_model: Option<String>,
    /// An explicit host speed overrides a saved choice at every route change.
    pub set_speed: Option<String>,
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
    fn fast(&self, family: Family, saved: Option<&str>) -> bool {
        family == Family::Codex && crate::engine::is_fast(self.set_speed.as_deref().or(saved))
    }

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
    // A direct choice names the account file. Keep that identity even if
    // its harness disappeared on restart, so for_node can refuse the call.
    if inputs.set_harness.is_none()
        && inputs.set_model.is_none()
        && let Some(model) = choice.compactor_model.as_deref()
        && model.starts_with("direct:morph-ultra/")
        && let Some(harness) = &choice.compactor_harness
    {
        return Route {
            harness: harness.clone(),
            family: inputs.family(harness),
            model: Some(model.to_owned()),
            fast: false,
        };
    }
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
    let sanitize = |m: Option<String>| crate::compactor::sanitize_model_for_family(family, m);
    let model = sanitize(inputs.set_model.clone())
        .or_else(|| {
            (set.is_some() || claude)
                .then(|| sanitize(choice.compactor_model.clone()))
                .flatten()
        })
        .or_else(|| crate::compactor::compactor_model_for(family))
        .or_else(|| {
            (harness == turn)
                .then(|| sanitize(choice.model.clone()))
                .flatten()
        });
    Route {
        harness,
        family,
        model,
        fast: inputs.fast(family, choice.compactor_speed.as_deref()),
    }
}

/// One route's compactor backend: compacts memory nodes, describes turn
/// images, and runs one-shot classifier/review prompts on its deny-all
/// sessions.
pub trait RouteCompactor:
    CompactModel + crate::brain::images::Describe + crate::brain::ReactionJudge
{
}

impl<T> RouteCompactor for T where
    T: CompactModel + crate::brain::images::Describe + crate::brain::ReactionJudge
{
}

pub type Pick = Box<dyn Fn() -> Route + Send + Sync>;
pub type Build = Box<dyn Fn(&Route) -> Arc<dyn RouteCompactor> + Send + Sync>;

/// The compactor that follows the turns' harness: each node, image
/// description, reaction classification, and nightly memory review runs on the
/// compactor of the route `pick` gives at its first call.
pub struct FollowingCompactor {
    pick: Pick,
    auxiliary: Option<Pick>,
    review: Option<Pick>,
    build: Build,
    inputs: Option<RouteInputs>,
    built: Mutex<Vec<(Route, Arc<dyn RouteCompactor>)>>,
    nodes: Mutex<HashMap<NodeId, Arc<dyn RouteCompactor>>>,
    last: Mutex<Option<Route>>,
    log: crate::compactor::Log,
}

impl FollowingCompactor {
    pub fn new(pick: Pick, build: Build, log: crate::compactor::Log) -> FollowingCompactor {
        FollowingCompactor {
            pick,
            auxiliary: None,
            review: None,
            build,
            inputs: None,
            built: Mutex::new(Vec::new()),
            nodes: Mutex::new(HashMap::new()),
            last: Mutex::new(None),
            log,
        }
    }

    /// `pick` reading engine.json at `engine` for each call.
    pub fn from_engine(
        engine: PathBuf,
        inputs: RouteInputs,
        build: Build,
        log: crate::compactor::Log,
    ) -> FollowingCompactor {
        Self::from_engine_with_default(engine, inputs, None, build, log)
    }

    pub(crate) fn from_engine_with_default(
        engine: PathBuf,
        inputs: RouteInputs,
        turn_model: Option<String>,
        build: Build,
        log: crate::compactor::Log,
    ) -> FollowingCompactor {
        let saved_inputs = inputs.clone();
        let auxiliary_engine = engine.clone();
        let review_engine = engine.clone();
        let pick: Pick = Box::new(move || route(&crate::engine::load(&engine), &inputs));
        let mut following = FollowingCompactor::new(pick, build, log);
        let auxiliary_inputs = saved_inputs.clone();
        following.auxiliary = Some(Box::new(move || {
            let mut choice = crate::engine::load(&auxiliary_engine);
            choice.compactor_harness = None;
            choice.compactor_model = None;
            choice.compactor_speed = None;
            route(&choice, &auxiliary_inputs)
        }));
        let review_inputs = saved_inputs.clone();
        following.review = Some(Box::new(move || {
            let mut choice = crate::engine::load(&review_engine);
            choice.compactor_harness = None;
            choice.compactor_model = None;
            choice.compactor_speed = None;
            let mut active = route(&choice, &review_inputs);
            active.use_pi_turn(&choice, &review_inputs.turn, turn_model.as_deref());
            active
        }));
        following.inputs = Some(saved_inputs);
        following
    }

    /// Takes `compactor` as the one `route` builds with (the host's own).
    pub fn with_built(
        self,
        route: Route,
        compactor: Arc<dyn RouteCompactor>,
    ) -> FollowingCompactor {
        lock(&self.built).push((route.clone(), compactor));
        *lock(&self.last) = Some(route);
        self
    }

    /// The route the next call runs on.
    pub fn route(&self) -> Route {
        (self.pick)()
    }

    /// Picking a text summarizer is not consent to send attachments,
    /// reactions or the nightly review to that provider.
    pub(crate) fn auxiliary_route(&self) -> Route {
        self.auxiliary.as_ref().unwrap_or(&self.pick)()
    }

    pub(crate) fn review_route(&self) -> Route {
        self.review
            .as_ref()
            .map_or_else(|| self.auxiliary_route(), |pick| pick())
    }

    /// Only offer a writable choice when the host has prepared its slots
    /// and no environment setting overrides the person's selection.
    pub(crate) fn selectable_harnesses(&self) -> Option<Vec<String>> {
        self.inputs
            .as_ref()
            .filter(|i| i.set_model.is_none() && i.set_harness.is_none())
            .map(|i| i.followable.keys().cloned().collect())
    }

    /// The cached or newly built compactor for `route`.
    fn for_route(&self, route: &Route) -> Arc<dyn RouteCompactor> {
        let mut built = lock(&self.built);
        match built.iter().find(|(r, _)| r == route) {
            Some((_, model)) => model.clone(),
            None => {
                let model = (self.build)(route);
                built.push((route.clone(), model.clone()));
                model
            }
        }
    }

    /// The compactor for `route`, logging once when the active route changes.
    fn for_route_logged(&self, route: &Route) -> Arc<dyn RouteCompactor> {
        let model = self.for_route(route);
        {
            let mut last = lock(&self.last);
            if last.as_ref() != Some(route) {
                (self.log)(&format!(
                    "compactor: follows the turns to {} ({})",
                    route.harness,
                    route
                        .model
                        .as_deref()
                        .unwrap_or("the harness's default model")
                ));
                *last = Some(route.clone());
            }
        }
        model
    }

    /// Each node stays on the route of its first call, including followups.
    fn for_node(&self, node: NodeId) -> Result<Arc<dyn RouteCompactor>, ModelError> {
        if let Some(model) = lock(&self.nodes).get(&node) {
            return Ok(model.clone());
        }
        let route = self.route();
        if route
            .model
            .as_deref()
            .is_some_and(|m| m.starts_with("direct:morph-ultra/"))
            && self
                .inputs
                .as_ref()
                .is_some_and(|i| !i.followable.contains_key(&route.harness))
        {
            return Err(ModelError::setup(
                "The selected Morph Ultra API profile is unavailable. Check the memory summary model.",
            ));
        }
        let model = self.for_route_logged(&route);
        lock(&self.nodes).insert(node, model.clone());
        Ok(model)
    }
}

impl crate::brain::images::Describe for FollowingCompactor {
    fn describe(&self, blocks: Vec<serde_json::Value>) -> Result<String, String> {
        self.for_route(&self.auxiliary_route()).describe(blocks)
    }
}

impl crate::brain::ReactionJudge for FollowingCompactor {
    fn judge(&self, ask: &crate::brain::reaction_wake::JudgeAsk) -> Result<String, String> {
        self.judge_priced(ask).map(|(t, _)| t)
    }

    fn judge_priced(
        &self,
        ask: &crate::brain::reaction_wake::JudgeAsk,
    ) -> Result<(String, Option<f64>), String> {
        self.judge_for(ask, crate::brain::reaction_wake::JudgePurpose::Reaction)
    }

    fn review_if_current(
        &self,
        ask: &crate::brain::reaction_wake::JudgeAsk,
        account: &crate::compactor::ReviewAccount,
        current: &dyn Fn() -> bool,
    ) -> Result<(String, Option<f64>), String> {
        let active = self.review_route();
        if !ask.pi_text_review()
            || active.harness != "pi"
            || active.family != Family::Other
            || ask.effort.is_some()
            || !current()
        {
            return Err("Pi memory review route changed or unavailable.".into());
        }
        let mut review = active.clone();
        review.model = ask.model.clone();
        review.fast = false;
        self.for_route(&review)
            .review_if_current(ask, account, &|| self.review_route() == active && current())
    }

    fn judge_for(
        &self,
        ask: &crate::brain::reaction_wake::JudgeAsk,
        purpose: crate::brain::reaction_wake::JudgePurpose,
    ) -> Result<(String, Option<f64>), String> {
        use crate::brain::reaction_wake::JudgePurpose;
        if matches!(purpose, JudgePurpose::MemoryReview) && ask.pi_text_review() {
            return self.review_if_current(
                ask,
                &crate::compactor::ReviewAccount::default(),
                &|| true,
            );
        }
        let direct = ask
            .model
            .as_deref()
            .and_then(|name| name.strip_prefix("direct:"));
        if direct.is_some() {
            return Err(
                "A direct memory review requires the active Pi Morph Ultra profile.".into(),
            );
        }
        let (route, model) = match ask.harness.as_deref() {
            Some(h) => {
                let current = self.auxiliary_route();
                if h == current.harness {
                    let backend = self.for_route(&current);
                    (current, backend)
                } else if let Some(inputs) = &self.inputs {
                    let Some(&family) = inputs.followable.get(h) else {
                        return Err(format!(
                            "harness {h} cannot run deny-all classifier/review sessions; pick a followable harness or leave it unset"
                        ));
                    };
                    let explicit = Route {
                        harness: h.to_owned(),
                        family,
                        model: crate::compactor::compactor_model_for(family),
                        fast: inputs.fast(family, None),
                    };
                    let backend = self.for_route(&explicit);
                    (explicit, backend)
                } else {
                    let backend = self.for_route(&current);
                    (current, backend)
                }
            }
            None => {
                let route = self.auxiliary_route();
                let model = self.for_route(&route);
                (route, model)
            }
        };
        let sanitized = crate::brain::reaction_wake::JudgeAsk {
            harness: ask.harness.clone(),
            model: crate::compactor::sanitize_model_for_family(route.family, ask.model.clone()),
            effort: ask.effort.clone(),
            prompt: ask.prompt.clone(),
        };
        model.judge_for(&sanitized, purpose)
    }
}

impl CompactModel for FollowingCompactor {
    fn call(&self, request: &CompactRequest, followups: &[Followup]) -> Result<Reply, ModelError> {
        self.for_node(request.node)?.call(request, followups)
    }

    fn call_started(
        &self,
        request: &CompactRequest,
        followups: &[Followup],
        started: &dyn Fn(),
    ) -> Result<Reply, ModelError> {
        self.for_node(request.node)?
            .call_started(request, followups, started)
    }

    fn route_changed(&self) {
        // Do not hold the cache lock while waking admission waiters.
        let current = self.route();
        let previous: Vec<_> = lock(&self.built)
            .iter()
            .filter(|(route, _)| *route != current)
            .map(|(_, model)| model.clone())
            .collect();
        for model in previous {
            model.route_changed();
        }
    }

    fn end(&self, request: &CompactRequest) {
        let taken = lock(&self.nodes).remove(&request.node);
        if let Some(model) = taken {
            model.end(request);
        }
    }
}

/// Guards a Claude-only refusal fallback model so it only runs when the
/// follower's active route is `Family::Claude` (never invoking Claude for a
/// refused Codex/Antigravity node).
pub struct ClaudeOnlyFallback {
    follower: Arc<FollowingCompactor>,
    inner: Arc<dyn CompactModel>,
}

impl ClaudeOnlyFallback {
    pub fn new(follower: Arc<FollowingCompactor>, inner: Arc<dyn CompactModel>) -> Self {
        Self { follower, inner }
    }
}

impl CompactModel for ClaudeOnlyFallback {
    fn call(&self, request: &CompactRequest, followups: &[Followup]) -> Result<Reply, ModelError> {
        if self.follower.route().family != Family::Claude {
            return Err(ModelError::refusal("refusal fallback is Claude-only"));
        }
        self.inner.call(request, followups)
    }

    fn call_started(
        &self,
        request: &CompactRequest,
        followups: &[Followup],
        started: &dyn Fn(),
    ) -> Result<Reply, ModelError> {
        if self.follower.route().family != Family::Claude {
            return Err(ModelError::refusal("refusal fallback is Claude-only"));
        }
        self.inner.call_started(request, followups, started)
    }

    fn end(&self, request: &CompactRequest) {
        self.inner.end(request);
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
    fn resetting_the_summary_speed_releases_a_fast_codex_route() {
        let inputs = inputs();
        let mut selected = choice(Some("codex"), Some("gpt-6-sol"));
        let ordinary = route(&selected, &inputs);
        selected.compactor_speed = Some("fast".into());
        let fast = route(&selected, &inputs);
        assert_ne!(ordinary, fast);
        selected.compactor_speed = None;
        assert_eq!(route(&selected, &inputs), ordinary);
        assert!(fast.fast && !ordinary.fast);
        let forced = RouteInputs {
            set_speed: Some("fast".into()),
            ..inputs
        };
        assert_eq!(route(&selected, &forced), fast);
        assert!(!route(&choice(Some("claude"), None), &forced).fast);
    }

    #[test]
    fn an_api_only_summary_choice_does_not_start_an_agent_probe_after_restart() {
        for agent in ["pi", "opencode"] {
            let mut selected = choice(Some("codex"), None);
            selected.compactor_harness = Some(agent.into());
            selected.compactor_model = Some("direct:morph-ultra/morph-kimik31".into());
            let probes = |chat, sub| {
                crate::host::probe_harnesses(chat, None, sub, &selected)
                    .split(',')
                    .any(|h| h == agent)
            };
            assert!(!probes(None, None));
            assert!(probes(Some(agent), None));
            assert!(probes(None, Some(agent)));
            selected.compactor_model = None;
            let asked = crate::host::probe_harnesses(None, None, None, &selected);
            assert!(asked.split(',').any(|h| h == agent));
        }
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

    impl crate::brain::images::Describe for Fake {
        fn describe(&self, _blocks: Vec<serde_json::Value>) -> Result<String, String> {
            lock(&self.seen).push(format!("{} describe", self.name));
            Ok(format!("described by {}", self.name))
        }
    }

    impl crate::brain::ReactionJudge for Fake {
        fn judge(&self, ask: &crate::brain::reaction_wake::JudgeAsk) -> Result<String, String> {
            lock(&self.seen).push(format!(
                "{} judge model={:?}",
                self.name,
                ask.model.as_deref()
            ));
            Ok(format!("SKIP: {}", self.name))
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
                    }) as Arc<dyn RouteCompactor>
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
        }) as Arc<dyn RouteCompactor>;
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

    #[test]
    fn a_missing_direct_provider_never_sends_summaries_to_the_chat_account() {
        for harness in ["pi", "opencode"] {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join("engine.json");
            let mut settings = choice(Some("codex"), Some("chat"));
            settings.compactor_harness = Some(harness.into());
            settings.compactor_model = Some("direct:morph-ultra/morph-kimik31".into());
            crate::engine::save(&path, &settings).unwrap();
            let follower = FollowingCompactor::from_engine(
                path,
                inputs(),
                Box::new(|r| {
                    Arc::new(Fake {
                        name: r.harness.clone(),
                        seen: Arc::default(),
                    })
                }),
                Arc::new(|_| {}),
            );
            let result = follower.call(&request(NodeId::new(0, 1)), &[]);
            assert!(matches!(result, Err(error) if error.setup));
            assert_eq!(follower.route().harness, harness);
            assert_eq!(follower.route().model, settings.compactor_model);
            assert_eq!(follower.auxiliary_route().harness, "codex");
        }
    }

    #[test]
    fn pi_review_follows_only_the_turn_default_and_never_the_summary_environment() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("engine.json");
        let mut inputs = inputs();
        inputs.followable.insert("pi".into(), Family::Other);
        inputs.turn = "pi".to_owned();
        inputs.set_model = Some("morph-ultra/morph-kimik31".into());
        let follower = FollowingCompactor::from_engine_with_default(
            path.clone(),
            inputs,
            Some("morph-ultra/morph-dsv41flash".into()),
            Box::new(|_| unreachable!()),
            Arc::new(|_| {}),
        );
        assert_eq!(
            follower.review_route().model.as_deref(),
            Some("morph-ultra/morph-dsv41flash")
        );
        assert_eq!(
            follower.route().model.as_deref(),
            Some("morph-ultra/morph-kimik31")
        );
        let turn = choice(Some("pi"), Some("another/model"));
        crate::engine::save(&path, &turn).unwrap();
        let mut active = follower.review_route();
        assert_eq!(active.model.as_deref(), Some("another/model"));
        active.use_pi_turn(&choice(Some("pi"), None), "codex", Some("wrong"));
        assert_eq!(active.model, None);
        active.use_pi_turn(
            &choice(Some("codex"), Some("wrong")),
            "pi",
            Some("also wrong"),
        );
        assert_eq!(active.model, None);
    }

    #[test]
    fn pi_review_only_uses_a_direct_override_from_the_review_itself() {
        use crate::brain::ReactionJudge;
        use crate::brain::reaction_wake::{JudgeAsk, JudgePurpose};
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("engine.json");
        let mut settings = choice(Some("pi"), Some("morph-ultra/morph-dsv41flash"));
        settings.compactor_harness = Some("opencode".into());
        settings.compactor_model = Some("direct:morph-ultra/morph-kimik31".into());
        crate::engine::save(&path, &settings).unwrap();
        let mut inputs = inputs();
        inputs.followable.insert("pi".into(), Family::Other);
        let follower = FollowingCompactor::from_engine(
            path.clone(),
            inputs,
            Box::new(|r| {
                Arc::new(Fake {
                    name: format!("{} {}", r.harness, r.model.as_deref().unwrap_or("")),
                    seen: Arc::default(),
                })
            }),
            Arc::new(|_| {}),
        );
        let mut ask = JudgeAsk {
            harness: Some("pi".into()),
            model: settings.model.clone(),
            effort: None,
            prompt: "review".into(),
        };
        let review = |ask: &JudgeAsk| follower.judge_for(ask, JudgePurpose::MemoryReview);
        assert_eq!(
            review(&ask).unwrap().0,
            "SKIP: pi morph-ultra/morph-dsv41flash"
        );
        ask.model = Some("morph-ultra/morph-kimik31".into());
        assert_eq!(
            review(&ask).unwrap().0,
            "SKIP: pi morph-ultra/morph-kimik31"
        );
        ask.model = Some("direct:morph-ultra/morph-dsv41flash".into());
        assert_eq!(
            review(&ask).unwrap().0,
            "SKIP: pi direct:morph-ultra/morph-dsv41flash"
        );
        assert!(follower.judge(&ask).is_err());
        settings.harness = Some("codex".into());
        settings.model = Some("chat".into());
        crate::engine::save(&path, &settings).unwrap();
        assert!(
            review(&ask).is_err(),
            "old direct review after a harness switch"
        );
        ask.harness = Some("codex".into());
        assert!(review(&ask).is_err(), "a Pi API selector reached Codex");
    }

    #[test]
    fn a_memory_pick_does_not_send_attachments_or_reactions_to_the_summary_provider() {
        use crate::brain::ReactionJudge;
        use crate::brain::images::Describe;
        use crate::brain::reaction_wake::JudgeAsk;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("engine.json");
        let mut settings = choice(Some("codex"), Some("chat"));
        settings.compactor_harness = Some("pi".into());
        settings.compactor_model = Some("morph-ultra/morph-kimik31".into());
        crate::engine::save(&path, &settings).unwrap();
        let mut inputs = inputs();
        inputs.followable.insert("pi".into(), Family::Other);
        let expected_fallback = inputs.claude.clone();
        let follower = FollowingCompactor::from_engine(
            path.clone(),
            inputs,
            Box::new(|r| {
                Arc::new(Fake {
                    name: r.harness.clone(),
                    seen: Arc::default(),
                })
            }),
            Arc::new(|_| {}),
        );
        assert_eq!(follower.route().harness, "pi");
        assert_eq!(follower.route().model, settings.compactor_model);
        assert_eq!(follower.describe(vec![]).unwrap(), "described by codex");
        let answer = follower
            .judge(&JudgeAsk {
                harness: None,
                model: None,
                effort: None,
                prompt: "reaction".into(),
            })
            .unwrap();
        assert_eq!(answer, "SKIP: codex");
        // Restart with a turn backend without deny-all presets. A saved
        // memory route must never become the default auxiliary route.
        settings.harness = Some("openclaw".into());
        crate::engine::save(&path, &settings).unwrap();
        assert_eq!(follower.route().harness, "pi");
        assert_eq!(follower.auxiliary_route().harness, expected_fallback);
        settings.compactor_harness = None;
        settings.compactor_model = None;
        crate::engine::save(&path, &settings).unwrap();
        assert_eq!(follower.route(), follower.auxiliary_route());
        settings.harness = Some("codex".into());
        crate::engine::save(&path, &settings).unwrap();
        assert_eq!(follower.route().harness, "codex");
        assert_eq!(follower.route().model.as_deref(), Some("chat"));
    }

    #[test]
    fn describe_and_reaction_judge_follow_active_harness_and_strip_claude_models() {
        use crate::brain::ReactionJudge;
        use crate::brain::images::Describe;
        use crate::brain::reaction_wake::JudgeAsk;

        let pick = Arc::new(Mutex::new(choice(Some("antigravity"), None)));
        let seen = Arc::new(Mutex::new(Vec::new()));
        let follower = {
            let pick = pick.clone();
            let seen = seen.clone();
            let mut f = FollowingCompactor::new(
                Box::new(move || route(&lock(&pick), &inputs())),
                Box::new(move |r: &Route| {
                    Arc::new(Fake {
                        name: r.harness.clone(),
                        seen: seen.clone(),
                    }) as Arc<dyn RouteCompactor>
                }),
                Arc::new(|_: &str| {}),
            );
            f.inputs = Some(inputs());
            f
        };

        assert_eq!(
            follower.describe(vec![]).unwrap(),
            "described by antigravity"
        );
        // Even if a caller passes a Claude-only model, FollowingCompactor strips it on non-Claude.
        let ans = follower
            .judge_priced(&JudgeAsk {
                harness: None,
                model: Some("claude-haiku-5-5".to_owned()),
                effort: None,
                prompt: "p".to_owned(),
            })
            .unwrap();
        assert_eq!(ans.0, "SKIP: antigravity");

        // Switch active harness to Codex with a Codex model: describe & judge move to Codex.
        *lock(&pick) = choice(Some("codex"), Some("gpt-6.1-sol"));
        assert_eq!(follower.describe(vec![]).unwrap(), "described by codex");
        let ans = follower
            .judge_priced(&JudgeAsk {
                harness: None,
                model: Some("gpt-5.5-mini".to_owned()),
                effort: Some("low".to_owned()),
                prompt: "p".to_owned(),
            })
            .unwrap();
        assert_eq!(ans.0, "SKIP: codex");

        // Explicit cross-family harness routes to that harness's backend.
        let ans = follower
            .judge_priced(&JudgeAsk {
                harness: Some("claude-sr".to_owned()),
                model: Some("claude-haiku-5-5".to_owned()),
                effort: None,
                prompt: "p".to_owned(),
            })
            .unwrap();
        assert_eq!(ans.0, "SKIP: claude-sr");

        // Unfollowable open-source brain (e.g. openclaw) is refused rather than
        // hijacking antigravity's Family::Other compactor slot preset.
        let refused = follower
            .judge_priced(&JudgeAsk {
                harness: Some("openclaw".to_owned()),
                model: None,
                effort: None,
                prompt: "p".to_owned(),
            })
            .expect_err("openclaw must not run on deny-all compactor slots");
        assert!(refused.contains("openclaw"), "{refused}");

        assert_eq!(
            *lock(&seen),
            vec![
                "antigravity describe".to_owned(),
                "antigravity judge model=None".to_owned(),
                "codex describe".to_owned(),
                "codex judge model=Some(\"gpt-5.5-mini\")".to_owned(),
                "claude-sr judge model=Some(\"claude-haiku-5-5\")".to_owned(),
            ]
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
        for preset in &other {
            assert_eq!(
                preset.env.get("ACPMUX_AGENT_TOOLS").map(String::as_str),
                Some("0")
            );
            assert!(
                !preset.env.contains_key("CLAUDE_CODE_DISABLE_AUTO_MEMORY")
                    && !preset.env.contains_key("SUBROUTER_SESSION_KEY")
                    && !preset
                        .env
                        .contains_key(crate::session_dir::AUTO_MODE_SERVER_ENV),
                "Family::Other compactor preset must not carry Claude-only env vars: {:?}",
                preset.env
            );
        }
    }
}
