//! Numbers and names of the overlay: which path holds which inode number, the manifest's and the
//! disk's, and the lookups of one name that settle them.

use super::*;

impl Overlay {
    pub(super) fn path_of(&self, ino: u64) -> Result<String, i32> {
        let inner = self.lock();
        if let Some(path) = inner.paths.get(&ino) {
            return Ok(path.clone());
        }
        if inner.dead.contains(&ino) {
            return Err(ENOENT);
        }
        drop(inner);
        let index = ino.checked_sub(1).and_then(|index| u32::try_from(index).ok()).ok_or(ENOENT)?;
        // Head paths: index + 1; rest from counter.
        if (index as usize) < self.manifest.head_len() {
            Ok(self.manifest.path_of(index))
        } else {
            Err(ENOENT)
        }
    }

    /// `path`'s number: its own, else the manifest's if free, else new.
    pub(super) fn name_ino(&self, inner: &mut Inner, path: &str) -> u64 {
        if let Some(ino) = inner.inos.get(path) {
            return *ino;
        }
        if let Some(index) =
            self.manifest.resolve(path).filter(|index| (*index as usize) < self.manifest.head_len())
        {
            let ino = u64::from(index) + 1;
            if !inner.paths.contains_key(&ino) && !inner.dead.contains(&ino) {
                return ino;
            }
        }
        let ino = inner.next;
        inner.next = inner.next.saturating_add(1);
        inner.paths.insert(ino, path.to_owned());
        inner.inos.insert(path.to_owned(), ino);
        ino
    }

    /// The number the file at `path` has now, with disk identity `key`: the name's own, else
    /// the disk-inode entry when it is a number that answers to this name. A bare disk-inode
    /// entry can be a deleted file's, kept after the disk gave its inode number to this one.
    pub(super) fn number_now(inner: &Inner, path: &str, key: (u64, u64)) -> Option<u64> {
        inner.inos.get(path).copied().or_else(|| {
            inner
                .by_upper
                .get(&key)
                .copied()
                .filter(|ino| inner.paths.get(ino).is_some_and(|at| at == path))
        })
    }

    /// The number of `path`, which is `node`.
    pub(super) fn ino_of(&self, path: &str, node: &Node) -> u64 {
        let mut inner = self.lock();
        let Node::Upper(stat) = node else { return self.name_ino(&mut inner, path) };
        // `node` was read before the lock: another thread may have deleted or moved the file
        // since, and a number given to a name that no longer holds it would stay behind for the
        // next file of that name. So read the name again under the lock.
        let Ok(now) = self.upper.stat(path) else {
            // Gone: a number nothing keeps, for the caller's answer about the file it saw.
            let ino = inner.next;
            inner.next = inner.next.saturating_add(1);
            return ino;
        };
        let stat = if (now.dev, now.ino) == (stat.dev, stat.ino) { stat } else { &now };
        // A folder has no other names, however many links its `..` entries make.
        let nlink = if stat.is_dir() { 1 } else { stat.nlink };
        Self::upper_ino(self, &mut inner, path, (stat.dev, stat.ino), nlink)
    }

    pub(super) fn upper_ino(
        &self,
        inner: &mut Inner,
        path: &str,
        key: (u64, u64),
        nlink: u32,
    ) -> u64 {
        if let Some(ino) = inner.by_upper.get(&key).copied() {
            // The disk reuses a freed file's number for the next new file, so a hit is that
            // file only when this name has the number already or the file has other names;
            // else it is a stale entry (its file was deleted a moment ago): drop it.
            if inner.inos.get(path) == Some(&ino) {
                return ino;
            }
            // A deleted file's number has no name left (`forget_name` drops it, under the same
            // lock as the delete), so a number with a name and other names is a hard link.
            // (A manifest number has no `paths` entry until renamed; it is live until `dead`.)
            let live = inner.paths.contains_key(&ino)
                || (ino <= self.manifest.head_len() as u64 && !inner.dead.contains(&ino));
            if nlink > 1 && live {
                // Another name of a hard-linked file: remember it under this name too.
                inner.inos.insert(path.to_owned(), ino);
                return ino;
            }
            inner.by_upper.remove(&key);
        }
        let ino = self.name_ino(inner, path);
        inner.by_upper.insert(key, ino);
        ino
    }

    /// The path the number of `ino` now answers to, when `gone` was its name.
    pub(super) fn repoint(&self, inner: &mut Inner, ino: u64, gone: &str) {
        let primary = inner.paths.get(&ino).cloned().or_else(|| {
            ino.checked_sub(1)
                .and_then(|index| u32::try_from(index).ok())
                .filter(|index| (*index as usize) < self.manifest.head_len())
                .map(|index| self.manifest.path_of(index))
        });
        if primary.as_deref() != Some(gone) {
            return;
        }
        let other = inner.inos.iter().find(|(path, at)| **at == ino && *path != gone);
        if let Some((other, _)) = other {
            let other = other.clone();
            inner.paths.insert(ino, other);
        }
    }

    /// `last`: final name, so the number dies.
    pub(super) fn forget_name(&self, path: &str, ino: u64, upper: Option<(u64, u64)>, last: bool) {
        let mut inner = self.lock();
        self.forget_in(&mut inner, path, ino, upper, last);
    }

    pub(super) fn forget_in(
        &self,
        inner: &mut Inner,
        path: &str,
        ino: u64,
        upper: Option<(u64, u64)>,
        last: bool,
    ) {
        inner.inos.remove(path);
        // A number that answers to another name now (a stale entry of this one) lives on.
        let elsewhere = inner.paths.get(&ino).is_some_and(|at| at != path);
        if last && !elsewhere {
            inner.paths.remove(&ino);
            // Counter numbers never repeat; only manifest ones could, so keep just those.
            if ino <= self.manifest.head_len() as u64 {
                inner.dead.insert(ino);
            }
        } else {
            self.repoint(inner, ino, path);
        }
        // Only this file's own entry: the disk may already have given its number to a new
        // file that another thread numbered since.
        if last && let Some(key) = upper.filter(|key| inner.by_upper.get(key) == Some(&ino)) {
            inner.by_upper.remove(&key);
        }
    }

    /// Whether `path` or a folder above it is whited out.
    pub(super) fn hidden(inner: &Inner, path: &str) -> bool {
        let mut at = path;
        loop {
            if inner.whiteouts.contains(at) {
                return true;
            }
            match at.rfind('/') {
                Some(cut) => at = at.get(..cut).unwrap_or_default(),
                None => return false,
            }
        }
    }

    /// The lower entry at `path`, when the agent has not hidden it.
    pub(super) fn lower(&self, path: &str) -> Option<u32> {
        if !path.is_empty() && Self::hidden(&self.lock(), path) {
            return None;
        }
        self.manifest.resolve(path)
    }

    /// Whether the manifest has a folder at `path` the agent has not hidden. A folder made over
    /// a deleted lower file is the agent's own and moves freely: only a lower folder is EXDEV.
    pub(super) fn lower_folder(&self, path: &str) -> bool {
        self.lower(path)
            .and_then(|index| self.manifest.entry(index))
            .is_some_and(|entry| entry.kind == Kind::Dir)
    }

    pub(super) fn node(&self, path: &str) -> Option<Node> {
        if let Ok(stat) = self.upper.stat(path) {
            return Some(Node::Upper(stat));
        }
        self.lower(path).map(Node::Lower)
    }

    pub(super) fn attr_of(&self, ino: u64, node: &Node) -> Attr {
        let (uid, gid) = self.owner;
        match node {
            Node::Upper(stat) => Self::upper_attr(ino, stat),
            Node::Lower(index) => {
                let kind = self
                    .manifest
                    .entry(*index)
                    .map_or(Type::Dir, |entry| Type::of_kind(entry.kind));
                let stat = self.stat_of(*index).map(|(stat, _)| stat);
                let size = stat.map_or(0, |stat| stat.size);
                let mtime = stat.map_or(0, |stat| stat.mtime_ns);
                Attr {
                    ino,
                    kind,
                    size,
                    blocks: size.div_ceil(512),
                    mode: stat.map_or(0o755, |stat| stat.mode),
                    atime_ns: mtime,
                    mtime_ns: mtime,
                    ctime_ns: mtime,
                    nlink: if kind == Type::Dir { 2 } else { 1 },
                    uid,
                    gid,
                    rdev: 0,
                    upper: false,
                }
            }
        }
    }

    pub(super) fn upper_attr(ino: u64, stat: &Stat) -> Attr {
        Attr {
            ino,
            kind: Type::of_mode(stat.mode),
            size: stat.size,
            blocks: stat.blocks,
            mode: stat.mode & 0o7777,
            atime_ns: stat.atime_ns,
            mtime_ns: stat.mtime_ns,
            ctime_ns: stat.ctime_ns,
            nlink: stat.nlink,
            uid: stat.uid,
            gid: stat.gid,
            rdev: stat.rdev,
            upper: true,
        }
    }

    /// [`Version`] now; `None` for non-files.
    pub fn version(&self, ino: u64) -> Result<Option<Version>, i32> {
        let path = self.path_of(ino)?;
        Ok(match self.node(&path).ok_or(ENOENT)? {
            Node::Upper(stat) if stat.format() == fmt::S_IFREG => Some(Version::Upper {
                dev: stat.dev,
                ino: stat.ino,
                size: stat.size,
                mtime_ns: stat.mtime_ns,
                ctime_ns: stat.ctime_ns,
            }),
            Node::Upper(_) => None,
            Node::Lower(index) => {
                let file = self.manifest.entry(index).is_some_and(|entry| entry.kind == Kind::File);
                self.stat_of(index).filter(|_| file).map(|(stat, _)| Version::Lower {
                    entry: index,
                    size: stat.size,
                    mtime_ns: stat.mtime_ns,
                })
            }
        })
    }

    pub(super) fn attr(&self, path: &str, node: &Node) -> Attr {
        let ino = self.ino_of(path, node);
        self.attr_of(ino, node)
    }

    pub(super) fn kind(node: &Node, manifest: &Lower) -> Type {
        match node {
            Node::Upper(stat) => Type::of_mode(stat.mode),
            Node::Lower(index) => {
                manifest.entry(*index).map_or(Type::Dir, |entry| Type::of_kind(entry.kind))
            }
        }
    }

    pub(super) fn child(&self, parent: u64, name: &str) -> Result<(String, String), i32> {
        if name.is_empty() || name == "." || name == ".." || name.contains('/') {
            return Err(EINVAL);
        }
        // FUSE passes long names; disks refuse.
        if name.len() > NAME_MAX {
            return Err(ENAMETOOLONG);
        }
        let parent = self.path_of(parent)?;
        let node = self.node(&parent).ok_or(ENOENT)?;
        if Self::kind(&node, &self.manifest) != Type::Dir {
            return Err(ENOTDIR);
        }
        let child = join(&parent, name);
        Ok((parent, child))
    }

    pub(super) fn set_whiteout(&self, path: &str, on: bool) -> Result<(), i32> {
        let mut inner = self.lock();
        let changed =
            if on { inner.whiteouts.insert(path.to_owned()) } else { inner.whiteouts.remove(path) };
        if !changed {
            return Ok(());
        }
        // One append per change (crash-atomic), not a full rewrite.
        let entry = if on { format!("{path}\0") } else { format!("/{path}\0") };
        if self.append_whiteouts(&inner, entry.as_bytes(), 1) {
            return Ok(());
        }
        let saved = self.write_whiteouts(&inner);
        if saved.is_err() {
            // Full disk: on-disk state unchanged; match memory to it.
            if on {
                inner.whiteouts.remove(path);
            } else {
                inner.whiteouts.insert(path.to_owned());
            }
        }
        saved
    }

    /// Clears `path`'s whiteout for a new entry; a lower folder's names stay hidden (opaque, like
    /// overlayfs).
    pub(super) fn unhide(&self, path: &str) -> Result<(), i32> {
        let mut inner = self.lock();
        if !inner.whiteouts.contains(path) {
            return Ok(());
        }
        // One append, tombstone last: a crash keeps it deleted, never with old names.
        let mut entries = Vec::new();
        let mut added = Vec::new();
        if let Some(index) = self.manifest.resolve(path) {
            for (_, entry) in self.manifest.children(index) {
                let child = join(path, &entry.name);
                if inner.whiteouts.insert(child.clone()) {
                    entries.extend_from_slice(child.as_bytes());
                    entries.push(0);
                    added.push(child);
                }
            }
        }
        inner.whiteouts.remove(path);
        entries.push(b'/');
        entries.extend_from_slice(path.as_bytes());
        entries.push(0);
        if self.append_whiteouts(&inner, &entries, added.len().saturating_add(1)) {
            return Ok(());
        }
        let written = self.write_whiteouts(&inner);
        if written.is_err() {
            // What the file on disk still says: the path stays deleted.
            for child in &added {
                inner.whiteouts.remove(child);
            }
            inner.whiteouts.insert(path.to_owned());
        }
        written
    }

    pub(super) fn scratch_path(&self) -> PathBuf {
        // Per-overlay prefix: an old overlay's late fetch can't reuse a scratch name.
        let n = self.temp.fetch_add(1, Ordering::Relaxed);
        self.scratch.join(format!("t{:x}-{n}", self.temp_prefix))
    }
}
