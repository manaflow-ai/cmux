use super::*;

pub(crate) fn hex(bytes: &[u8]) -> String {
    base::hex_lower(bytes)
}

/// A machine file copied into the staging folder, by its name there.
pub(crate) struct Staged {
    pub(crate) name: String,
    pub(crate) sha256: String,
    pub(crate) permissions: u32,
    pub(crate) revision: String,
}

impl Staged {
    pub(crate) fn pushed(self) -> Pushed {
        Pushed { sha256: self.sha256, permissions: self.permissions, revision: self.revision }
    }
}

/// This pull's own folder, removed when the pull ends, unless it holds a
/// file a failed pull could not put back (or the pull panicked).
pub(crate) struct Staging(pub(crate) PathBuf, std::cell::Cell<u64>, std::cell::Cell<bool>);

impl Staging {
    pub(crate) fn make(parent: &Path) -> anyhow::Result<Self> {
        // A name of its own: a folder a failed pull kept is never reused.
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |since| since.as_nanos());
        let path = parent.join(format!(".cmux-sync-pull-{}-{nanos}", std::process::id()));
        std::fs::DirBuilder::new()
            .mode(0o700)
            .create(&path)
            .with_context(|| format!("cannot make {}", path.display()))?;
        Ok(Self(path, std::cell::Cell::new(0), std::cell::Cell::new(false)))
    }

    /// Keeps the folder when the pull ends.
    pub(crate) fn keep(&self) {
        self.2.set(true);
    }

    /// Writes `bytes` here with `permissions`; its name and SHA-256.
    pub(crate) fn stage_bytes(
        &self,
        bytes: &[u8],
        permissions: u32,
    ) -> anyhow::Result<(String, String)> {
        let number = self.1.get() + 1;
        self.1.set(number);
        let name = format!("file-{number}");
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(self.0.join(&name))?;
        file.write_all(bytes)?;
        file.set_permissions(std::fs::Permissions::from_mode(permissions))?;
        file.sync_all()?;
        Ok((name, hex(&Sha256::digest(bytes))))
    }

    /// Copies this Mac's blob at `blob` here with `permissions`, checked
    /// against `sha256`; its name here.
    pub(crate) fn copy_in(
        &self,
        blob: &Path,
        sha256: &str,
        permissions: u32,
    ) -> anyhow::Result<String> {
        let number = self.1.get() + 1;
        self.1.set(number);
        let name = format!("file-{number}");
        let path = self.0.join(&name);
        let mut source = std::fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW)
            .open(blob)
            .with_context(|| format!("cannot read {}", blob.display()))?;
        let file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&path)?;
        let mut out = Hashing { file, hasher: Sha256::new() };
        std::io::copy(&mut source, &mut out)?;
        if hex(&out.hasher.finalize()) != sha256 {
            bail!("{} is not the file it names", blob.display());
        }
        out.file.set_permissions(std::fs::Permissions::from_mode(permissions))?;
        out.file.sync_all()?;
        Ok(name)
    }

    /// Copies the machine's file at `target` here, with its hash, synced
    /// permissions and revision, streamed to disk. Its revision is read
    /// before and after; a file that changed meanwhile is read again.
    pub(crate) fn stage(&self, remote: &mut Remote, target: &str) -> anyhow::Result<Staged> {
        for _ in 0..3 {
            let stat = remote.stat(target)?.with_context(|| format!("{target} went away"))?;
            if stat.get("kind").and_then(Value::as_str) != Some("file") {
                bail!("{target} is no longer a file");
            }
            let revision =
                stat.get("revision").and_then(Value::as_str).unwrap_or_default().to_string();
            let mode = stat.get("mode_display").and_then(Value::as_str).map_or(0o644, mode_bits);
            let permissions = local::permissions_of(mode);
            let number = self.1.get() + 1;
            self.1.set(number);
            let name = format!("file-{number}");
            let path = self.0.join(&name);
            let file = std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&path)?;
            let mut out = Hashing { file, hasher: Sha256::new() };
            remote.read_into(target, &mut out)?.with_context(|| format!("{target} went away"))?;
            let after = remote.stat(target)?;
            if after.as_ref().and_then(|stat| stat["revision"].as_str()) != Some(revision.as_str())
            {
                drop(out);
                let _ = std::fs::remove_file(&path);
                continue;
            }
            out.file.set_permissions(std::fs::Permissions::from_mode(permissions))?;
            out.file.sync_all()?;
            let sha256 = hex(&out.hasher.finalize());
            return Ok(Staged { name, sha256, permissions, revision });
        }
        bail!("{target} kept changing while it was read")
    }
}

/// A file that hashes what is written to it.
pub(crate) struct Hashing {
    pub(crate) file: std::fs::File,
    pub(crate) hasher: Sha256,
}

impl Write for Hashing {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        let written = self.file.write(bytes)?;
        if let Some(chunk) = bytes.get(..written) {
            self.hasher.update(chunk);
        }
        Ok(written)
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.file.flush()
    }
}

impl Drop for Staging {
    fn drop(&mut self) {
        if self.2.get() || std::thread::panicking() {
            return;
        }
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// `rwxr-xr-x` back to its bits.
pub(crate) fn mode_bits(display: &str) -> u32 {
    if display.is_ascii() {
        return display
            .as_bytes()
            .iter()
            .take(9)
            .fold(0, |mode, &b| (mode << 1) | u32::from(b != b'-'));
    }
    display.chars().take(9).fold(0, |mode, c| (mode << 1) | u32::from(c != '-'))
}

/// The error code of a pull failure.
pub(crate) fn failure_code(error: &anyhow::Error) -> String {
    if let Some(code) = super::super::sync_back::code_of(error) {
        return code.into();
    }
    if error.downcast_ref::<base::NoBase>().is_some() {
        return "sync_no_base".into();
    }
    if error.downcast_ref::<base::Mismatch>().is_some() {
        return "sync_base_mismatch".into();
    }
    if error.downcast_ref::<remote::UnsafeName>().is_some() {
        return "sync_unsafe_name".into();
    }
    remote::refusal_code(error).unwrap_or("sync_failed").to_string()
}
