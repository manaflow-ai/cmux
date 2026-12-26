//! The accounts lifecycle journey (docs/lifecycle/accounts-sign-in.md, steps 3 to 11) as one session through the
//! reducer: sign in, teams, relaunch, a team joined on cmux.com showing up when the app comes back to the front,
//! a team switch, sign out, and a second account signing in with nothing left from the first.

use crate::common;

use cmux_auth_coordinator::{Effect, Event, LaunchOptions, Persisted, RestoreTrigger};
use common::{Driver, probe_ticket, refresh_ticket, teams, user};

#[test]
fn accounts_journey_sign_in_join_switch_sign_out_switch_account() {
    // Step 1: a fresh profile is signed out, with nothing to restore on a foreground return.
    let mut d = Driver::signed_out();
    assert!(!d.c.is_authenticated());
    assert!(d.send(Event::Restore(RestoreTrigger::Foreground)).is_empty());

    // Steps 3 and 4: sign in; the user publishes and the first team is the active one.
    d.sign_in("alice", Ok(teams(&["alice-team"])));
    assert!(d.logged(&Effect::SaveCachedUser(user("alice"))));
    assert!(d.c.is_authenticated());
    assert_eq!(d.c.current_user().map(|u| u.id.as_str()), Some("alice"));
    assert_eq!(d.c.resolved_team_id().as_deref(), Some("alice-team"));
    assert_eq!(d.c.team_scope().map(|s| s.team_id), Some("alice-team".to_owned()));

    // Step 5: relaunch from what step 4 persisted; signed in before the session check answers.
    let mut d = Driver::new(
        LaunchOptions::default(),
        Persisted {
            cached_user: Some(user("alice")),
            has_tokens: true,
            selected_team_id: Some("alice-team".into()),
        },
    );
    let ticket = d.start_restore(RestoreTrigger::Launch);
    assert_eq!(d.c.current_user().map(|u| u.id.as_str()), Some("alice"));
    d.probe(ticket, true);
    let fx = d.send(Event::CachedSessionValidated { ticket, result: Ok(Some(user("alice"))) });
    let read = refresh_ticket(&fx).expect("relaunch reads the teams");
    d.send(Event::TeamsRefreshed { ticket: read, result: Ok(teams(&["alice-team"])) });
    assert_eq!(d.c.resolved_team_id().as_deref(), Some("alice-team"));

    // Step 7: alice accepts an invite on cmux.com/join/<token>; coming back to the app re-reads the teams.
    let fx = d.send(Event::Restore(RestoreTrigger::Foreground));
    let ticket = probe_ticket(&fx).expect("a foreground return revalidates");
    d.probe(ticket, true);
    let fx = d.send(Event::CachedSessionValidated { ticket, result: Ok(Some(user("alice"))) });
    let read = refresh_ticket(&fx).expect("a foreground return reads the teams");
    d.send(Event::TeamsRefreshed { ticket: read, result: Ok(teams(&["alice-team", "acme"])) });
    let ids: Vec<_> = d.c.available_teams().iter().map(|t| t.id.clone()).collect();
    assert_eq!(ids, vec!["alice-team".to_owned(), "acme".to_owned()]);
    // Joining does not move the active team.
    assert_eq!(d.c.resolved_team_id().as_deref(), Some("alice-team"));

    // Step 8: switch to the joined team; the team scope follows.
    let fx = d.send(Event::SetSelectedTeam(Some("acme".into())));
    assert!(fx.contains(&Effect::PersistSelectedTeam(Some("acme".into()))), "{fx:?}");
    assert_eq!(d.c.resolved_team_id().as_deref(), Some("acme"));
    assert_eq!(d.c.team_scope().map(|s| s.team_id), Some("acme".to_owned()));

    // Step 10: sign out clears identity and team scope before the server teardown.
    d.clear_log();
    d.sign_out();
    assert!(!d.c.is_authenticated());
    assert_eq!(d.c.current_user(), None);
    assert!(d.c.available_teams().is_empty());
    assert_eq!(d.c.selected_team_id(), None);
    assert_eq!(d.c.team_scope(), None);
    assert!(d.logged(&Effect::ClearCachedUser));
    assert!(d.logged(&Effect::PersistSelectedTeam(None)));
    assert!(d.logged(&Effect::ServerTeardown));

    // Step 11: another account signs in; nothing of alice's is left.
    d.sign_in("bob", Ok(teams(&["bob-team"])));
    assert_eq!(d.c.current_user().map(|u| u.id.as_str()), Some("bob"));
    let ids: Vec<_> = d.c.available_teams().iter().map(|t| t.id.clone()).collect();
    assert_eq!(ids, vec!["bob-team".to_owned()]);
    assert_eq!(d.c.resolved_team_id().as_deref(), Some("bob-team"));
    assert_eq!(d.c.team_scope().map(|s| s.team_id), Some("bob-team".to_owned()));
}

#[test]
fn a_selected_team_the_account_left_falls_back_on_the_next_read() {
    let mut d = Driver::signed_out();
    d.sign_in("alice", Ok(teams(&["alice-team", "acme"])));
    d.send(Event::SetSelectedTeam(Some("acme".into())));
    assert_eq!(d.c.resolved_team_id().as_deref(), Some("acme"));

    // Removed from acme on cmux.com; the next foreground read drops it.
    let fx = d.send(Event::Restore(RestoreTrigger::Foreground));
    let ticket = probe_ticket(&fx).expect("a foreground return revalidates");
    d.probe(ticket, true);
    let fx = d.send(Event::CachedSessionValidated { ticket, result: Ok(Some(user("alice"))) });
    let read = refresh_ticket(&fx).expect("teams are read");
    d.send(Event::TeamsRefreshed { ticket: read, result: Ok(teams(&["alice-team"])) });
    assert_eq!(d.c.resolved_team_id().as_deref(), Some("alice-team"));
    assert_eq!(d.c.team_scope().map(|s| s.team_id), Some("alice-team".to_owned()));
}

#[test]
fn a_sign_in_after_sign_out_does_not_inherit_a_pending_code() {
    let mut d = Driver::signed_out();
    d.send(Event::SendCodeStarted);
    d.sign_in("alice", Ok(teams(&["alice-team"])));
    d.sign_out();
    assert!(!d.c.has_pending_code());
}
