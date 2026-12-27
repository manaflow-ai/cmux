//! Private, inode-checked temporary files. No caller-supplied path is accepted.

use std::ffi::{CStr, CString};
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::fs::{FileExt, MetadataExt, OpenOptionsExt};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const RECEIPT_NAME: &CStr = c".receipt";
/// Where a new receipt is written and synced before it is renamed over
/// `.receipt`; only a crash between the two can leave it behind.
const NEXT_RECEIPT: &CStr = c".receipt-next";
const CLEANUP_IMAGE: &CStr = c".cleanup-image";
const CLEANUP_RECEIPT: &CStr = c".cleanup-receipt";
const CLEANUP_RECEIPT_NEXT: &CStr = c".cleanup-receipt-next";
const MAX_RECEIPT_BYTES: usize = 1024;
const HEX_DIGITS: &[u8; 16] = b"0123456789abcdef";

/// Wall-clock seconds since the Unix epoch, the unit a receipt records its
/// expiry in. Every daemon sharing the per-UID storage compares receipts with
/// the same clock; tests drive a manual one so twelve-minute windows run
/// without sleeping.
#[derive(Clone, Default)]
pub(crate) struct WallClock(Option<Arc<AtomicU64>>);

impl WallClock {
    pub(crate) fn now(&self) -> u64 {
        match &self.0 {
            Some(manual) => manual.load(Ordering::SeqCst),
            None => SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs(),
        }
    }

    #[cfg(test)]
    pub(crate) fn manual(start: u64) -> Self {
        Self(Some(Arc::new(AtomicU64::new(start))))
    }

    #[cfg(test)]
    pub(crate) fn advance(&self, seconds: u64) {
        if let Some(manual) = &self.0 {
            manual.fetch_add(seconds, Ordering::SeqCst);
        }
    }
}

#[derive(Clone, serde::Serialize, serde::Deserialize)]
struct Receipt {
    version: u8,
    ownership: [u8; 16],
    directory_device: u64,
    directory_inode: u64,
    file_device: u64,
    file_inode: u64,
    name: String,
    expires: u64,
}

#[derive(PartialEq, Eq)]
enum EntryOwnership {
    Owned,
    Foreign,
    Absent,
    Unavailable,
}

/// Small stack-backed `Write` sink for serializing JSON receipts in a single
/// `write(2)` syscall (spills to `heap` only if a receipt exceeds 512 bytes).
struct ReceiptBuf {
    stack: [u8; 512],
    len: usize,
    heap: Vec<u8>,
}

impl ReceiptBuf {
    fn new() -> Self {
        Self { stack: [0u8; 512], len: 0, heap: Vec::new() }
    }

    fn as_slice(&self) -> &[u8] {
        if self.heap.is_empty() {
            self.stack.get(..self.len).unwrap_or(&[])
        } else {
            self.heap.as_slice()
        }
    }
}

impl Write for ReceiptBuf {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        if self.heap.is_empty() {
            if let Some(end) = self.len.checked_add(data.len())
                && let Some(dst) = self.stack.get_mut(self.len..end)
            {
                dst.copy_from_slice(data);
                self.len = end;
                return Ok(data.len());
            }
            self.heap.reserve(self.len.saturating_add(data.len()));
            self.heap.extend_from_slice(self.stack.get(..self.len).unwrap_or(&[]));
        }
        self.heap.extend_from_slice(data);
        Ok(data.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn write_receipt(file: &mut File, record: &Receipt) -> io::Result<()> {
    let mut buf = ReceiptBuf::new();
    serde_json::to_writer(&mut buf, record)?;
    file.write_all(buf.as_slice())
}

/// Reads and parses a bounded receipt file in a single `read(2)` syscall (on
/// normal regular files) rather than `serde_json::from_reader`'s byte-at-a-time
/// unbuffered reads.
fn read_receipt(mut file: &File) -> Option<Receipt> {
    let stat = file.metadata().ok()?;
    let expected_len = usize::try_from(stat.len()).ok()?;
    if !stat.is_file() || expected_len > MAX_RECEIPT_BYTES {
        return None;
    }
    let mut buf = [0u8; MAX_RECEIPT_BYTES + 1];
    let mut total = 0usize;
    loop {
        let dst = buf.get_mut(total..)?;
        if dst.is_empty() {
            return None;
        }
        match file.read(dst) {
            Ok(0) => break,
            Ok(n) => {
                total = total.saturating_add(n);
                if total > MAX_RECEIPT_BYTES {
                    return None;
                }
                if total >= expected_len {
                    break;
                }
            }
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => return None,
        }
    }
    serde_json::from_slice(buf.get(..total)?).ok()
}

fn format_image_dir_name<'a>(random: &[u8; 16], out: &'a mut [u8; 43]) -> &'a str {
    if let Some(prefix) = out.get_mut(..11) {
        prefix.copy_from_slice(b"cmux-image-");
    }
    for (idx, &byte) in random.iter().enumerate() {
        let pos = 11usize.saturating_add(idx.saturating_mul(2));
        if let Some(slot) = out.get_mut(pos) {
            *slot = HEX_DIGITS.get(usize::from(byte >> 4)).copied().unwrap_or(b'0');
        }
        if let Some(slot) = out.get_mut(pos.saturating_add(1)) {
            *slot = HEX_DIGITS.get(usize::from(byte & 0x0f)).copied().unwrap_or(b'0');
        }
    }
    std::str::from_utf8(out).unwrap_or("")
}

pub(crate) struct ImagePasteFile {
    directory: PathBuf,
    directory_handle: File,
    name: CString,
    file: File,
    receipt: File,
    receipt_device: u64,
    receipt_inode: u64,
    record: Receipt,
    cleanup: bool,
}

impl ImagePasteFile {
    #[cfg(test)]
    pub(crate) fn create(extension: &str) -> io::Result<Self> {
        Self::create_in(
            &crate::image_paste_storage::ImagePasteStorage::open()?,
            extension,
            WallClock::default().now().saturating_add(720),
        )
    }

    /// Creates the private file and its durable receipt, which lets a
    /// recovery sweep in any daemon remove the file after `expires`.
    #[cfg(test)]
    pub(crate) fn create_in(
        storage: &crate::image_paste_storage::ImagePasteStorage,
        extension: &str,
        expires: u64,
    ) -> io::Result<Self> {
        if !["png", "jpg", "gif", "webp"].contains(&extension) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "invalid image extension"));
        }
        Self::create_named_in(storage, &format!("clipboard.{extension}"), expires)
    }

    pub(crate) fn valid_filename(name: &str) -> bool {
        !name.is_empty()
            && name.len() <= 255
            && !name.contains(['/', '\\', '\0'])
            && !name.chars().any(char::is_control)
            && ![".", "..", ".receipt", ".receipt-next", ".cleanup-image"].contains(&name)
    }

    pub(crate) fn create_named_in(
        storage: &crate::image_paste_storage::ImagePasteStorage,
        filename: &str,
        expires: u64,
    ) -> io::Result<Self> {
        if !Self::valid_filename(filename) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "invalid filename"));
        }
        // One getrandom(2) call supplies both the directory nonce and ownership token.
        let mut random = [0u8; 32];
        getrandom::fill(&mut random)
            .map_err(|_| io::Error::other("temporary image randomness unavailable"))?;
        let mut dir_nonce = [0u8; 16];
        let mut ownership = [0u8; 16];
        if let (Some(lo), Some(hi)) = (random.get(..16), random.get(16..32)) {
            dir_nonce.copy_from_slice(lo);
            ownership.copy_from_slice(hi);
        }
        let mut dir_name_buf = [0u8; 43];
        let dir_name = format_image_dir_name(&dir_nonce, &mut dir_name_buf);
        let (directory, directory_handle, directory_device, directory_inode) =
            storage.create_directory(dir_name)?;
        let result = (|| {
            let name = CString::new(filename).map_err(io::Error::other)?;
            // The directory descriptor pins the newly created private directory.
            let fd = unsafe {
                libc::openat(
                    directory_handle.as_raw_fd(),
                    name.as_ptr(),
                    libc::O_RDWR
                        | libc::O_CREAT
                        | libc::O_EXCL
                        | libc::O_NOFOLLOW
                        | libc::O_CLOEXEC,
                    0o600,
                )
            };
            if fd < 0 {
                return Err(io::Error::last_os_error());
            }
            // openat returned a new descriptor owned only by this File.
            let file = unsafe { File::from_raw_fd(fd) };
            // The live lease: held while this daemon owns the upload, released
            // by the kernel when it exits or crashes. No sweep in any daemon
            // removes a file it cannot lock, whatever its receipt says.
            if !try_lock(&file) {
                unsafe {
                    libc::unlinkat(directory_handle.as_raw_fd(), name.as_ptr(), 0);
                }
                return Err(io::Error::other("temporary image lock unavailable"));
            }
            let file_metadata = file.metadata()?;
            // The receipt is durable before the first clipboard byte is accepted.
            let receipt_fd = unsafe {
                libc::openat(
                    directory_handle.as_raw_fd(),
                    RECEIPT_NAME.as_ptr(),
                    libc::O_RDWR
                        | libc::O_CREAT
                        | libc::O_EXCL
                        | libc::O_NOFOLLOW
                        | libc::O_CLOEXEC,
                    0o600,
                )
            };
            if receipt_fd < 0 {
                unsafe {
                    libc::unlinkat(directory_handle.as_raw_fd(), name.as_ptr(), 0);
                }
                return Err(io::Error::last_os_error());
            }
            // openat returned a new, owned descriptor.
            let receipt = unsafe { File::from_raw_fd(receipt_fd) };
            let receipt_metadata = receipt.metadata()?;
            let record = Receipt {
                version: 2,
                ownership,
                directory_device,
                directory_inode,
                file_device: file_metadata.dev(),
                file_inode: file_metadata.ino(),
                name: filename.to_owned(),
                expires,
            };
            let mut owned = Self {
                directory: directory.clone(),
                directory_handle,
                name,
                file,
                receipt,
                receipt_device: receipt_metadata.dev(),
                receipt_inode: receipt_metadata.ino(),
                record,
                cleanup: true,
            };
            crate::image_paste_ownership::ImagePasteOwnership::mark(&owned.file, &ownership)?;
            write_receipt(&mut owned.receipt, &owned.record)?;
            owned.receipt.sync_all()?;
            owned.directory_handle.sync_all()?;
            Ok(owned)
        })();
        if result.is_err() {
            let _ = fs::remove_dir(&directory);
        }
        result
    }

    pub(crate) fn append(&mut self, bytes: &[u8]) -> io::Result<()> {
        self.file.write_all(bytes)
    }

    /// Moves the durable expiry a recovery sweep in any daemon honours. The
    /// new receipt is written and synced under a private name, then renamed
    /// over `.receipt`, so a sweep reads the old receipt or the new one and
    /// never a torn one. Only the small receipt is rewritten, never image bytes.
    pub(crate) fn set_expiry(&mut self, expires: u64) -> io::Result<()> {
        if !self.entry_matches_id(RECEIPT_NAME, self.receipt_device, self.receipt_inode) {
            return Err(io::Error::other("temporary image receipt was replaced"));
        }
        if !self.remove_next_receipt() {
            return Err(io::Error::other("stale image receipt cannot be removed"));
        }
        let parent = self.directory_handle.as_raw_fd();
        // The directory descriptor pins this private directory; O_EXCL and
        // O_NOFOLLOW refuse any entry that appeared at the private name.
        let fd = unsafe {
            libc::openat(
                parent,
                NEXT_RECEIPT.as_ptr(),
                libc::O_RDWR | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                0o600,
            )
        };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        // openat returned a new descriptor owned only by this File.
        let mut next = unsafe { File::from_raw_fd(fd) };
        let next_meta = match next.metadata() {
            Ok(meta) => meta,
            Err(error) => {
                let _ = self.cleanup_entry_by_file(NEXT_RECEIPT, &next);
                return Err(error);
            }
        };
        let (next_dev, next_ino) = (next_meta.dev(), next_meta.ino());
        let record = Receipt { expires, ..self.record.clone() };
        let written = write_receipt(&mut next, &record).and_then(|()| next.sync_all());
        if let Err(error) = written {
            let _ = self.cleanup_entry_id(NEXT_RECEIPT, next_dev, next_ino, true);
            return Err(error);
        }
        // Both names are single components of the pinned directory.
        if unsafe { libc::renameat(parent, NEXT_RECEIPT.as_ptr(), parent, RECEIPT_NAME.as_ptr()) }
            != 0
        {
            let error = io::Error::last_os_error();
            let _ = self.cleanup_entry_id(NEXT_RECEIPT, next_dev, next_ino, true);
            return Err(error);
        }
        self.receipt = next;
        self.receipt_device = next_dev;
        self.receipt_inode = next_ino;
        self.record = record;
        self.directory_handle.sync_all()
    }

    /// Removes a receipt a crash left at its private write name, but only one
    /// that carries this file's ownership token. True when none remains.
    fn remove_next_receipt(&self) -> bool {
        // No symlink or blocking special-file open is permitted.
        let fd = unsafe {
            libc::openat(
                self.directory_handle.as_raw_fd(),
                NEXT_RECEIPT.as_ptr(),
                libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK,
            )
        };
        if fd < 0 {
            return io::Error::last_os_error().kind() == io::ErrorKind::NotFound;
        }
        // openat returned a new, owned descriptor.
        let file = unsafe { File::from_raw_fd(fd) };
        let owned =
            read_receipt(&file).is_some_and(|record| record.ownership == self.record.ownership);
        owned && self.cleanup_entry_by_file(NEXT_RECEIPT, &file)
    }

    /// Reads up to 32 header bytes at offset 0 via a single `pread(2)` syscall
    /// into a stack buffer (no `lseek`, no heap allocation).
    pub(crate) fn header_bytes(&self) -> io::Result<([u8; 32], usize)> {
        let mut header = [0u8; 32];
        let count = self.file.read_at(&mut header, 0)?;
        Ok((header, count))
    }

    pub(crate) fn path(&self) -> io::Result<PathBuf> {
        if !self.directory_matches() || !self.file_matches() {
            return Err(io::Error::other("temporary image was replaced"));
        }
        Ok(self.directory.join(&self.record.name))
    }

    fn directory_matches(&self) -> bool {
        fs::symlink_metadata(&self.directory).is_ok_and(|path| {
            path.is_dir()
                && path.dev() == self.record.directory_device
                && path.ino() == self.record.directory_inode
        })
    }

    fn file_matches(&self) -> bool {
        self.entry_matches_id(&self.name, self.record.file_device, self.record.file_inode)
    }

    fn entry_matches_id(&self, name: &CStr, expected_dev: u64, expected_ino: u64) -> bool {
        self.entry_ownership_id(name, expected_dev, expected_ino) == EntryOwnership::Owned
    }

    fn entry_ownership_id(
        &self,
        name: &CStr,
        expected_dev: u64,
        expected_ino: u64,
    ) -> EntryOwnership {
        let mut current = std::mem::MaybeUninit::<libc::stat>::uninit();
        // AT_SYMLINK_NOFOLLOW compares the directory entry itself, never its target.
        let result = unsafe {
            libc::fstatat(
                self.directory_handle.as_raw_fd(),
                name.as_ptr(),
                current.as_mut_ptr(),
                libc::AT_SYMLINK_NOFOLLOW,
            )
        };
        if result != 0 {
            return if io::Error::last_os_error().kind() == io::ErrorKind::NotFound {
                EntryOwnership::Absent
            } else {
                EntryOwnership::Unavailable
            };
        }
        // fstatat initialized current on success.
        let current = unsafe { current.assume_init() };
        // Darwin's dev_t is signed 32-bit; MetadataExt exposes it as u64.
        #[cfg(target_vendor = "apple")]
        let current_device = current.st_dev as u64;
        #[cfg(not(target_vendor = "apple"))]
        let current_device = current.st_dev;
        if current_device == expected_dev
            && current.st_ino == expected_ino
            && current.st_mode & libc::S_IFMT == libc::S_IFREG
        {
            EntryOwnership::Owned
        } else {
            EntryOwnership::Foreign
        }
    }
}

impl ImagePasteFile {
    #[cfg(test)]
    pub(crate) fn recover_one(directory: PathBuf, now: u64) -> Option<(Instant, Self)> {
        // SAFETY: geteuid(2) has no preconditions and never fails.
        let euid = unsafe { libc::geteuid() };
        Self::recover_one_with(directory, now, Instant::now(), euid)
    }

    pub(crate) fn recover_one_with(
        directory: PathBuf,
        now: u64,
        now_inst: Instant,
        euid: u32,
    ) -> Option<(Instant, Self)> {
        let directory_handle = fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC)
            .open(&directory)
            .ok()?;
        let dir = directory_handle.metadata().ok()?;
        if dir.uid() != euid || dir.mode() & 0o777 != 0o700 {
            return None;
        }
        let open_file = |name: &CStr| -> Option<File> {
            // No symlink or blocking special-file open is permitted during recovery.
            let fd = unsafe {
                libc::openat(
                    directory_handle.as_raw_fd(),
                    name.as_ptr(),
                    libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK,
                )
            };
            if fd < 0 { None } else { Some(unsafe { File::from_raw_fd(fd) }) }
        };
        let receipt = open_file(RECEIPT_NAME)?;
        let receipt_stat = receipt.metadata().ok()?;
        let expected_len = usize::try_from(receipt_stat.len()).ok()?;
        if !receipt_stat.is_file() || expected_len > MAX_RECEIPT_BYTES {
            return None;
        }
        let mut receipt_buf = [0u8; MAX_RECEIPT_BYTES + 1];
        let mut total = 0usize;
        let mut receipt_ref = &receipt;
        loop {
            let dst = receipt_buf.get_mut(total..)?;
            if dst.is_empty() {
                return None;
            }
            match receipt_ref.read(dst) {
                Ok(0) => break,
                Ok(n) => {
                    total = total.saturating_add(n);
                    if total > MAX_RECEIPT_BYTES {
                        return None;
                    }
                    if total >= expected_len {
                        break;
                    }
                }
                Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => return None,
            }
        }
        let record: Receipt = serde_json::from_slice(receipt_buf.get(..total)?).ok()?;
        if record.version != 2
            || record.directory_device != dir.dev()
            || record.directory_inode != dir.ino()
            || !Self::valid_filename(&record.name)
        {
            return None;
        }
        let (receipt_device, receipt_inode) = (receipt_stat.dev(), receipt_stat.ino());
        // An interrupted unlink may have left the image at its private
        // quarantine name. The same persistent token must authorize either entry.
        let (name, file) = {
            let check = |c_name: &CStr| -> Option<File> {
                let file = open_file(c_name)?;
                let stat = file.metadata().ok()?;
                (stat.is_file()
                    && stat.dev() == record.file_device
                    && stat.ino() == record.file_inode
                    && crate::image_paste_ownership::ImagePasteOwnership::matches(
                        &file,
                        &record.ownership,
                    ))
                .then_some(file)
            };
            let primary = CString::new(record.name.as_str()).ok()?;
            if let Some(file) = check(&primary) {
                (primary, file)
            } else {
                let file = check(CLEANUP_IMAGE)?;
                (CLEANUP_IMAGE.to_owned(), file)
            }
        };
        let remaining = record.expires.saturating_sub(now).min(720);
        let deadline = now_inst.checked_add(Duration::from_secs(remaining)).unwrap_or(now_inst);
        Some((
            deadline,
            Self {
                directory,
                directory_handle,
                name,
                file,
                receipt,
                receipt_device,
                receipt_inode,
                record,
                cleanup: false,
            },
        ))
    }

    pub(crate) fn directory(&self) -> &std::path::Path {
        &self.directory
    }

    #[cfg(test)]
    pub(crate) fn abandon_for_test(mut self) {
        // Model a crashed process: close descriptors without unlinking files.
        self.cleanup = false;
    }

    fn cleanup_entry_by_file(&self, name: &CStr, expected: &File) -> bool {
        let Ok(meta) = expected.metadata() else {
            return false;
        };
        self.cleanup_entry_id(name, meta.dev(), meta.ino(), true)
    }

    fn cleanup_entry_id(
        &self,
        name: &CStr,
        expected_dev: u64,
        expected_ino: u64,
        verify_before_rename: bool,
    ) -> bool {
        if verify_before_rename && !self.entry_matches_id(name, expected_dev, expected_ino) {
            return false;
        }
        let quarantine = match name.to_bytes() {
            b".receipt" => CLEANUP_RECEIPT,
            b".receipt-next" => CLEANUP_RECEIPT_NEXT,
            _ => CLEANUP_IMAGE,
        };
        let parent = self.directory_handle.as_raw_fd();
        // Move without clobbering, then check what actually moved. A replacement
        // between the initial check and rename is restored instead of deleted.
        if name == quarantine || rename_noreplace(parent, name, quarantine).is_ok() {
            if self.entry_matches_id(quarantine, expected_dev, expected_ino) {
                if unsafe { libc::unlinkat(parent, quarantine.as_ptr(), 0) } == 0 {
                    return true;
                }
                let _ = rename_noreplace(parent, quarantine, name);
            } else {
                // If a newer file occupies the original name, preserve both.
                let _ = rename_noreplace(parent, quarantine, name);
            }
        }
        false
    }
}

/// Takes the file's exclusive advisory lock without waiting. A daemon holds it
/// on every upload it owns (from creation until the upload is dropped, whose
/// drop unlocks it); the kernel releases it when that daemon's descriptor
/// closes, a crash included.
fn try_lock(file: &File) -> bool {
    // The descriptor is live for the duration of this call.
    unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) == 0 }
}

impl ImagePasteFile {
    /// Claims a recovered file for removal. False while another daemon (or
    /// another handle) still owns the upload, so a sweep never removes a live
    /// upload even when its receipt reads as expired: a stale handle, a wall
    /// clock stepped forward or back, or a receipt refresh racing the sweep.
    /// Taking the lock also keeps the owner from coming back while this
    /// handle removes the file, since only the creator ever holds it.
    pub(crate) fn claim_for_removal(&self) -> bool {
        try_lock(&self.file)
    }

    pub(crate) fn remove_owned(&self) -> bool {
        // Retain the receipt on failure so a later recovery sweep can retry.
        // Fast path: check `self.name` first and skip `.cleanup-image` when owned.
        let primary =
            self.entry_ownership_id(&self.name, self.record.file_device, self.record.file_inode);
        match primary {
            EntryOwnership::Owned => {
                if !self.cleanup_entry_id(
                    &self.name,
                    self.record.file_device,
                    self.record.file_inode,
                    false,
                ) {
                    return false;
                }
            }
            EntryOwnership::Unavailable => return false,
            EntryOwnership::Absent | EntryOwnership::Foreign => {
                match self.entry_ownership_id(
                    CLEANUP_IMAGE,
                    self.record.file_device,
                    self.record.file_inode,
                ) {
                    EntryOwnership::Owned => {
                        if !self.cleanup_entry_id(
                            CLEANUP_IMAGE,
                            self.record.file_device,
                            self.record.file_inode,
                            false,
                        ) {
                            return false;
                        }
                    }
                    EntryOwnership::Unavailable => return false,
                    EntryOwnership::Absent | EntryOwnership::Foreign => {
                        // Ownership changed or the file is already gone; preserve replacements.
                    }
                }
            }
        }
        let _ = self.cleanup_entry_id(RECEIPT_NAME, self.receipt_device, self.receipt_inode, true);
        let _ = self.remove_next_receipt();
        if self.directory_matches() {
            let _ = fs::remove_dir(&self.directory);
        }
        true
    }
}

impl Drop for ImagePasteFile {
    fn drop(&mut self) {
        if self.cleanup {
            let _ = self.remove_owned();
        }
        // Unlocked, not only closed: a child the daemon forked meanwhile shares this open file
        // description until it execs, and a close alone leaves the upload's lease (or a sweep's
        // claim) held through that copy, so the next sweep could not claim the file. A handle
        // that never locked (a recovered one that did not claim) holds nothing, and its own
        // description is not the owner's: the unlock never frees another holder's lock.
        let _ = self.file.unlock();
    }
}

// Same descriptor-relative, no-replace primitive used by workspace file mutations.
#[cfg(any(target_os = "linux", target_os = "android"))]
fn rename_noreplace(parent: i32, source: &CStr, target: &CStr) -> io::Result<()> {
    // Both C strings and the directory descriptor remain live through this syscall.
    let result = unsafe {
        libc::syscall(
            libc::SYS_renameat2,
            parent,
            source.as_ptr(),
            parent,
            target.as_ptr(),
            libc::RENAME_NOREPLACE,
        )
    };
    if result == 0 { Ok(()) } else { Err(io::Error::last_os_error()) }
}

#[cfg(target_vendor = "apple")]
fn rename_noreplace(parent: i32, source: &CStr, target: &CStr) -> io::Result<()> {
    // Both C strings and the directory descriptor remain live through this syscall.
    let result = unsafe {
        libc::renameatx_np(parent, source.as_ptr(), parent, target.as_ptr(), libc::RENAME_EXCL)
    };
    if result == 0 { Ok(()) } else { Err(io::Error::last_os_error()) }
}

#[cfg(not(any(target_os = "linux", target_os = "android", target_vendor = "apple")))]
fn rename_noreplace(_parent: i32, _source: &CStr, _target: &CStr) -> io::Result<()> {
    Err(io::Error::other("safe image cleanup is unavailable"))
}

#[cfg(test)]
#[path = "image_paste_file_tests.rs"]
mod tests;
