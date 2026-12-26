use super::*;

/// [`wait_for_answers`] with look N reading `looks[N]` (the last one repeats) and `waits` waits
/// inside the bound: the looks it took and what it said.
fn waited(looks: &[Result<usize, &str>], waits: usize) -> (usize, Vec<String>) {
    let (mut look, mut left, mut said) = (0, waits, Vec::new());
    wait_for_answers(
        || {
            let answer = looks[look.min(looks.len() - 1)];
            look += 1;
            answer.map(|n| vec!["chat".to_owned(); n]).map_err(str::to_owned)
        },
        || {
            let more = left > 0;
            left = left.saturating_sub(1);
            more
        },
        |line| said.push(line.to_owned()),
    );
    (look, said)
}

#[test]
fn an_idle_machine_installs_at_once_and_says_nothing() {
    assert_eq!(waited(&[Ok(0)], 5), (1, vec![]));
}

#[test]
fn an_install_waits_until_the_answer_ended() {
    let (looks, said) = waited(&[Ok(1), Ok(1), Ok(0)], 5);
    assert_eq!((looks, said.len()), (3, 1), "{said:?}");
    assert!(said[0].contains("1 session(s) mid-turn; waiting up to 120 s"), "{said:?}");
}

/// A person asked for it, so it goes on past the bound, after it said what that cuts.
#[test]
fn past_the_bound_it_says_that_it_closes_the_connection() {
    let (looks, said) = waited(&[Ok(2)], 3);
    assert_eq!((looks, said.len()), (4, 2), "{said:?}");
    assert!(said[1].contains("2 session(s) still mid-turn; the restart now closes"), "{said:?}");
}

/// An install repairs a machine whose acpmux does not answer: that never holds it.
#[test]
fn sessions_that_cannot_be_read_hold_nothing() {
    let (looks, said) = waited(&[Err("acpmux ls failed")], 5);
    assert_eq!((looks, said.len()), (1, 1), "{said:?}");
}
