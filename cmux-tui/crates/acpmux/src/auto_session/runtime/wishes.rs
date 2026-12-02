//! A move asked for elsewhere while this laptop holds the chat: from the phone, the web, or
//! anything else that posts the store's `move` itself (Leo: "all we need obv is storage
//! reliable sync SO MAKE IT RELIABLE AND FAST").
//!
//! A move asked here starts the give from the store's answer (`moves.rs`). A move asked
//! elsewhere reached this laptop only in its next renewal's answer, up to [`RENEW_MS`] later, so
//! the chat reached the machine half a renewal late on average. So while the laptop holds a chat
//! it waits on the store's version of it, and a wish it has not told the loop yet is told at
//! once, as `moves.rs` tells one. The renewal still tells it too; the holder takes a wish told
//! twice with one time as one ask (`give::told`).
//!
//! Only a laptop watches: a Cloud machine's transport has no `wait` (it reads only what it
//! holds, through its assignment), and its renewal is what a laptop's move answer reaches.

use std::collections::HashMap;

use cmux_auto_session::AutoCloud;
use cmux_auto_session::consts::{RENEW_MS, WAIT_MAX_MS};
use cmux_auto_session::holder::{Chat, Event, State};
use cmux_auto_session::wire::{MoveTo, SessionView};
use tokio::sync::watch;

use super::Command;
use super::run::Loop;
use super::tasks::Ctx;

/// The watch of each chat this laptop holds. Dropping a chat's sender ends its watch.
#[derive(Default)]
pub(crate) struct Watches(HashMap<String, watch::Sender<()>>);

/// The laptop runs the chat, so a wish for it is this laptop's to act on. (`Holding` is a
/// laptop state; a Cloud machine's states never watch: its transport has no wait.)
pub(super) fn watched(chat: &Chat) -> bool {
    matches!(chat.state, State::Holding { .. })
}

/// The wish `view` tells that was not told before (`told`: the time of the last one told).
/// A wish asked again has a new time, and is told again.
pub(super) fn fresh(view: &SessionView, told: Option<u64>) -> Option<(MoveTo, u64)> {
    let wish = view.moving.as_ref()?;
    (told != Some(wish.at)).then_some((wish.to, wish.at))
}

impl<C: AutoCloud + 'static> Ctx<C> {
    /// Waits on chat `id`'s view until `stop` is dropped, telling the loop each new wish.
    async fn watch_wishes(self, id: String, mut stop: watch::Receiver<()>) {
        let mut version = 0;
        let mut told = None;
        loop {
            let wait = self.cloud.wait(&id, version, WAIT_MAX_MS);
            let answer = tokio::select! {
                _ = stop.changed() => return,
                answer = wait => answer,
            };
            match answer {
                Ok(view) => {
                    version = view.version;
                    if let Some((to, at)) = fresh(&view, told) {
                        told = Some(at);
                        let event = Event::Wished { to, at: Some(at) };
                        self.tell(Command::Step {
                            id: id.clone(),
                            event,
                            view: Some(Box::new(view)),
                        });
                    }
                }
                Err(_) => {
                    // The renewal tells the wish meanwhile; asked again a renewal later.
                    let again = self.clock.wait_until(self.clock.now_ms() + RENEW_MS);
                    tokio::select! {
                        _ = stop.changed() => return,
                        () = again => {}
                    }
                }
            }
        }
    }
}

impl<C: AutoCloud + 'static> Loop<C> {
    /// Starts or ends chat `id`'s wish watch, as whether this laptop holds it says. Called after
    /// every step of the chat.
    pub(in crate::auto_session::runtime) fn watch_wishes(&mut self, id: &str) {
        let wanted = self.chats.get(id).is_some_and(|tracked| watched(&tracked.chat));
        if !wanted {
            self.wishes.0.remove(id);
            return;
        }
        if self.wishes.0.contains_key(id) {
            return;
        }
        let (stop, stopped) = watch::channel(());
        self.wishes.0.insert(id.to_owned(), stop);
        let task = self.ctx.clone().watch_wishes(id.to_owned(), stopped);
        self.ctx.start("auto-session wish watch", task);
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "wishes_tests.rs"]
mod tests;
