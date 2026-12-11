//! The model picker's one rule: the next pick, whole, for one change (Leo 2026-12-08: "i only
//! expect changes to be atomic."; "didnt i say we want only the account to change, and it'd just
//! inherit the exact same options?"). The picker, the composer and the switch store draw this
//! answer; none of them decides a model, family, level or account of its own.
//!
//! - **account**: the harness stays; the model, its family and the reasoning level stay when the
//!   new account offers that model. Else the nearest one it offers (the same family first, in the
//!   account's own order), with a reason the picker shows. An account whose models are not known
//!   yet keeps the pick: nothing changes without evidence.
//! - **harness**: the harness's last-used account comes with it (the picker draws that account,
//!   Leo: "the model picker mockup isn't reflecting that changing harnesses would also change your
//!   account"). Another route of the same family tab is an account move, so the model stays as on
//!   an account switch; another family takes the model last used on that harness, else its first.
//! - **family** (a rail tab): the harness last used under that tab, else its first route that can
//!   run, then as a harness switch.
//! - **model**: only a model the current account offers; the level stays when the model offers
//!   it, else the model's default, with a reason.
//! - **reasoning**: only a level the model offers.
//! - **place**: This Mac and Cloud each keep their own pick; the first move to a place starts from
//!   the current pick, checked against what that place offers.
//!
//! A harness that is missing or signed out is still picked (its verdict, `harness_health/verdict.rs`,
//! is the reason), so a first run with nothing installed and an installed-but-signed-out harness
//! draw exactly what will run once it is set up.
//!
//! Served as `_acpmux/pick/next` (`hub/pick_view.rs`); the hub keeps the [`Memory`], saved beside
//! its config so a daemon restart forgets nothing.

use crate::harness_health::verdict::Verdict;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// Where a chat runs: this Mac or Cloud. Each keeps its own pick.
#[derive(
    Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Default,
)]
#[serde(rename_all = "kebab-case")]
pub enum Place {
    #[default]
    ThisMac,
    Cloud,
}

/// What the picker shows: one value per field, all of it decided here.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct Pick {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub harness: Option<String>,
    /// The account (acpmux route) the harness runs on; None: the harness's own login.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account: Option<String>,
    /// The rail tab (model family) the harness sits under.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub family: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reasoning: Option<String>,
    #[serde(default)]
    pub place: Place,
}

/// One change the person made.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Change {
    Account {
        #[serde(default)]
        account: Option<String>,
    },
    Harness {
        harness: String,
    },
    Family {
        family: String,
    },
    Model {
        model: String,
    },
    Reasoning {
        reasoning: String,
    },
    Place {
        place: Place,
    },
}

/// A model an account offers.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct ModelOffer {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub family: Option<String>,
    /// Its reasoning levels; empty: it offers no choice.
    #[serde(default)]
    pub efforts: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_effort: Option<String>,
}

/// What one harness on one account offers at one place.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq, Default)]
#[serde(rename_all = "camelCase")]
pub struct RouteOffer {
    pub harness: String,
    /// None: the harness's own login, and the list any account of it inherits.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account: Option<String>,
    #[serde(default)]
    pub place: Place,
    /// The rail tab it sits under.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub family: Option<String>,
    /// None: not known yet (the account has not reported its models).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub models: Option<Vec<ModelOffer>>,
    /// The harness's detection verdict; None: not checked yet.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub verdict: Option<Verdict>,
}

/// The answer: the next pick, and why it is not exactly what was asked for, when it is not.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Outcome {
    pub pick: Pick,
    /// A stable code for the reason (`modelNotOffered`, `reasoningNotOffered`, `notInstalled`,
    /// `signedOut`, `noHarness`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
    /// The reason in one line, for the picker to show.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

impl Outcome {
    fn plain(pick: Pick) -> Self {
        Self { pick, code: None, reason: None }
    }
    fn why(pick: Pick, code: &str, reason: String) -> Self {
        Self { pick, code: Some(code.to_owned()), reason: Some(reason) }
    }
}

/// `_acpmux/pick/next`'s params.
#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct Request {
    #[serde(default)]
    pub current: Pick,
    pub change: Change,
    #[serde(default)]
    pub offers: Vec<RouteOffer>,
}

/// What the rule remembers across changes, per place.
#[derive(Clone, Debug, Default)]
pub struct Memory {
    /// The account last used on each harness.
    last_account: BTreeMap<(Place, String), Option<String>>,
    /// The model and level last used on each harness.
    last_model: BTreeMap<(Place, String), (String, Option<String>)>,
    /// The harness last used under each rail tab.
    last_harness: BTreeMap<(Place, String), String>,
    /// Each place's own pick.
    by_place: BTreeMap<Place, Pick>,
}

impl Memory {
    fn remember(&mut self, pick: &Pick) {
        let place = pick.place;
        if let Some(harness) = &pick.harness {
            self.last_account.insert((place, harness.clone()), pick.account.clone());
            if let Some(model) = &pick.model {
                self.last_model
                    .insert((place, harness.clone()), (model.clone(), pick.reasoning.clone()));
            }
            if let Some(family) = &pick.family {
                self.last_harness.insert((place, family.clone()), harness.clone());
            }
        }
        if *pick != Pick::default() || self.by_place.contains_key(&place) {
            self.by_place.insert(place, pick.clone());
        }
    }

    /// The account last used on `harness` at `place`.
    pub fn account_of(&self, place: Place, harness: &str) -> Option<String> {
        self.last_account.get(&(place, harness.to_owned())).cloned().flatten()
    }

    /// The memory as the hub saves it (`hub/pick_view.rs`): a restarted daemon still brings each
    /// harness back on its last account, model and level, and each tab and place on its own pick.
    pub fn to_saved(&self) -> Saved {
        Saved {
            accounts: self
                .last_account
                .iter()
                .map(|((p, h), a)| (*p, h.clone(), a.clone()))
                .collect(),
            models: self
                .last_model
                .iter()
                .map(|((p, h), (m, r))| (*p, h.clone(), m.clone(), r.clone()))
                .collect(),
            harnesses: self
                .last_harness
                .iter()
                .map(|((p, f), h)| (*p, f.clone(), h.clone()))
                .collect(),
            places: self.by_place.values().cloned().collect(),
        }
    }

    /// The memory a [`Saved`] holds.
    pub fn from_saved(saved: Saved) -> Self {
        Self {
            last_account: saved.accounts.into_iter().map(|(p, h, a)| ((p, h), a)).collect(),
            last_model: saved.models.into_iter().map(|(p, h, m, r)| ((p, h), (m, r))).collect(),
            last_harness: saved.harnesses.into_iter().map(|(p, f, h)| ((p, f), h)).collect(),
            by_place: saved.places.into_iter().map(|pick| (pick.place, pick)).collect(),
        }
    }
}

/// [`Memory`] as JSON: its maps as rows, since a JSON object's keys are strings, not pairs.
#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
pub struct Saved {
    #[serde(default)]
    pub accounts: Vec<(Place, String, Option<String>)>,
    #[serde(default)]
    pub models: Vec<(Place, String, String, Option<String>)>,
    #[serde(default)]
    pub harnesses: Vec<(Place, String, String)>,
    #[serde(default)]
    pub places: Vec<Pick>,
}

/// The next pick for `change` from `current`, given what each harness and account offers.
pub fn next(
    memory: &mut Memory,
    current: &Pick,
    change: &Change,
    offers: &[RouteOffer],
) -> Outcome {
    let mut current = current.clone();
    if current.family.is_none()
        && let Some(harness) = &current.harness
    {
        current.family = family_of(offers, harness, current.place);
    }
    memory.remember(&current);
    let outcome = match change {
        Change::Account { account } => on_account(&current, account.clone(), offers),
        Change::Harness { harness } => on_harness(memory, &current, harness, offers),
        Change::Family { family } => on_family(memory, &current, family, offers),
        Change::Model { model } => on_model(&current, model, offers),
        Change::Reasoning { reasoning } => on_reasoning(&current, reasoning, offers),
        Change::Place { place } => on_place(memory, &current, *place, offers),
    };
    memory.remember(&outcome.pick);
    outcome
}

/// The offer of `harness` on `account` at `place`: the account's own list, else the harness's.
fn route_of<'a>(
    offers: &'a [RouteOffer],
    harness: &str,
    account: Option<&str>,
    place: Place,
) -> Option<&'a RouteOffer> {
    let at = |r: &&RouteOffer| r.harness == harness && r.place == place;
    offers
        .iter()
        .filter(at)
        .find(|r| r.account.as_deref() == account)
        .or_else(|| offers.iter().filter(at).find(|r| r.account.is_none()))
        .or_else(|| offers.iter().find(at))
}

/// The models `harness` on `account` offers at `place`; None while not known.
fn models_of<'a>(
    offers: &'a [RouteOffer],
    harness: &str,
    account: Option<&str>,
    place: Place,
) -> Option<&'a [ModelOffer]> {
    let route = route_of(offers, harness, account, place)?;
    // An account's own list that is not known yet falls back to the harness's, which it inherits.
    route
        .models
        .as_deref()
        .or_else(|| route_of(offers, harness, None, place).and_then(|r| r.models.as_deref()))
}

fn family_of(offers: &[RouteOffer], harness: &str, place: Place) -> Option<String> {
    offers
        .iter()
        .filter(|r| r.harness == harness)
        .find(|r| r.place == place && r.family.is_some())
        .or_else(|| offers.iter().find(|r| r.harness == harness && r.family.is_some()))
        .and_then(|r| r.family.clone())
}

/// The family of model `id` as any offer names it.
fn model_family<'a>(offers: &'a [RouteOffer], id: &str) -> Option<&'a str> {
    offers
        .iter()
        .filter_map(|r| r.models.as_deref())
        .flatten()
        .find(|m| m.id == id)
        .and_then(|m| m.family.as_deref())
}

/// The level `model` runs at when `want` was asked for: `want` when offered, else the model's
/// default; the second value is true when that is not `want`.
fn level_for(model: &ModelOffer, want: Option<&str>) -> (Option<String>, bool) {
    if model.efforts.is_empty() {
        return (None, want.is_some());
    }
    if let Some(want) = want
        && model.efforts.iter().any(|e| e == want)
    {
        return (Some(want.to_owned()), false);
    }
    let fallback = model
        .default_effort
        .clone()
        .filter(|d| model.efforts.contains(d))
        .or_else(|| model.efforts.first().cloned());
    (fallback, want.is_some())
}

/// Settles `pick`'s model and level on `models`, wanting `want` and `level`: kept when offered,
/// else the nearest (same family first, in the list's order). `explain`: a change from what was
/// wanted gets a reason.
fn settle(
    mut pick: Pick,
    models: &[ModelOffer],
    want: Option<&str>,
    level: Option<&str>,
    offers: &[RouteOffer],
    explain: bool,
) -> Outcome {
    let Some(first) = models.first() else {
        pick.model = None;
        pick.reasoning = None;
        return match want {
            Some(want) if explain => Outcome::why(
                pick,
                "modelNotOffered",
                format!("{want} is not offered here, and nothing else is listed yet"),
            ),
            _ => Outcome::plain(pick),
        };
    };
    let kept = want.and_then(|w| models.iter().find(|m| m.id == w));
    let chosen = kept.unwrap_or_else(|| {
        let family = want.and_then(|w| model_family(offers, w));
        family.and_then(|f| models.iter().find(|m| m.family.as_deref() == Some(f))).unwrap_or(first)
    });
    let (reasoning, level_moved) = level_for(chosen, level);
    pick.model = Some(chosen.id.clone());
    pick.reasoning = reasoning.clone();
    match (kept, want) {
        (None, Some(want)) if explain => {
            let reason = format!("{want} is not offered on this account; using {}", chosen.id);
            Outcome::why(pick, "modelNotOffered", reason)
        }
        _ if explain && level_moved => {
            let asked = level.unwrap_or_default();
            let reason = match &reasoning {
                Some(used) => format!("{} has no {asked} reasoning; using {used}", chosen.id),
                None => format!("{} has no reasoning levels", chosen.id),
            };
            Outcome::why(pick, "reasoningNotOffered", reason)
        }
        _ => Outcome::plain(pick),
    }
}

fn on_account(current: &Pick, account: Option<String>, offers: &[RouteOffer]) -> Outcome {
    let mut pick = current.clone();
    pick.account = account;
    let Some(harness) = current.harness.clone() else {
        return Outcome::plain(pick);
    };
    // Only the account changes when its models are not known yet: no change without evidence.
    match models_of(offers, &harness, pick.account.as_deref(), pick.place) {
        None => Outcome::plain(pick),
        Some(models) => {
            let (want, level) = (current.model.clone(), current.reasoning.clone());
            settle(pick, models, want.as_deref(), level.as_deref(), offers, true)
        }
    }
}

fn on_harness(memory: &Memory, current: &Pick, harness: &str, offers: &[RouteOffer]) -> Outcome {
    let place = current.place;
    if current.harness.as_deref() == Some(harness) {
        return Outcome::plain(current.clone());
    }
    let account = memory.account_of(place, harness);
    let family = family_of(offers, harness, place);
    let route = route_of(offers, harness, account.as_deref(), place);
    let pick = Pick {
        harness: Some(harness.to_owned()),
        account: account.clone(),
        family: family.clone(),
        model: None,
        reasoning: None,
        place,
    };
    // Another route of the same tab is another account of that family: the model stays.
    let sibling = family.is_some() && family == current.family;
    let remembered = memory.last_model.get(&(place, harness.to_owned())).cloned();
    let (want, level) = if sibling {
        (current.model.clone(), current.reasoning.clone())
    } else {
        match remembered {
            Some((model, level)) => (Some(model), level.or_else(|| current.reasoning.clone())),
            None => (None, current.reasoning.clone()),
        }
    };
    let outcome = match models_of(offers, harness, account.as_deref(), place) {
        Some(models) => settle(
            pick,
            models,
            want.as_deref(),
            level.as_deref(),
            offers,
            sibling || want.is_some(),
        ),
        None => Outcome::plain(Pick { model: want, reasoning: level, ..pick }),
    };
    // A harness that cannot run yet is still picked; its verdict is the reason.
    let name = harness;
    match route.and_then(|r| r.verdict) {
        Some(Verdict::Missing) => Outcome::why(
            Pick { model: None, reasoning: None, ..outcome.pick },
            "notInstalled",
            format!("{name} is not installed on this Mac"),
        ),
        Some(Verdict::SignedOut) => {
            Outcome::why(outcome.pick, "signedOut", format!("{name} is signed out"))
        }
        _ => outcome,
    }
}

fn on_family(memory: &Memory, current: &Pick, family: &str, offers: &[RouteOffer]) -> Outcome {
    let place = current.place;
    if current.family.as_deref() == Some(family) && current.harness.is_some() {
        return Outcome::plain(current.clone());
    }
    let routes: Vec<&RouteOffer> =
        offers.iter().filter(|r| r.place == place && r.family.as_deref() == Some(family)).collect();
    let runs =
        |r: &&&RouteOffer| matches!(r.verdict, None | Some(Verdict::Ready | Verdict::NeedsUpdate));
    let remembered = memory
        .last_harness
        .get(&(place, family.to_owned()))
        .filter(|h| routes.iter().any(|r| &r.harness == *h))
        .cloned();
    let harness = remembered
        .or_else(|| routes.iter().find(runs).map(|r| r.harness.clone()))
        .or_else(|| routes.first().map(|r| r.harness.clone()));
    match harness {
        Some(harness) => on_harness(memory, current, &harness, offers),
        None => Outcome::why(
            Pick { family: Some(family.to_owned()), ..current.clone() },
            "noHarness",
            format!("no harness for {family} here"),
        ),
    }
}

fn on_model(current: &Pick, model: &str, offers: &[RouteOffer]) -> Outcome {
    let Some(harness) = current.harness.as_deref() else {
        return Outcome::plain(Pick { model: Some(model.to_owned()), ..current.clone() });
    };
    match models_of(offers, harness, current.account.as_deref(), current.place) {
        None => Outcome::plain(Pick { model: Some(model.to_owned()), ..current.clone() }),
        Some(models) => match models.iter().find(|m| m.id == model) {
            // A model this account does not offer is refused: the pick stays.
            None => Outcome::why(
                current.clone(),
                "modelNotOffered",
                format!("{model} is not offered on this account"),
            ),
            Some(_) => settle(
                current.clone(),
                models,
                Some(model),
                current.reasoning.as_deref(),
                offers,
                true,
            ),
        },
    }
}

fn on_reasoning(current: &Pick, reasoning: &str, offers: &[RouteOffer]) -> Outcome {
    let offered = current.harness.as_deref().zip(current.model.as_deref()).and_then(|(h, m)| {
        models_of(offers, h, current.account.as_deref(), current.place)
            .and_then(|models| models.iter().find(|o| o.id == m))
    });
    match offered {
        Some(model) if !model.efforts.iter().any(|e| e == reasoning) => Outcome::why(
            current.clone(),
            "reasoningNotOffered",
            format!("{} has no {reasoning} reasoning", model.id),
        ),
        _ => Outcome::plain(Pick { reasoning: Some(reasoning.to_owned()), ..current.clone() }),
    }
}

fn on_place(memory: &Memory, current: &Pick, place: Place, offers: &[RouteOffer]) -> Outcome {
    if current.place == place {
        return Outcome::plain(current.clone());
    }
    let target =
        memory.by_place.get(&place).cloned().unwrap_or_else(|| Pick { place, ..current.clone() });
    let Some(harness) = target.harness.clone() else {
        return Outcome::plain(target);
    };
    match models_of(offers, &harness, target.account.as_deref(), place) {
        None => Outcome::plain(target),
        Some(models) => {
            let (want, level) = (target.model.clone(), target.reasoning.clone());
            settle(target, models, want.as_deref(), level.as_deref(), offers, true)
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "pick_rule_tests.rs"]
mod tests;
