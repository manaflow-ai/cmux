use super::*;

fn ask(event: Event, waiting: bool, env: Option<&str>) -> Answer {
    answer(&Request { event, waiting, lazy_env: env.map(str::to_owned) })
}

/// The count the PR reports: carriers 200 listed machines start when their records turn running, then after one
/// of them is opened.
fn connects(env: Option<&str>) -> (usize, usize) {
    let mut waiting = Vec::new();
    let mut count = 0;
    for _ in 0..200 {
        let added = ask(Event::Listed, false, env);
        // A connected machine's running record asks nothing more; a waiting one's asks through its edge.
        let edge = if added.connect { added } else { ask(Event::Edge, added.waiting, env) };
        count += usize::from(edge.connect);
        waiting.push(edge.waiting);
    }
    let at_list = count;
    if waiting[7] {
        count += usize::from(ask(Event::Used, true, env).connect);
    }
    (at_list, count)
}

#[test]
fn listed_machines_connect_only_on_first_use() {
    assert_eq!(connects(None), (200, 200), "off: every listed machine connects");
    assert_eq!(connects(Some("0")), (200, 200));
    assert_eq!(connects(Some("1")), (0, 1), "lazy: none at the list, the one opened connects");
}

#[test]
fn a_running_edge_leaves_a_waiting_machine_idle() {
    assert_eq!(ask(Event::Edge, true, Some("1")), Answer { connect: false, waiting: true });
    assert_eq!(ask(Event::Edge, false, Some("1")), Answer { connect: true, waiting: false });
}

#[test]
fn created_and_used_machines_connect_at_once() {
    for env in [None, Some("1")] {
        assert_eq!(ask(Event::Created, false, env), Answer { connect: true, waiting: false });
        assert_eq!(ask(Event::Used, true, env), Answer { connect: true, waiting: false });
    }
}

#[test]
fn only_an_on_value_turns_it_on() {
    for on in ["1", "on", "TRUE", " yes "] {
        assert!(enabled(Some(on)), "{on}");
    }
    for off in ["", "0", "off", "2"] {
        assert!(!enabled(Some(off)), "{off}");
    }
    assert!(!enabled(None));
}
