//! The store's answer to Auto on.
//!
//! Switching Auto on registers the chat with the store (`PUT /:id`). The chat goes on running
//! here meanwhile, and whoever switched it on waits for the registration's answer
//! (`Tracked::opening`), so the pane says what the store said:
//!
//! - The store took the chat: the row.
//! - The store refused: its refusal. One that would be the same next time (anything but a 408,
//!   425, 429 or 5xx) also ends the tries: Auto is off for the chat again, as its row then says.
//! - Not sent, for want of a cmux sign-in on this computer: a request for the Cloud now hears
//!   that, as `auto.signed_out`; Auto on alone the row. The loop registers again every period,
//!   as for no answer.
//! - No answer in the time a registration is given, which is under one renewal period: the row
//!   as it is, Auto on and not in the Cloud yet. The loop registers again every period.
//!
//! How an answer moves the chat's state is the state machine's (`cmux-auto-session`); this
//! only passes the answer on and decides what the waiting requests hear.

use cmux_auto_session::AutoCloud;
use cmux_auto_session::cloud::AutoCloudError;
use cmux_auto_session::holder::{Event, State};
use cmux_auto_session::wire::SessionView;

use cmux_auto_session::wire::MoveTo;

use super::chats::Opening;
use super::moves::move_error;
use super::run::Loop;
use super::switch::answer;
use super::tasks::{cloud_error, row};

/// The store answered, and would answer the same registration the same way again.
fn refusal(error: &AutoCloudError) -> bool {
    matches!(error, AutoCloudError::Http { .. }) && !error.retryable()
}

impl<C: AutoCloud + 'static> Loop<C> {
    /// The registration numbered `request` ended with `result`.
    pub(super) async fn registered(
        &mut self,
        id: &str,
        request: u64,
        result: Result<SessionView, AutoCloudError>,
    ) {
        // Taken before the state moves: a chat that goes off below answers nobody twice.
        let waiting = match self.chats.get_mut(id) {
            Some(tracked) => std::mem::take(&mut tracked.opening),
            None => Vec::new(),
        };
        let view = match &result {
            Ok(view) => Some(view.clone()),
            Err(error) => error.session().cloned(),
        };
        if let (Some(tracked), Some(view)) = (self.chats.get_mut(id), view) {
            tracked.note_view(view);
        }
        let event = Event::from_registration(request, &self.ctx.me, &result);
        self.step(id, event).await;

        let refused = result.as_ref().err().filter(|error| refusal(error));
        // Not sent for want of a sign-in: whoever waits hears that, not the row as if the store
        // were only slow. The chat keeps registering every period, as for no answer.
        let signed_out = result.as_ref().err().filter(|error| error.sign_in_problem().is_some());
        let registering = self
            .chats
            .get(id)
            .is_some_and(|tracked| matches!(tracked.chat.state, State::Registering));
        if refused.is_some() && registering {
            // The state machine would send the same registration every period, for nothing.
            self.step(id, Event::AutoOff).await;
        }
        // Whether the chat stays in the Cloud, as the store has it now.
        let kept = result.as_ref().ok().filter(|view| view.auto).map(|view| view.keep_in_cloud);
        // Any other error is what a request for the Cloud now hears too, in its own words: as the
        // row it read as a chat not registered yet, and `surface.rs` answered a bare
        // "auto.unreachable" with the cause dropped (chat-move readback run 46341796753).
        let unsent = result.as_ref().err();
        for Opening { reply, keep } in waiting {
            // Auto on alone runs the chat here meanwhile, as asked; only a request for the
            // Cloud now (`keep`) is a request this computer could not send.
            let failed = refused.or(signed_out.filter(|_| keep == Some(true)));
            match (failed, kept, keep) {
                (Some(error), _, _) => answer(Some(reply), Err(cloud_error(error))),
                (None, _, Some(true)) if let Some(error) = unsent => {
                    answer(Some(reply), Err(move_error(error, MoveTo::Cloud)));
                }
                // The registration that was answered said otherwise: ask now, and answer then.
                (None, Some(kept), Some(keep)) if kept != keep => {
                    self.ask_keep(id, keep, Some(reply));
                }
                (None, _, _) => answer(Some(reply), Ok(row(&self.hub, id))),
            }
        }
        self.forget_spent(id);
    }
}
