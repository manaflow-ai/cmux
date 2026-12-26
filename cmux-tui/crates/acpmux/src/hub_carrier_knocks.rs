//! The circuits that arrived and are not admitted yet. Each holds one of the places a relay
//! registration has for all of a person's machines (`MAX_RELAY_INCOMING_TASKS`, 64), so what one
//! machine may hold is bounded before its circuit is seated too: [`UNPROVED`] circuits that no
//! machine proved a key on, the oldest ended first, and per proved key [`UNSEATED`] more than its
//! seats ([`super::live::CIRCUITS_PER_MACHINE`]).

use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Mutex};

use tokio::sync::Notify;

/// A handshake takes one round trip to prove its key: this many at once are many machines'.
const UNPROVED: usize = 20;
/// The circuits of one machine that may wait for an answer or a refusal while its seats are taken.
const UNSEATED: usize = 4;

#[derive(Default)]
pub(super) struct Knocks {
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    unproved: VecDeque<Arc<Notify>>,
    proved: HashMap<[u8; 32], usize>,
}

/// One such circuit, until it drops.
pub(super) struct Knock {
    knocks: Arc<Knocks>,
    over: Arc<Notify>,
    key: Mutex<Option<[u8; 32]>>,
}

impl Knocks {
    fn state(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// A circuit arrived. With `UNPROVED` others waiting, the oldest of them is over.
    /// Over the relay alone: the places are its, and anyone may knock at a direct address.
    pub(super) fn knock(self: &Arc<Self>, relay: bool) -> Knock {
        let over = Arc::new(Notify::new());
        if !relay {
            return Knock { knocks: self.clone(), over, key: Mutex::new(None) };
        }
        let mut state = self.state();
        if state.unproved.len() >= UNPROVED
            && let Some(oldest) = state.unproved.pop_front()
        {
            oldest.notify_one();
        }
        state.unproved.push_back(over.clone());
        drop(state);
        Knock { knocks: self.clone(), over, key: Mutex::new(None) }
    }
}

impl Knock {
    /// Waits until newer circuits took this one's place, while its key is not proved.
    pub(super) async fn over(&self) {
        self.over.notified().await;
    }

    /// The circuit's machine proved `key`, and holds `room` more circuits than its seats at
    /// most: false when others of its circuits wait in that room already.
    pub(super) fn proved(&self, key: [u8; 32], room: usize) -> bool {
        let mut state = self.knocks.state();
        state.unproved.retain(|over| !Arc::ptr_eq(over, &self.over));
        let waiting = state.proved.entry(key).or_default();
        *waiting += 1;
        let fits = *waiting <= room + UNSEATED;
        *self.key.lock().unwrap_or_else(|e| e.into_inner()) = Some(key);
        fits
    }
}

impl Drop for Knock {
    fn drop(&mut self) {
        let mut state = self.knocks.state();
        state.unproved.retain(|over| !Arc::ptr_eq(over, &self.over));
        let Some(key) = self.key.lock().unwrap_or_else(|e| e.into_inner()).take() else { return };
        if let Some(waiting) = state.proved.get_mut(&key) {
            *waiting -= 1;
            if *waiting == 0 {
                state.proved.remove(&key);
            }
        }
    }
}
