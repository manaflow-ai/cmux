//! Read back the checkout and preserve opaque Git recovery before source retirement.
use super::*;

// No Git command is run against recovered metadata. In particular, its config/hooks are
// never activated. The archive contains the full common object store (including unreachable
// objects) and the linked worktree's unique metadata, independent of later prune/GC.
const INVENTORY: &str = r#"
import hashlib, json, os, stat, sys, tempfile, shutil, subprocess, tarfile, time
root, action, expected = sys.argv[1:]
if not os.path.isabs(root) or os.path.realpath(root) != root or root in ('/', os.path.expanduser('~')):
    raise RuntimeError('source cleanup requires a physical checkout below the home/root boundary')
def entries(top, skip=()):
    def walk(directory, relative):
        for name in sorted(os.listdir(directory)):
            if not relative and name in skip:
                continue
            path = os.path.join(directory, name)
            rel = os.path.join(relative, name)
            before = os.lstat(path)
            yield path, rel, before
            if stat.S_ISDIR(before.st_mode):
                yield from walk(path, rel)
    yield from walk(top, '')
def digest_entries(rows, metadata=False):
    digest = hashlib.sha256()
    files = size = 0
    def add(value):
        digest.update(len(value).to_bytes(8, 'big')); digest.update(value)
    for path, rel, before in rows:
        if metadata and any(rel == name or rel.endswith('/' + name) for name in ('objects/info/alternates', 'objects/info/http-alternates')) and before.st_size:
            raise RuntimeError('Git alternate object dependency cannot be archived; source retained')
        add(os.fsencode(rel))
        if stat.S_ISLNK(before.st_mode):
            if metadata:
                raise RuntimeError('Git metadata has a symlink dependency; source retained')
            add(b'link'); add(os.fsencode(os.readlink(path)))
        elif stat.S_ISDIR(before.st_mode):
            add(b'dir')
        elif stat.S_ISREG(before.st_mode):
            add(b'file'); add(str(before.st_mode & 0o111).encode())
            h = hashlib.sha256()
            with open(path, 'rb') as stream:
                opened = os.fstat(stream.fileno())
                if (opened.st_dev, opened.st_ino) != (before.st_dev, before.st_ino):
                    raise RuntimeError('entry changed during readback')
                for block in iter(lambda: stream.read(1024 * 1024), b''):
                    h.update(block)
            after = os.lstat(path)
            if (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns):
                raise RuntimeError('entry changed during readback')
            add(h.digest()); files += 1; size += before.st_size
        else:
            raise RuntimeError('checkout or Git metadata contains an unsupported special file')
    return dict(sha256=digest.hexdigest(), files=files, bytes=size)
def inventory(top, git=False):
    if not git:
        return digest_entries(entries(top, ('.git',)))
    def rows():
        path = os.path.join(top, '.git')
        if os.path.lexists(path):
            before = os.lstat(path)
            yield path, '.git', before
            if stat.S_ISDIR(before.st_mode):
                for child, rel, mode in entries(path):
                    yield child, os.path.join('.git', rel), mode
    return digest_entries(rows())
def physical(directory):
    directory = os.path.abspath(directory)
    if os.path.realpath(directory) != directory or not os.path.isdir(directory):
        raise RuntimeError('Git metadata needs physical directory ancestors; source retained')
    return directory
def layout(top):
    pointer = os.path.join(top, '.git')
    if not os.path.lexists(pointer):
        return None
    if os.path.islink(pointer):
        raise RuntimeError('Git pointer is a symlink; source retained')
    standalone = os.path.isdir(pointer)
    if standalone:
        gitdir = physical(pointer)
    else:
        raw = open(pointer, 'rb').read()
        if not raw.startswith(b'gitdir: ') or b'\x00' in raw:
            raise RuntimeError('unsupported Git pointer; source retained')
        value = os.fsdecode(raw[8:].rstrip(b'\r\n'))
        gitdir = physical(os.path.join(top, value))
    commondir = os.path.join(gitdir, 'commondir')
    unique = gitdir if os.path.isfile(commondir) else None
    if unique:
        if os.path.islink(commondir):
            raise RuntimeError('Git commondir is a symlink; source retained')
        common = physical(os.path.join(gitdir, os.fsdecode(open(commondir, 'rb').read().rstrip(b'\r\n'))))
    else:
        common = gitdir
    if not os.path.isfile(os.path.join(gitdir, 'HEAD')) or not os.path.isdir(os.path.join(common, 'objects')):
        raise RuntimeError('Git metadata layout is incomplete; source retained')
    worktrees = os.path.join(common, 'worktrees')
    if standalone and os.path.isdir(worktrees) and os.listdir(worktrees):
        raise RuntimeError('standalone repository still owns linked worktrees; source retained')
    if any(os.environ.get(name) for name in ('GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES')):
        raise RuntimeError('Git object environment dependencies cannot be archived; source retained')
    for name in ('alternates', 'http-alternates'):
        path = os.path.join(common, 'objects', 'info', name)
        if os.path.lexists(path) and (os.path.islink(path) or os.path.getsize(path)):
            raise RuntimeError('Git alternate object dependencies cannot be archived; source retained')
    return dict(common=common, unique=unique, pointer=None if standalone else pointer)
def metadata_rows(info):
    yield 'common', entries(info['common'], ('worktrees',))
    if info['unique']:
        yield 'worktree', entries(info['unique'])
    if info['pointer']:
        p = info['pointer']
        yield 'git-pointer', iter([(p, 'pointer', os.lstat(p))])
def metadata(info):
    return None if info is None else {name: digest_entries(rows, True) for name, rows in metadata_rows(info)}
def source_inventory(top, unique=None):
    result = dict(worktree=inventory(top), git=inventory(top, True))
    if unique:
        result['unique'] = dict(path=unique, inventory=digest_entries(entries(physical(unique)), True))
    return result
def create_archive(top, wanted):
    info = layout(top)
    if metadata(info) != wanted:
        raise RuntimeError('Git metadata changed before archiving; source retained')
    with tarfile.open(fileobj=sys.stdout.buffer, mode='w|', format=tarfile.PAX_FORMAT, dereference=True) as archive:
        for prefix, rows in metadata_rows(info):
            for path, rel, before in rows:
                if not (stat.S_ISDIR(before.st_mode) or stat.S_ISREG(before.st_mode)):
                    raise RuntimeError('Git metadata changed to an unsupported type; source retained')
                # Explicit entries omit other worktrees. Initial/final inventories reject
                # symlink dependencies, and the open inode is checked before copying.
                item = archive.gettarinfo(path, arcname=prefix + '/' + rel)
                if item.isdir():
                    archive.addfile(item)
                elif item.isfile():
                    with open(path, 'rb') as stream:
                        opened = os.fstat(stream.fileno())
                        if (opened.st_dev, opened.st_ino) != (before.st_dev, before.st_ino):
                            raise RuntimeError('Git entry changed while archiving')
                        archive.addfile(item, stream)
                else:
                    raise RuntimeError('Git entry changed while archiving')
                archive.members.clear()
    if layout(top) != info or metadata(info) != wanted:
        raise RuntimeError('Git metadata changed during archiving; source retained')
def receive_archive(wanted):
    started = time.monotonic()
    base = os.path.expanduser('~/.cache/moves')
    os.makedirs(base, mode=0o700, exist_ok=True)
    recovery = tempfile.mkdtemp(prefix='git-recovery-', dir=base)
    path = os.path.join(recovery, 'git-recovery.tar')
    try:
        with open(path, 'xb') as output:
            os.chmod(path, 0o600)
            shutil.copyfileobj(sys.stdin.buffer, output, 1024 * 1024)
            output.flush(); os.fsync(output.fileno())
        # Read the archive back without extraction. Recompute the same content inventory
        # as the source, so transport damage or a torn source file cannot retire data.
        states = {name: [hashlib.sha256(), 0, 0] for name in wanted}
        with tarfile.open(path, 'r|') as archive:
            while True:
                entry = archive.next()
                if entry is None:
                    break
                archive.members.clear()
                parts = entry.name.split('/')
                if len(parts) < 2 or parts[0] not in states or any(p in ('', '.', '..') for p in parts):
                    raise RuntimeError('unsafe Git archive entry')
                prefix, rel = parts[0], '/'.join(parts[1:])
                # No per-file inventory is retained; the digest verifies entry order too.
                state = states[prefix]
                def add(value):
                    state[0].update(len(value).to_bytes(8, 'big')); state[0].update(value)
                add(os.fsencode(rel))
                if entry.isdir():
                    add(b'dir')
                elif entry.isfile():
                    add(b'file'); add(str(entry.mode & 0o111).encode())
                    h = hashlib.sha256()
                    with archive.extractfile(entry) as stream:
                        for block in iter(lambda: stream.read(1024 * 1024), b''):
                            h.update(block)
                    add(h.digest()); state[1] += 1; state[2] += entry.size
                else:
                    raise RuntimeError('Git archive contains a dependency or special file')
        found = {name: dict(sha256=v[0].hexdigest(), files=v[1], bytes=v[2]) for name,v in states.items()}
        if found != wanted:
            raise RuntimeError('Git archive readback differs from source')
        with open(path, 'rb') as stream:
            h = hashlib.sha256()
            for block in iter(lambda: stream.read(1024 * 1024), b''):
                h.update(block)
        with open(os.path.join(recovery, 'inventory.json'), 'x') as manifest:
            json.dump(dict(inventory=found, archive_sha256=h.hexdigest()), manifest)
            manifest.flush(); os.fsync(manifest.fileno())
        fd = os.open(recovery, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
        fd = os.open(base, os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
        print(json.dumps(dict(path=path, sha256=h.hexdigest(), bytes=os.path.getsize(path), seconds=time.monotonic()-started)))
    except BaseException:
        shutil.rmtree(recovery)
        raise
if action == 'archive':
    create_archive(root, json.loads(expected))
    sys.exit(0)
if action == 'receive':
    receive_archive(json.loads(expected))
    sys.exit(0)
if action == 'metadata':
    info = layout(root)
    print(json.dumps(dict(layout=info, inventory=metadata(info))))
    sys.exit(0)
unique = json.loads(expected).get('unique', {}).get('path') if action == 'retire' else ((layout(root) or {}).get('unique') if action == 'full' else None)
found = source_inventory(root, unique) if action in ('full', 'retire') else inventory(root)
if action == 'retire':
    if found != json.loads(expected):
        raise RuntimeError('source changed after destination readback; retained')
    stage = tempfile.mkdtemp(prefix='.acpmux-retired-', dir=os.path.dirname(root))
    try:
        os.rename(root, os.path.join(stage, 'checkout'))
        retired = os.path.join(stage, 'checkout')
        busy = subprocess.run(['lsof', '-t', '+D', retired], stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, timeout=60)
        if busy.returncode not in (0, 1) or busy.stdout.strip() or busy.stderr.strip():
            raise RuntimeError('source checkout is still open or writer inspection failed; retained')
        if unique:
            busy = subprocess.run(['lsof', '-t', '+D', unique], stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, timeout=60)
            if busy.returncode not in (0, 1) or busy.stdout.strip() or busy.stderr.strip():
                raise RuntimeError('source Git worktree metadata is still open; retained')
        if source_inventory(retired, unique) != found:
            raise RuntimeError('source changed during retirement; retained')
        shutil.rmtree(stage)
    except BaseException:
        retired = os.path.join(stage, 'checkout')
        if os.path.lexists(retired) and not os.path.lexists(root):
            os.rename(retired, root)
        if os.path.isdir(stage) and not os.listdir(stage):
            os.rmdir(stage)
        raise
print(json.dumps(found))
"#;

fn script(top: &Path, action: &str, expected: &str) -> Result<String> {
    Ok(format!(
        "python3 -c {} {} {} {}",
        data::quote(INVENTORY),
        data::quote(top.to_str().context("checkout path is not UTF-8")?),
        data::quote(action),
        data::quote(expected)
    ))
}

async fn inventory(ssh: Option<&str>, top: &Path, action: &str, expected: &str) -> Result<Value> {
    let mut command = data::command(ssh, &script(top, action, expected)?)?;
    let result = tokio::time::timeout(std::time::Duration::from_secs(7200), command.output())
        .await
        .context("checkout readback/cleanup timed out; inspect its source before retrying")??;
    if !result.status.success() {
        bail!(
            "checkout readback/cleanup failed: {}",
            String::from_utf8_lossy(&result.stderr).trim()
        );
    }
    Ok(serde_json::from_slice(&result.stdout)?)
}

pub(super) async fn readback(
    source: &Source,
    target: &str,
    from: &Path,
    to: &Path,
) -> Result<Value> {
    let (a, b) = tokio::try_join!(
        inventory(source.ssh(), from, "read", ""),
        inventory(Some(target), to, "read", "")
    )?;
    if a != b {
        bail!(
            "destination readback differs from source; source retained (register ignored data directories in .cmux/lane-data.json)"
        );
    }
    let before = inventory(source.ssh(), from, "full", "").await?;
    if before.get("worktree").unwrap_or(&Value::Null) != &a {
        bail!("source changed before Git recovery; source retained");
    }
    let metadata = inventory(source.ssh(), from, "metadata", "").await?;
    let recovery = if metadata.get("layout").is_none_or(Value::is_null) {
        Value::Null
    } else {
        let expected = serde_json::to_string(metadata.get("inventory").unwrap_or(&Value::Null))?;
        let result = data::stream_to(
            source.ssh(),
            Some(target),
            &script(from, "archive", &expected)?,
            &script(to, "receive", &expected)?,
        )
        .await?;
        serde_json::from_slice::<Value>(&result)?
    };
    let full = inventory(source.ssh(), from, "full", "").await?;
    if before != full {
        bail!("source changed during Git recovery readback; source retained");
    }
    let mut verified = if a.is_null() { json!({}) } else { a };
    let fields = verified.as_object_mut().context("destination readback is not an object")?;
    let recovered = |key: &str| recovery.get(key).cloned().unwrap_or(Value::Null);
    fields.insert("git_recovery".into(), recovered("path"));
    fields.insert("git_archive_sha256".into(), recovered("sha256"));
    fields.insert("git_archive_bytes".into(), recovered("bytes"));
    fields.insert("git_archive_seconds".into(), recovered("seconds"));
    fields.insert("source".into(), full);
    Ok(verified)
}

pub(super) async fn retire(source: &Source, top: &Path, verified: &Value) -> Result<()> {
    if source.ssh().is_none() && std::env::current_dir()?.starts_with(top) {
        let home = dirs::home_dir().context("move driver has no home outside the checkout")?;
        if home.starts_with(top) {
            bail!("source checkout contains the move driver's home");
        }
        std::env::set_current_dir(home)?;
    }
    let expected = verified.get("source").context("readback has no full source inventory")?;
    inventory(source.ssh(), top, "retire", &serde_json::to_string(expected)?).await?;
    Ok(())
}

pub(super) async fn exclusive(src: &Client, id: &str, root: &Path) -> Result<bool> {
    let rows = src.whole_list(method::MUX_SESSIONS, json!({})).await?;
    let rows = rows
        .get("sessions")
        .and_then(Value::as_array)
        .context("source did not list its sessions for checkout cleanup")?;
    Ok(!rows.iter().any(|row| {
        row["sessionId"].as_str() != Some(id)
            && row.get("peer").is_none_or(Value::is_null)
            && row.get("movedTo").is_none_or(Value::is_null)
            && row["cwd"].as_str().is_some_and(|cwd| Path::new(cwd).starts_with(root))
    }))
}

#[cfg(all(test, acpmux_tests_cli))]
mod tests {
    use super::*;
    async fn git(path: &Path, args: &[&str]) -> String {
        let output = tokio::time::timeout(
            std::time::Duration::from_secs(30),
            tokio::process::Command::new("nice")
                .args(["-n", "19", "git"])
                .current_dir(path)
                .args(args)
                .kill_on_drop(true)
                // bounded: the enclosing 30s Tokio deadline drops and kills this child.
                .output(),
        )
        .await
        .expect("fixture git command timed out")
        .unwrap();
        assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
        String::from_utf8(output.stdout).unwrap().trim().to_owned()
    }
    async fn init(path: &Path) {
        std::fs::create_dir(path).unwrap();
        git(path, &["init", "-q"]).await;
        git(path, &["config", "user.name", "Move Test"]).await;
        git(path, &["config", "user.email", "move@example.test"]).await;
        git(path, &["config", "commit.gpgsign", "false"]).await;
        std::fs::write(path.join("file"), "committed").unwrap();
        git(path, &["add", "file"]).await;
        git(path, &["commit", "-qm", "base"]).await;
    }
    async fn extract(archive: &Path, to: &Path) {
        std::fs::create_dir(to).unwrap();
        let output = tokio::time::timeout(
            std::time::Duration::from_secs(30),
            tokio::process::Command::new("python3")
                .args(["-c", "import sys,tarfile; tarfile.open(sys.argv[1]).extractall(sys.argv[2],filter='data')"])
                .arg(archive)
                .arg(to)
                .kill_on_drop(true)
                // bounded: the enclosing 30s Tokio deadline drops and kills this child.
                .output(),
        )
        .await
        .expect("fixture extraction timed out")
        .unwrap();
        assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    }
    #[tokio::test]
    async fn git_metadata_is_inertly_preserved_and_included_in_retirement() {
        let dir = tempfile::tempdir().unwrap();
        let a = dir.path().join("source");
        let b = dir.path().join("target");
        init(&a).await;
        std::fs::create_dir(&b).unwrap();
        git(&a, &["branch", "only-local"]).await;
        std::fs::write(a.join("file"), "stashed edit").unwrap();
        git(&a, &["stash", "push", "-qm", "local stash"]).await;
        let stash = git(&a, &["rev-parse", "refs/stash"]).await;
        let branch = git(&a, &["rev-parse", "refs/heads/only-local"]).await;
        std::fs::write(b.join("file"), "committed").unwrap();
        let config = std::fs::read(a.join(".git/config")).unwrap();
        let root = a.canonicalize().unwrap();
        let target = b.canonicalize().unwrap();
        let verified = readback(&Source::Here, "", &root, &target).await.unwrap();
        let recovery = Path::new(verified["git_recovery"].as_str().unwrap());
        assert_eq!(recovery.extension().unwrap(), "tar");
        assert!(!recovery.parent().unwrap().join(".git").exists());
        let restored = dir.path().join("restored");
        extract(recovery, &restored).await;
        assert_eq!(git(&restored, &["--git-dir=common", "rev-parse", "refs/stash"]).await, stash);
        assert_eq!(
            git(&restored, &["--git-dir=common", "rev-parse", "refs/heads/only-local"]).await,
            branch
        );
        assert_eq!(
            git(&restored, &["--git-dir=common", "show", "refs/stash:file"]).await,
            "stashed edit"
        );
        assert!(restored.join("common/logs/HEAD").exists());
        assert!(!b.join(".git").exists());
        std::fs::write(a.join(".git/config"), "changed config").unwrap();
        assert!(retire(&Source::Here, &root, &verified).await.is_err());
        assert!(a.exists());
        std::fs::write(a.join(".git/config"), config).unwrap();
        retire(&Source::Here, &root, &verified).await.unwrap();
        assert!(!a.exists());
        assert!(recovery.exists());
        std::fs::remove_dir_all(recovery.parent().unwrap()).unwrap();
    }
    #[tokio::test]
    async fn linked_git_recovery_survives_worktree_prune_and_common_gc() {
        let dir = tempfile::tempdir().unwrap();
        let common = dir.path().join("repository");
        init(&common).await;
        let a = dir.path().join("source");
        let b = dir.path().join("target");
        git(&common, &["worktree", "add", "-q", "--detach", a.to_str().unwrap()]).await;
        let base = git(&a, &["rev-parse", "HEAD"]).await;
        std::fs::write(a.join("file"), "reflog only").unwrap();
        git(&a, &["commit", "-qam", "reflog only commit"]).await;
        let orphan = git(&a, &["rev-parse", "HEAD"]).await;
        git(&a, &["reset", "--hard", &base]).await;
        std::fs::create_dir(&b).unwrap();
        std::fs::write(b.join("file"), "committed").unwrap();
        let unique = git(&a, &["rev-parse", "--absolute-git-dir"]).await;
        let unique_log = std::fs::read(Path::new(&unique).join("logs/HEAD")).unwrap();
        let root = a.canonicalize().unwrap();
        let target = b.canonicalize().unwrap();
        let verified = readback(&Source::Here, "", &root, &target).await.unwrap();
        let recovery = Path::new(verified["git_recovery"].as_str().unwrap());
        // Shared refs can change after backup: they remain on source and must not
        // prevent retiring this checkout. Unique worktree metadata remains guarded.
        git(&common, &["branch", "after-backup"]).await;
        let original_head = std::fs::read(Path::new(&unique).join("HEAD")).unwrap();
        std::fs::write(Path::new(&unique).join("HEAD"), "changed\n").unwrap();
        assert!(retire(&Source::Here, &root, &verified).await.is_err());
        std::fs::write(Path::new(&unique).join("HEAD"), original_head).unwrap();
        retire(&Source::Here, &root, &verified).await.unwrap();
        assert!(!a.exists());
        git(&common, &["worktree", "prune", "--expire=now"]).await;
        assert!(!Path::new(&unique).exists());
        git(&common, &["reflog", "expire", "--expire=now", "--all"]).await;
        git(&common, &["gc", "--prune=now"]).await;
        let restored = dir.path().join("restored");
        extract(recovery, &restored).await;
        assert_eq!(std::fs::read(restored.join("worktree/logs/HEAD")).unwrap(), unique_log);
        assert!(restored.join("git-pointer/pointer").exists());
        assert!(!restored.join("common/worktrees").exists());
        assert_eq!(
            git(&restored, &["--git-dir=common", "show", &format!("{orphan}:file")]).await,
            "reflog only"
        );
        std::fs::remove_dir_all(recovery.parent().unwrap()).unwrap();
    }
    #[tokio::test]
    async fn git_metadata_dependencies_refuse_retirement() {
        let dir = tempfile::tempdir().unwrap();
        let a = dir.path().join("source");
        let b = dir.path().join("target");
        init(&a).await;
        std::fs::create_dir(&b).unwrap();
        std::fs::write(b.join("file"), "committed").unwrap();
        let root = a.canonicalize().unwrap();
        let target = b.canonicalize().unwrap();
        let alternates = a.join(".git/objects/info/alternates");
        std::fs::write(&alternates, "/another/object/store\n").unwrap();
        assert!(readback(&Source::Here, "", &root, &target).await.is_err());
        assert!(a.exists());
        std::fs::remove_file(&alternates).unwrap();
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(a.join(".git/config"), a.join(".git/config-link")).unwrap();
            assert!(readback(&Source::Here, "", &root, &target).await.is_err());
            assert!(a.exists());
        }
    }

    #[tokio::test]
    async fn readback_precedes_source_retirement_and_detects_changed_files() {
        let dir = tempfile::tempdir().unwrap();
        let a = dir.path().join("a");
        let b = dir.path().join("b");
        std::fs::create_dir(&a).unwrap();
        std::fs::create_dir(&b).unwrap();
        std::fs::write(a.join("file"), "same").unwrap();
        std::fs::write(b.join("file"), "same").unwrap();
        let root = a.canonicalize().unwrap();
        let target = b.canonicalize().unwrap();
        let verified = readback(&Source::Here, "", &root, &target).await.unwrap();
        std::fs::write(a.join("file"), "new!").unwrap();
        assert!(retire(&Source::Here, &root, &verified).await.is_err());
        assert!(a.exists());
        assert!(readback(&Source::Here, "", &root, &target).await.is_err());
        std::fs::write(b.join("file"), "new!").unwrap();
        let verified = readback(&Source::Here, "", &root, &target).await.unwrap();
        let open = std::fs::File::open(a.join("file")).unwrap();
        assert!(retire(&Source::Here, &root, &verified).await.is_err());
        assert!(a.exists());
        drop(open);
        retire(&Source::Here, &root, &verified).await.unwrap();
        assert!(!a.exists());
        assert_eq!(std::fs::read_to_string(b.join("file")).unwrap(), "new!");
    }
}
