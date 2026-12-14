//! A terminal's start-now mark (`terminal_adoptions_now`) belongs to every request that waits on
//! the terminal: a reopen's adoption wait and a lazy respawn's wake each hold one. The first of
//! them to end keeps the mark of a request that still waits, so that request's terminal still
//! starts before the others in line.

use super::*;
use crate::mux::terminal_adoption::WantedNow;

/// A respawn's wake waits on a terminal while a reopen's adoption wait on the same terminal comes
/// and goes (its bound ends): the respawn's mark stays until the respawn's wake ends.
#[test]
fn an_adoption_wait_that_ends_keeps_the_mark_of_a_respawn_that_still_waits() {
    let mux = Mux::new_for_test("wanted-now-waiters", SurfaceOptions::default());
    let terminal = "term_0123456789abcdef0123456789abcdef";
    let respawn = WantedNow::mark(&mux, terminal);
    mux.terminal_adoptions.lock().unwrap().insert(terminal.to_owned());

    mux.wait_for_terminal_adoption(terminal, Duration::from_millis(20));
    assert!(
        mux.terminal_adoption_wanted_now(terminal),
        "the adoption wait that ended took the waiting respawn's mark"
    );

    drop(respawn);
    assert!(
        !mux.terminal_adoption_wanted_now(terminal),
        "the mark outlived every request that waited"
    );
}
