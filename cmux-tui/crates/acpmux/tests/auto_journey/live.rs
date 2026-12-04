//! A chat's folder synced live while the Cloud machine holds it (Leo: "we need to be able to
//! toggle a chat on and off of autocloud"): the laptop starts the sync once the machine has
//! the chat in, and stops it when the chat comes home, before the handback's import changes
//! the folder.

use std::sync::{Arc, Mutex};

use acpmux::auto_session::runtime::live::{LiveSync, LiveTo};
use futures::future::BoxFuture;

use super::logs::until;
use super::modes::{in_the_cloud, set_mode};
use super::steps::{a_period_passes, auto_chat, comes_home};
use super::world::{VM, World};

/// What the loop asked of the live sync, in order.
#[derive(Default)]
struct Recorder {
    asks: Mutex<Vec<(String, Option<LiveTo>)>>,
}

impl LiveSync for Recorder {
    fn set(&self, chat: &str, to: Option<LiveTo>) {
        self.asks.lock().unwrap().push((chat.to_owned(), to));
    }

    fn settled(&self, _chat: &str) -> BoxFuture<'static, ()> {
        Box::pin(async {})
    }
}

impl Recorder {
    fn asks(&self) -> Vec<(String, Option<LiveTo>)> {
        self.asks.lock().unwrap().clone()
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_folder_syncs_while_the_machine_holds_the_chat_and_stops_when_it_comes_home() {
    let _hermetic = &crate::HERMETIC;
    let world = World::new().await;
    let recorder = Arc::new(Recorder::default());
    let laptop = world.start_laptop_with(Some(recorder.clone()));
    let id = auto_chat(&world, &laptop, None).await;
    let folder = laptop.folder(&id);
    assert!(recorder.asks().is_empty(), "nothing syncs while the laptop holds the chat");

    // Cloud: once the machine has the chat in, its folder here syncs with the machine.
    in_the_cloud(&world, &laptop, &id).await;
    until("the laptop starts the chat's live sync", || !recorder.asks().is_empty()).await;
    let asks = recorder.asks();
    assert_eq!(asks.len(), 1, "{asks:#?}");
    let to = asks[0].1.clone().expect("a start");
    assert_eq!((asks[0].0.as_str(), to.machine.as_str()), (id.as_str(), VM), "{asks:#?}");
    assert_eq!(to.folder, folder);
    assert!(to.team.is_some(), "{to:?}");

    // More renewals with the machine still holding it: no second start.
    a_period_passes(&world).await;
    assert_eq!(recorder.asks().len(), 1);

    // Auto again: the chat comes home, and the sync stopped before the laptop holds it.
    set_mode(&laptop, &id, "auto").await;
    world.until_view(&id, "the store knows", |view| !view.keep_in_cloud).await;
    a_period_passes(&world).await;
    comes_home(&world, &laptop, &id, 3).await;
    let asks = recorder.asks();
    let last = asks.last().expect("asks");
    assert_eq!((last.0.as_str(), last.1.clone()), (id.as_str(), None), "{asks:#?}");
    assert!(asks.iter().filter(|(_, to)| to.is_some()).count() == 1, "{asks:#?}");
}
