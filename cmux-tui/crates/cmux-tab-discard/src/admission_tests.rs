//! The admission rules' tests: every branch the app's `BrowserHibernation` took in Swift (`replan`,
//! `hoverLeft`, `discardCheck`, `mayFreeze`, `mayPrewarmRestore`, `hibernateNow`, the due cause,
//! the deadline, the memory sample), then the ops over JSON in the app's shapes.

use crate::admission::{
    AGENT_GRACE, Admission, DiscardFacts, FreezeFacts, Gates, HOVER_GRACE, HibernateNowFacts,
    Hover, HoverLeft, KEPT_BACKOFF, Keep, MEMORY_MAX_AGE, PageFacts, PrewarmFacts, Step, admit,
    deadline_ms, discard_check, due_cause, hibernate_now_refusal, hover_left, may_freeze,
    may_prewarm_restore, measures_memory,
};
use crate::ops::TabDiscard;
use serde_json::json;

const ON: Gates = Gates { enabled: true, discards_automatically: true };
const FREEZE_ONLY: Gates = Gates { enabled: true, discards_automatically: false };
const OFF: Gates = Gates { enabled: false, discards_automatically: false };

fn hidden(key: &str) -> PageFacts {
    PageFacts { key: key.to_owned(), hidden_for: Some(120.0), ..PageFacts::default() }
}

fn hovered(seconds: f64) -> Hover {
    Hover { hovered_for: Some(seconds), budget_pages: 3 }
}

fn one(gates: Gates, page: PageFacts) -> (Admission, Option<f64>) {
    let out = admit(gates, &[page]);
    (out.pages.into_iter().next().expect("one page"), out.grace_ends)
}

// MARK: hover_left

#[test]
fn hover_left_counts_down_the_grace_and_forgets_an_ended_or_unbudgeted_hover() {
    assert_eq!(hover_left(Hover::default()), HoverLeft { left: None, forget: false });
    assert_eq!(
        hover_left(hovered(10.0)),
        HoverLeft { left: Some(HOVER_GRACE - 10.0), forget: false }
    );
    assert_eq!(hover_left(hovered(HOVER_GRACE)), HoverLeft { left: None, forget: true });
    let no_budget = Hover { hovered_for: Some(1.0), budget_pages: 0 };
    assert_eq!(hover_left(no_budget), HoverLeft { left: None, forget: true });
}

// MARK: admit

#[test]
fn a_probing_page_or_one_without_a_hidden_clock_is_skipped_untouched() {
    let probing = PageFacts { probing: true, neighbor: true, ..hidden("a") };
    let (a, ends) = one(ON, probing);
    assert_eq!((a.step, a.set_exemption, a.clear_exemption), (Step::Skip, None, false));
    assert_eq!(ends, None);
    let (b, _) = one(ON, PageFacts { hidden_for: None, ..hidden("b") });
    assert_eq!(b.step, Step::Skip);
}

#[test]
fn a_neighbor_stays_awake_and_its_hover_is_not_looked_at() {
    let page = PageFacts { neighbor: true, hover: hovered(HOVER_GRACE + 5.0), ..hidden("a") };
    let (a, ends) = one(ON, page);
    assert_eq!((a.step, a.set_exemption), (Step::Exempt, Some(Keep::Neighbor)));
    assert!(!a.forget_hover, "the neighbor check comes first");
    assert_eq!(ends, None);
}

#[test]
fn a_hovered_page_stays_awake_until_its_grace_ends_and_the_soonest_grace_is_the_deadline() {
    let out = admit(
        ON,
        &[
            PageFacts { hover: hovered(5.0), ..hidden("a") },
            PageFacts { hover: hovered(20.0), ..hidden("b") },
        ],
    );
    assert!(
        out.pages.iter().all(|p| p.step == Step::Exempt && p.set_exemption == Some(Keep::Neighbor))
    );
    assert_eq!(out.grace_ends, Some(HOVER_GRACE - 20.0));
}

#[test]
fn an_ended_hover_is_forgotten_and_its_neighbor_exemption_cleared() {
    let page = PageFacts {
        hover: hovered(HOVER_GRACE + 1.0),
        exemption: Some("neighbor".into()),
        ..hidden("a")
    };
    let (a, _) = one(ON, page);
    assert_eq!(a.step, Step::Consider);
    assert!(a.forget_hover && a.clear_exemption);
}

#[test]
fn another_exemption_is_left_for_the_plan() {
    let (a, _) = one(ON, PageFacts { exemption: Some("audio".into()), ..hidden("a") });
    assert_eq!(a.step, Step::Consider);
    assert!(!a.clear_exemption);
}

#[test]
fn an_agents_page_stays_awake_within_the_agent_grace_while_the_setting_is_on() {
    let page =
        PageFacts { agent_used_for: Some(10.0), exemption: Some("neighbor".into()), ..hidden("a") };
    let (a, ends) = one(ON, page);
    assert_eq!((a.step, a.set_exemption), (Step::Exempt, Some(Keep::AgentDriving)));
    assert!(!a.clear_exemption, "the agent exemption replaces the neighbor one");
    assert_eq!(ends, Some(AGENT_GRACE - 10.0));
}

#[test]
fn the_agent_grace_ends_when_it_runs_out_or_the_setting_is_off() {
    for (gates, used) in [(ON, AGENT_GRACE), (OFF, 1.0)] {
        let page = PageFacts {
            agent_used_for: Some(used),
            exemption: Some("agent_driving".into()),
            ..hidden("a")
        };
        let (a, ends) = one(gates, page);
        assert_eq!(a.step, Step::Consider);
        assert!(a.forget_agent_use && a.clear_exemption);
        assert_eq!(ends, None);
    }
    // An ended grace with another exemption: the call is forgotten, the exemption stays.
    let page = PageFacts {
        agent_used_for: Some(AGENT_GRACE + 1.0),
        exemption: Some("pinned".into()),
        ..hidden("a")
    };
    let (a, _) = one(ON, page);
    assert!(a.forget_agent_use && !a.clear_exemption);
}

#[test]
fn a_discard_may_go_without_a_lease_while_the_setting_discards_or_its_workspace_hibernates() {
    assert!(one(ON, hidden("a")).0.may_discard);
    assert!(!one(ON, PageFacts { leased: true, ..hidden("a") }).0.may_discard);
    assert!(!one(FREEZE_ONLY, hidden("a")).0.may_discard);
    assert!(one(FREEZE_ONLY, PageFacts { workspace_due: true, ..hidden("a") }).0.may_discard);
    assert!(!one(OFF, PageFacts { workspace_due: true, ..hidden("a") }).0.may_discard);
}

#[test]
fn a_page_its_probe_kept_lately_ranks_as_recently_kept_and_an_old_keep_is_forgotten() {
    let (fresh, _) = one(ON, PageFacts { kept_for: Some(KEPT_BACKOFF - 1.0), ..hidden("a") });
    assert!(fresh.recently_kept && !fresh.forget_kept);
    let (old, _) = one(ON, PageFacts { kept_for: Some(KEPT_BACKOFF), ..hidden("a") });
    assert!(!old.recently_kept && old.forget_kept);
    let (never, _) = one(ON, hidden("a"));
    assert!(!never.recently_kept && !never.forget_kept);
}

// MARK: discard_check

fn check(facts: DiscardFacts) -> Option<Keep> {
    discard_check(facts).keep
}

#[test]
fn a_leased_page_is_kept_even_from_hibernate_tab_which_otherwise_goes() {
    let user = DiscardFacts { user: true, neighbor: true, ..DiscardFacts::default() };
    assert_eq!(check(DiscardFacts { leased: true, ..user }), Some(Keep::AgentLease));
    assert_eq!(check(user), None);
}

#[test]
fn a_neighbor_or_hovered_page_is_kept_whatever_the_cause() {
    let on = DiscardFacts { gates: ON, workspace_due: true, ..DiscardFacts::default() };
    assert_eq!(check(DiscardFacts { neighbor: true, ..on }), Some(Keep::Neighbor));
    assert_eq!(check(DiscardFacts { hover: hovered(1.0), ..on }), Some(Keep::Neighbor));
    let ended = discard_check(DiscardFacts { hover: hovered(HOVER_GRACE), ..on });
    assert_eq!((ended.keep, ended.forget_hover), (None, true));
}

#[test]
fn a_workspaces_discard_goes_while_the_setting_is_on_whatever_its_timeout() {
    let due =
        DiscardFacts { workspace_due: true, agent_used_for: Some(1.0), ..DiscardFacts::default() };
    assert_eq!(check(DiscardFacts { gates: FREEZE_ONLY, ..due }), None);
    assert_eq!(check(DiscardFacts { gates: OFF, ..due }), Some(Keep::Disabled));
}

#[test]
fn a_timeout_discard_stays_when_the_setting_changed_or_an_agent_called_the_page() {
    assert_eq!(check(DiscardFacts { gates: OFF, ..DiscardFacts::default() }), Some(Keep::Disabled));
    assert_eq!(
        check(DiscardFacts { gates: FREEZE_ONLY, ..DiscardFacts::default() }),
        Some(Keep::KeepsState)
    );
    let used = DiscardFacts {
        gates: ON,
        agent_used_for: Some(AGENT_GRACE - 1.0),
        ..DiscardFacts::default()
    };
    assert_eq!(check(used), Some(Keep::AgentDriving));
    assert_eq!(check(DiscardFacts { agent_used_for: Some(AGENT_GRACE), ..used }), None);
    assert_eq!(check(DiscardFacts { gates: ON, ..DiscardFacts::default() }), None);
}

// MARK: may_freeze

#[test]
fn a_page_freezes_only_without_an_agent_call_lease_neighbor_or_hover() {
    assert!(may_freeze(FreezeFacts::default()).may);
    assert!(!may_freeze(FreezeFacts { agent_used_for: Some(1.0), ..FreezeFacts::default() }).may);
    assert!(
        may_freeze(FreezeFacts { agent_used_for: Some(AGENT_GRACE), ..FreezeFacts::default() }).may
    );
    assert!(!may_freeze(FreezeFacts { leased: true, ..FreezeFacts::default() }).may);
    let neighbor =
        may_freeze(FreezeFacts { neighbor: true, hover: hovered(99.0), ..FreezeFacts::default() });
    assert!(!neighbor.may && !neighbor.forget_hover, "the hover is not looked at");
    assert!(!may_freeze(FreezeFacts { hover: hovered(1.0), ..FreezeFacts::default() }).may);
    let ended = may_freeze(FreezeFacts { hover: hovered(HOVER_GRACE), ..FreezeFacts::default() });
    assert!(ended.may && ended.forget_hover);
}

// MARK: may_prewarm_restore

#[test]
fn a_prewarm_restores_only_automatic_discards_or_on_a_hover_a_workspaces_discard() {
    let facts = PrewarmFacts { gates: ON, ..PrewarmFacts::default() };
    assert!(may_prewarm_restore(facts));
    assert!(!may_prewarm_restore(PrewarmFacts { gates: OFF, ..facts }));
    assert!(!may_prewarm_restore(PrewarmFacts { discarded_by_user: true, ..facts }));
    let freeze_only = PrewarmFacts { gates: FREEZE_ONLY, ..facts };
    assert!(!may_prewarm_restore(freeze_only));
    assert!(!may_prewarm_restore(PrewarmFacts { hover: true, ..freeze_only }));
    assert!(!may_prewarm_restore(PrewarmFacts { workspace_due: true, ..freeze_only }));
    assert!(may_prewarm_restore(PrewarmFacts { hover: true, workspace_due: true, ..freeze_only }));
}

// MARK: hibernate_now_refusal

#[test]
fn hibernate_tab_refuses_an_unrestorable_then_a_leased_then_a_form_result_page() {
    let all = HibernateNowFacts { can_restore: false, leased: true, shows_form_submission: true };
    assert_eq!(hibernate_now_refusal(all), Some(Keep::Unsupported));
    let all = HibernateNowFacts { can_restore: true, ..all };
    assert_eq!(hibernate_now_refusal(all), Some(Keep::AgentLease));
    assert_eq!(
        hibernate_now_refusal(HibernateNowFacts { leased: false, ..all }),
        Some(Keep::FormSubmission)
    );
    assert_eq!(
        hibernate_now_refusal(HibernateNowFacts {
            can_restore: true,
            ..HibernateNowFacts::default()
        }),
        None
    );
}

// MARK: due_cause, deadline_ms, measures_memory

#[test]
fn a_due_page_says_its_timeout_or_the_pressure_and_its_whole_seconds_hidden() {
    assert_eq!(due_cause("normal", Some(90.9)), "timeout hidden=90s");
    assert_eq!(due_cause("warning", Some(61.2)), "memory-pressure=warning hidden=61s");
    assert_eq!(due_cause("critical", None), "memory-pressure=critical hidden=0s");
}

#[test]
fn the_pass_runs_again_at_its_soonest_deadline_plus_the_slack() {
    assert_eq!(deadline_ms(&[None, None]), None);
    assert_eq!(deadline_ms(&[Some(2.5), None, Some(1.0004)]), Some(1050));
    assert_eq!(deadline_ms(&[Some(0.0)]), Some(50));
}

#[test]
fn memory_is_sampled_under_pressure_when_the_last_sample_is_stale() {
    assert!(!measures_memory("normal", true, false, None));
    assert!(!measures_memory("warning", false, false, None));
    assert!(!measures_memory("warning", true, true, None));
    assert!(!measures_memory("warning", true, false, Some(MEMORY_MAX_AGE - 1.0)));
    assert!(measures_memory("critical", true, false, Some(MEMORY_MAX_AGE)));
    assert!(measures_memory("warning", true, false, None));
}

// MARK: The ops, in the app's shapes

#[test]
fn the_ops_answer_in_the_apps_shapes() {
    let mut rules = TabDiscard::new();
    let admitted = rules
        .call(
            "tab_discard_admit",
            json!({"enabled": true, "discardsAutomatically": true, "pages": [
                {"key": "a", "hiddenFor": 40.0, "hover": {"hoveredFor": 10.0, "budgetPages": 1}},
                {"key": "b", "hiddenFor": 40.0, "keptFor": 5.0, "exemption": "neighbor"},
            ]}),
        )
        .expect("admit");
    assert_eq!(admitted["graceEnds"], json!(HOVER_GRACE - 10.0));
    assert_eq!(admitted["pages"][0]["step"], "exempt");
    assert_eq!(admitted["pages"][0]["setExemption"], "neighbor");
    assert_eq!(admitted["pages"][1]["step"], "consider");
    assert_eq!(admitted["pages"][1]["clearExemption"], true);
    assert_eq!(admitted["pages"][1]["recentlyKept"], true);
    assert_eq!(admitted["pages"][1]["mayDiscard"], true);

    let checked = rules
        .call("tab_discard_discard_check", json!({"enabled": true, "agentUsedFor": 1.0}))
        .expect("check");
    assert_eq!(checked, json!({"keep": "keeps_state", "forgetHover": false}));
    let frozen = rules.call("tab_discard_may_freeze", json!({"leased": true})).expect("freeze");
    assert_eq!(frozen, json!({"may": false, "forgetHover": false}));
    let prewarm = rules
        .call("tab_discard_may_prewarm", json!({"enabled": true, "discardsAutomatically": true}))
        .expect("prewarm");
    assert_eq!(prewarm, json!(true));
    let refusal =
        rules.call("tab_discard_hibernate_now", json!({"canRestore": true})).expect("now");
    assert_eq!(refusal, json!({"refusal": null}));
    let end = rules
        .call(
            "tab_discard_pass_end",
            json!({"pressure": "normal", "due": [{"hiddenFor": 3.7}, {}], "deadlines": [null, 1.5]}),
        )
        .expect("pass end");
    assert_eq!(
        end,
        json!({"causes": ["timeout hidden=3s", "timeout hidden=0s"], "deadlineMs": 1550})
    );
    let memory = rules
        .call("tab_discard_measures_memory", json!({"pressure": "warning", "canMeasure": true}))
        .expect("memory");
    assert_eq!(memory, json!(true));
    assert!(rules.call("tab_discard_admit", json!({"pages": 3})).is_err());
}

#[test]
fn every_keep_says_the_apps_raw_value() {
    for keep in [
        Keep::Neighbor,
        Keep::AgentDriving,
        Keep::AgentLease,
        Keep::Disabled,
        Keep::KeepsState,
        Keep::Unsupported,
        Keep::FormSubmission,
    ] {
        assert_eq!(serde_json::to_value(keep).expect("encode"), json!(keep.raw()));
    }
}
