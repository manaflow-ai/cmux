//! Safari setup in the short-lived, separately staged cmux helper. Only the
//! verified parent may request the predefined bookmark and history stores.
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

pub const MODE: &str = "__safari-import";
const MAX_BYTES: u64 = 128 * 1024 * 1024;

#[derive(Clone, Copy)]
enum Store {
    Bookmarks,
    History,
    HistoryWal,
}

impl Store {
    fn name(self) -> &'static str {
        match self {
            Self::Bookmarks => "Bookmarks.plist",
            Self::History => "History.db",
            Self::HistoryWal => "History.db-wal",
        }
    }

    fn probe(self, directory: &Path) -> &'static str {
        match self.open(directory) {
            Ok(_) => "readable",
            Err(e) if e.kind() == io::ErrorKind::PermissionDenied => "denied",
            Err(e) if e.kind() == io::ErrorKind::NotFound => "absent",
            Err(_) => "unavailable",
        }
    }

    fn open(self, directory: &Path) -> io::Result<File> {
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW_ANY | libc::O_NONBLOCK)
            .open(directory.join(self.name()))?;
        let metadata = file.metadata()?;
        if !metadata.is_file() || metadata.len() > MAX_BYTES {
            return Err(io::Error::other("unsupported Safari store"));
        }
        Ok(file)
    }
}

pub fn run(args: &[String]) -> i32 {
    if crate::webrtc_child::check_import_parent().is_err() {
        return 3;
    }
    let Some(home) = std::env::home_dir() else {
        return 1;
    };
    let directory = home.join("Library/Safari");
    match respond(args, &directory, &mut io::stdout().lock()) {
        Ok(()) => 0,
        Err(_) => 1,
    }
}

fn respond(args: &[String], directory: &Path, output: &mut impl Write) -> io::Result<()> {
    let store = match args {
        [verb] if verb == "probe" => {
            let bookmarks = Store::Bookmarks.probe(directory);
            let history = match Store::History.probe(directory) {
                "readable" => match Store::HistoryWal.probe(directory) {
                    "absent" | "readable" => "readable",
                    other => other,
                },
                other => other,
            };
            return writeln!(output, "{{\"bookmarks\":\"{bookmarks}\",\"history\":\"{history}\"}}");
        }
        [key] if key == "bookmarks" => Store::Bookmarks,
        [key] if key == "history" => Store::History,
        [key] if key == "history-wal" => Store::HistoryWal,
        _ => return Err(io::Error::other("unknown import request")),
    };
    let mut file = match store.open(directory) {
        Ok(file) => file.take(MAX_BYTES + 1),
        // A missing WAL is normal. Report all other errors to the importer.
        Err(e) if matches!(store, Store::HistoryWal) && e.kind() == io::ErrorKind::NotFound => {
            return Ok(());
        }
        Err(e) => return Err(e),
    };
    if io::copy(&mut file, output)? > MAX_BYTES {
        return Err(io::Error::other("store grew during import"));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn probe_and_import_use_the_same_fixed_stores() -> io::Result<()> {
        let dir = std::env::temp_dir()
            .canonicalize()?
            .join(format!("cmux-safari-test-{}", std::process::id()));
        std::fs::create_dir(&dir)?;
        std::fs::write(dir.join("Bookmarks.plist"), b"synthetic bookmarks")?;
        std::os::unix::fs::symlink(dir.join("Bookmarks.plist"), dir.join("History.db"))?;
        let mut output = Vec::new();
        respond(&["probe".into()], &dir, &mut output)?;
        assert_eq!(output, b"{\"bookmarks\":\"readable\",\"history\":\"unavailable\"}\n");
        output.clear();
        for key in ["history", "cookies", "../Bookmarks.plist", "Bookmarks.plist"] {
            assert!(respond(&[key.into()], &dir, &mut output).is_err());
            assert!(output.is_empty());
        }
        respond(&["bookmarks".into()], &dir, &mut output)?;
        assert_eq!(output, b"synthetic bookmarks");
        output.clear();
        respond(&["history-wal".into()], &dir, &mut output)?;
        assert!(output.is_empty());
        let wal = File::create(dir.join("History.db-wal"))?;
        wal.set_len(MAX_BYTES + 1)?;
        assert_eq!(Store::HistoryWal.probe(&dir), "unavailable");
        assert!(respond(&["history-wal".into()], &dir, &mut output).is_err());
        assert!(output.is_empty());
        std::fs::remove_dir_all(dir)
    }
}
