//! Rename and exchange: the moves of names, with the numbers lock spanning each syscall and the
//! forgetting of what it replaced (see `Overlay::remove`).

use super::*;

impl Overlay {
    /// rename(2), with `RENAME_NOREPLACE` or `RENAME_EXCHANGE` in `flags`.
    pub fn rename(
        &self,
        parent: u64,
        name: &str,
        new_parent: u64,
        new_name: &str,
        flags: u32,
    ) -> Result<(), i32> {
        let _mutation = self.mutation.enter()?;
        let (_, from) = self.child(parent, name)?;
        let (to_parent, to) = self.child(new_parent, new_name)?;
        let exchange = flags & RENAME_EXCHANGE != 0;
        let noreplace = flags & RENAME_NOREPLACE != 0;
        if flags & !(RENAME_EXCHANGE | RENAME_NOREPLACE) != 0 || (exchange && noreplace) {
            return Err(EINVAL);
        }
        let node = self.node(&from).ok_or(ENOENT)?;
        let target = self.node(&to);
        if exchange && target.is_none() {
            return Err(ENOENT);
        }
        if noreplace && target.is_some() {
            return Err(EEXIST);
        }
        if from == to {
            return Ok(());
        }
        // A folder can never move below itself.
        if to.starts_with(&format!("{from}/")) || (exchange && from.starts_with(&format!("{to}/")))
        {
            return Err(EINVAL);
        }
        let is_dir = Self::kind(&node, &self.manifest) == Type::Dir;
        // Lower folder moves: EXDEV, tools copy.
        if is_dir && self.lower_folder(&from) {
            return Err(EXDEV);
        }
        if exchange {
            return self.exchange(&from, &to, &to_parent, node, target);
        }
        let mut replaced = None;
        if let Some(target) = target {
            let target_dir = Self::kind(&target, &self.manifest) == Type::Dir;
            match (is_dir, target_dir) {
                (false, true) => return Err(EISDIR),
                (true, false) => return Err(ENOTDIR),
                (true, true) => {
                    if !self.readdir(self.ino_of(&to, &target))?.is_empty() {
                        return Err(ENOTEMPTY);
                    }
                    if self.lower_folder(&to) {
                        return Err(EXDEV);
                    }
                }
                (false, false) => {}
            }
            // Two names of one file: rename does nothing.
            if let (Node::Upper(a), Node::Upper(b)) = (&node, &target)
                && (a.dev, a.ino) == (b.dev, b.ino)
            {
                return Ok(());
            }
            replaced = Some((self.ino_of(&to, &target), target));
        }
        self.ensure_upper(&from)?;
        let moved_node = self.node(&from).ok_or(ENOENT)?;
        let moved = self.ino_of(&from, &moved_node);
        self.upper_folder(&to_parent)?;
        let from_parent = Self::parent_of(&from).to_owned();
        // The numbers lock spans the rename, the forgetting of what it replaced and the moving
        // of the names (see `remove`). What the rename moves and replaces is read again under
        // the lock: another thread may have changed either name since the checks above.
        let mut inner = self.lock();
        let moved = self
            .upper
            .stat(&from)
            .ok()
            .and_then(|stat| Self::number_now(&inner, &from, (stat.dev, stat.ino)))
            .unwrap_or(moved);
        let replaced_now = match self.upper.stat(&to) {
            Ok(stat) => {
                let key = (stat.dev, stat.ino);
                let ino = Self::number_now(&inner, &to, key);
                ino.map(|ino| (ino, Some(key), stat.is_dir() || stat.nlink <= 1))
            }
            Err(_) => replaced.as_ref().map(|(ino, _)| (*ino, None, true)),
        };
        self.in_folder(&from_parent, || {
            self.in_folder(&to_parent, || self.upper.rename(&from, &to, 0))
        })?;
        if let Some((ino, key, last)) = replaced_now {
            self.forget_in(&mut inner, &to, ino, key, last);
        }
        self.move_names_in(&mut inner, &from, &to, moved);
        drop(inner);
        self.hide_lower(&from)?;
        self.unhide(&to)?;
        Ok(())
    }

    /// Keeps numbers of the moved path's tree.
    pub(super) fn move_names(&self, from: &str, to: &str, moved: u64) {
        let mut inner = self.lock();
        self.move_names_in(&mut inner, from, to, moved);
    }

    pub(super) fn move_names_in(&self, inner: &mut Inner, from: &str, to: &str, moved: u64) {
        let prefix = format!("{from}/");
        let below = names_below(&inner.inos, &prefix);
        inner.inos.remove(from);
        inner.paths.insert(moved, to.to_owned());
        inner.inos.insert(to.to_owned(), moved);
        for (path, ino) in below {
            let renamed = format!("{to}/{}", path.get(prefix.len()..).unwrap_or_default());
            inner.inos.remove(&path);
            inner.paths.insert(ino, renamed.clone());
            inner.inos.insert(renamed, ino);
        }
    }

    pub(super) fn exchange(
        &self,
        from: &str,
        to: &str,
        to_parent: &str,
        node: Node,
        target: Option<Node>,
    ) -> Result<(), i32> {
        let target = target.ok_or(ENOENT)?;
        if Self::kind(&target, &self.manifest) == Type::Dir && self.lower_folder(to) {
            return Err(EXDEV);
        }
        let (a, b) = (self.ino_of(from, &node), self.ino_of(to, &target));
        self.ensure_upper(from)?;
        self.ensure_upper(to)?;
        self.upper_folder(to_parent)?;
        // The numbers lock spans the exchange and the swapping of the names, and what is
        // exchanged is read again under it: another thread may have moved either name since.
        let mut inner = self.lock();
        let now = |name: &str, was: u64| {
            self.upper
                .stat(name)
                .ok()
                .and_then(|stat| Self::number_now(&inner, name, (stat.dev, stat.ino)))
                .unwrap_or(was)
        };
        let (a, b) = (now(from, a), now(to, b));
        self.upper.rename(from, to, RENAME_EXCHANGE)?;
        // Swap the two names' numbers (and everything below each).
        let temp = format!("\0exchange\0{a}");
        self.move_names_in(&mut inner, from, &temp, a);
        self.move_names_in(&mut inner, to, from, b);
        self.move_names_in(&mut inner, &temp, to, a);
        Ok(())
    }
}
