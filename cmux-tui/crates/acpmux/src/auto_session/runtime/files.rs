//! The chat's folder kept equal with the Cloud machine that holds it (`auto_session::files`).
//!
//! A chat this laptop stands by for while a machine runs it has a sync running; it ends the
//! moment the chat is anywhere else (a handback, Auto off, another holder).

use cmux_auto_session::holder::State;
use cmux_auto_session::wire::Holder;

use super::run::Loop;
use crate::auto_session::export::folder;
use crate::auto_session::files::Job;

impl<C> Loop<C> {
    /// Starts or ends the chat's folder sync to match where the chat is held now.
    #[cfg(unix)]
    pub(super) fn reconcile_files(&mut self, id: &str) {
        let Some(starter) = self.files.clone() else { return };
        let want = self.chats.get(id).and_then(|tracked| {
            let standing = matches!(tracked.chat.state, State::Standby { .. });
            match tracked.view.as_ref().map(|view| &view.holder) {
                Some(Holder::Vm(machine)) if standing => Some(machine.clone()),
                _ => None,
            }
        });
        let Some(machine) = want else {
            self.syncing.remove(id);
            return;
        };
        if self.syncing.get(id).is_some_and(|(m, _)| *m == machine) {
            return;
        }
        let Some(session) = self.hub.auto_session(id) else { return };
        let cwd = session.read_meta(|m| m.cwd.clone());
        let Some(root) = folder::top_of(&cwd) else { return };
        let state = self.hub.session_dir(id).map(|dir| dir.join("files-synced.json"));
        let running = starter.start(Job {
            hub: self.hub.clone(),
            chat: id.to_owned(),
            machine: machine.clone(),
            root,
            state,
        });
        self.syncing.insert(id.to_owned(), (machine, running));
    }

    #[cfg(not(unix))]
    pub(super) fn reconcile_files(&mut self, _id: &str) {}
}
