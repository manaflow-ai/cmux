//! Filesystem trait shared between the full publisher and lean listener inference.

use std::io;
use std::path::{Path, PathBuf};

/// Files: the version store and its logs (and, in the agent, the process table it reads).
pub trait Fs {
    fn read(&self, path: &Path) -> io::Result<Vec<u8>>;
    fn read_link(&self, path: &Path) -> io::Result<PathBuf>;
    /// The names in `dir` (not paths), in any order.
    fn list(&self, dir: &Path) -> io::Result<Vec<String>>;
    /// Replaces `path` whole (write to a sibling, then rename), creating its parents.
    fn write(&self, path: &Path, bytes: &[u8]) -> io::Result<()>;
}
