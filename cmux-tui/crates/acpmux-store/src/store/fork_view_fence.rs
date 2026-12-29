//! A chat whose folder is moved or deleted while forks show its history ([`super::ForkView`]).

use super::*;

/// `id`'s forks hold its history themselves, and no fork references it until this is dropped:
/// held over a move that replaces the chat's folder, and over its delete ([`StoreOps::release_history`]).
pub struct HistoryFence<'a> {
    store: &'a dyn Store,
    id: String,
}

impl Drop for HistoryFence<'_> {
    fn drop(&mut self) {
        self.store.end_release(&self.id);
    }
}

/// Takes a [`HistoryFence`] on `id`: an error, and no fence, when a fork could not take its history.
pub fn fence_history<'a>(store: &'a dyn Store, id: &str) -> Result<HistoryFence<'a>> {
    store.release_history(id)?;
    Ok(HistoryFence { store, id: id.to_owned() })
}

/// The chat's folder, for a move that replaces it whole, under a [`HistoryFence`]: none when the
/// chat has none on disk, and
/// an error when it has one the store would not give (a fork whose history could not be written
/// into it, `ForkView::session_dir`), since a move into it would add the incoming log to the old
/// one (review of #37020).
pub fn folder_to_replace(store: &dyn Store, id: &str) -> Result<Option<PathBuf>> {
    if let Some(dir) = store.session_dir(id) {
        return Ok(Some(dir));
    }
    if store.session_path(id).is_some_and(|path| crate::home_fs::symlink_metadata(path).is_ok()) {
        anyhow::bail!("its history could not be written into its folder; try the move again");
    }
    Ok(None)
}
