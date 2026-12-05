use super::*;

const MIN: Duration = Duration::from_secs(60);

fn s(id: u64) -> SurfaceId {
    id
}

#[test]
fn one_page_is_one_key_whatever_its_fragment_slash_or_host_case() {
    let key = page_key("https://github.com/o/r/pull/1");
    assert_eq!(page_key("https://github.com/o/r/pull/1/"), key);
    assert_eq!(page_key("https://GitHub.com/o/r/pull/1#issuecomment-2"), key);
    assert_eq!(page_key(" https://github.com/o/r/pull/1/#x "), key);
    assert_ne!(page_key("https://github.com/o/r/pull/2"), key);
    assert_ne!(page_key("https://github.com/o/r/pull/1?tab=files"), key);
    assert_eq!(page_key("https://github.com/"), page_key("https://github.com"));
}

#[test]
fn an_agent_finds_its_own_tab_for_a_page_and_never_another_agents() {
    let now = Instant::now();
    let mut tabs = AgentBrowserTabs::default();
    tabs.record(s(7), "gh-drive", "https://github.com/o/r/pull/1", now);
    tabs.record(s(3), "gh-drive", "https://github.com/o/r/pull/1#top", now);
    tabs.record(s(9), "other", "https://github.com/o/r/pull/2", now);
    let none = |_| None;
    // The lowest id answers, so a pile from before always gives one tab.
    assert_eq!(tabs.find("gh-drive", "https://github.com/o/r/pull/1/", none), Some(s(3)));
    assert_eq!(tabs.find("other", "https://github.com/o/r/pull/1", none), None);
    assert_eq!(tabs.find("gh-drive", "https://github.com/o/r/pull/2", none), None);
    // The page a tab shows now counts too.
    let shows = |surface: SurfaceId| (surface == s(9)).then(|| "https://example.com/a".to_string());
    assert_eq!(tabs.find("other", "https://example.com/a/", shows), Some(s(9)));
    assert_eq!(tabs.agent_of(s(9)), Some("other"));
    assert_eq!(tabs.agent_of(s(1)), None, "a tab no agent opened has no owner");
}

#[test]
fn only_agent_tabs_idle_past_the_bound_are_due_and_gone_tabs_are_dropped() {
    let start = Instant::now();
    let mut tabs = AgentBrowserTabs::default();
    tabs.record(s(1), "a", "https://a.example/", start);
    tabs.record(s(2), "a", "https://b.example/", start);
    tabs.record(s(3), "a", "https://c.example/", start);
    let idle = 30 * MIN;
    assert_eq!(tabs.next_deadline(idle), Some(start + idle));
    assert!(tabs.due(start + 29 * MIN, idle, |_| true).is_empty());
    // Used at minute 20: its period restarts.
    assert!(tabs.touch(s(2), start + 20 * MIN));
    assert!(!tabs.touch(s(42), start), "a tab no agent opened is never touched");
    // Tab 3 closed by hand: forgotten, never closed again.
    let due = tabs.due(start + 30 * MIN, idle, |surface| surface != s(3));
    assert_eq!(due, vec![s(1)]);
    assert_eq!(tabs.len(), 2);
    tabs.forget(s(1));
    assert_eq!(tabs.next_deadline(idle), Some(start + 50 * MIN));
    assert_eq!(tabs.due(start + 50 * MIN, idle, |_| true), vec![s(2)]);
}

#[test]
fn agent_names_are_short_printable_text() {
    assert!(valid_agent_name("gh-browser-drive"));
    assert!(!valid_agent_name(""));
    assert!(!valid_agent_name("  "));
    assert!(!valid_agent_name("a\nb"));
    assert!(!valid_agent_name(&"x".repeat(129)));
}

#[test]
fn a_shown_tab_is_never_due_and_restarts_its_idle_period_off_screen() {
    let start = Instant::now();
    let idle = 30 * MIN;
    let mut tabs = AgentBrowserTabs::default();
    tabs.record(s(1), "a", "https://a.example/", start);
    tabs.record(s(2), "a", "https://b.example/", start);
    tabs.set_in_view(s(1), true, start + MIN);
    assert_eq!(tabs.next_deadline(idle), Some(start + idle), "only the unshown tab has a deadline");
    assert_eq!(tabs.due(start + 3 * idle, idle, |_| true), vec![s(2)]);
    tabs.forget(s(2));
    assert_eq!(tabs.next_deadline(idle), None);
    // Off screen at minute 100: idle from then, not from when it opened.
    tabs.set_in_view(s(1), false, start + 100 * MIN);
    assert!(tabs.due(start + 129 * MIN, idle, |_| true).is_empty());
    assert_eq!(tabs.due(start + 130 * MIN, idle, |_| true), vec![s(1)]);
}

#[test]
fn a_tab_the_person_used_is_theirs_and_no_agent_takes_it_again() {
    let now = Instant::now();
    let mut tabs = AgentBrowserTabs::default();
    assert!(tabs.record(s(1), "a", "https://a.example/", now));
    assert!(tabs.give_to_person(s(1)), "it was the agent's until now");
    assert!(tabs.is_persons(s(1)));
    assert_eq!(tabs.agent_of(s(1)), None);
    assert!(!tabs.record(s(1), "a", "https://a.example/", now), "no agent claims it again");
    assert_eq!(tabs.find("a", "https://a.example/", |_| None), None, "nor reuses it");
    assert!(tabs.due(now + 10 * 30 * MIN, 30 * MIN, |_| true).is_empty(), "nor closes it");
    // A tab the person closed is forgotten.
    tabs.due(now, 30 * MIN, |_| false);
    assert!(!tabs.is_persons(s(1)));
}
