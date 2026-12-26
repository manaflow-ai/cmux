//! The one gate between a command sent to another machine and this machine's own sockets.
//!
//! `cmux --machine studio …` runs on `studio`. The CLI finds the way there first; from then on
//! [`select`] has named the machine, and every connect of this process asks [`check`]: only the
//! socket that leads to that machine opens. A command that would reach this machine's session
//! daemon, app or acpmux instead gets an error, whichever code path it came from.

use std::io;
use std::path::{Path, PathBuf};
use std::sync::{PoisonError, RwLock};

struct Selected {
    machine: String,
    /// The socket that leads there. None: the command has no way there, so nothing opens.
    socket: Option<PathBuf>,
}

impl Selected {
    fn check(&self, path: &Path) -> io::Result<()> {
        if self.socket.as_deref() == Some(path) {
            return Ok(());
        }
        Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!(
                "this command runs on {}, so it does not use this machine's {}",
                self.machine,
                path.display()
            ),
        ))
    }
}

/// Process-wide, as the command line is: a process runs one command.
static SELECTED: RwLock<Option<Selected>> = RwLock::new(None);

/// This process runs its command on `machine`, through `socket` and nothing else.
pub fn select(machine: &str, socket: Option<&Path>) {
    let selected = Selected { machine: machine.to_owned(), socket: socket.map(Path::to_owned) };
    *SELECTED.write().unwrap_or_else(PoisonError::into_inner) = Some(selected);
}

/// `read` with the gate open: to ask this machine's acpmux about the way there.
pub fn while_routing<T>(read: impl FnOnce() -> T) -> T {
    let taken = SELECTED.write().unwrap_or_else(PoisonError::into_inner).take();
    let answer = read();
    *SELECTED.write().unwrap_or_else(PoisonError::into_inner) = taken;
    answer
}

/// Whether this process may connect to the socket at `path`. Every connect asks.
pub fn check(path: &Path) -> io::Result<()> {
    match SELECTED.read().unwrap_or_else(PoisonError::into_inner).as_ref() {
        Some(selected) => selected.check(path),
        None => Ok(()),
    }
}

/// `UnixStream::connect` behind [`check`].
#[cfg(unix)]
pub fn connect(path: impl AsRef<Path>) -> io::Result<std::os::unix::net::UnixStream> {
    check(path.as_ref())?;
    std::os::unix::net::UnixStream::connect(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// One test: the gate is the process's.
    #[test]
    fn only_the_way_to_the_selected_machine_opens() {
        let (own, there) = (Path::new("/run/own.sock"), Path::new("/run/there.sock"));
        assert!(check(own).is_ok(), "no machine is selected");
        select("studio", Some(there));
        assert!(check(there).is_ok());
        let refused = check(own).unwrap_err();
        assert_eq!(refused.kind(), io::ErrorKind::PermissionDenied);
        assert!(refused.to_string().contains("runs on studio"), "{refused}");
        #[cfg(unix)]
        for connect in [crate::connect(own), connect(own)] {
            assert_eq!(connect.unwrap_err().kind(), io::ErrorKind::PermissionDenied);
        }
        assert!(while_routing(|| check(own)).is_ok());
        assert!(check(own).is_err(), "closed again after the read");
        select("studio", None);
        assert!(check(there).is_err());
    }
}
