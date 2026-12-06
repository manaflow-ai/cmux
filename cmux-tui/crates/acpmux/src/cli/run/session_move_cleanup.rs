//! Read back every checkout entry before retiring the sole source checkout.
//! Unknown/excluded files make readback fail, so cleanup can never discard an uncopied file.
use super::*;

const INVENTORY: &str = r#"
import hashlib, json, os, stat, sys, tempfile, shutil, subprocess
root, action, expected = sys.argv[1:]
if not os.path.isabs(root) or os.path.realpath(root) != root or root in ('/', os.path.expanduser('~')):
    raise RuntimeError('source cleanup requires a physical checkout below the home/root boundary')
def inventory(top):
    digest = hashlib.sha256()
    files = size = 0
    def add(value):
        digest.update(len(value).to_bytes(8, 'big')); digest.update(value)
    def walk(directory, relative):
        nonlocal files, size
        for name in sorted(os.listdir(directory)):
            if not relative and name == '.git':
                continue
            path = os.path.join(directory, name)
            rel = os.path.join(relative, name)
            before = os.lstat(path)
            add(os.fsencode(rel))
            if stat.S_ISLNK(before.st_mode):
                add(b'link'); add(os.fsencode(os.readlink(path)))
            elif stat.S_ISDIR(before.st_mode):
                add(b'dir'); walk(path, rel)
            elif stat.S_ISREG(before.st_mode):
                add(b'file'); add(str(before.st_mode & 0o111).encode())
                h = hashlib.sha256()
                with open(path, 'rb') as stream:
                    if os.fstat(stream.fileno()).st_ino != before.st_ino:
                        raise RuntimeError('checkout entry changed during readback')
                    for block in iter(lambda: stream.read(1024 * 1024), b''):
                        h.update(block)
                after = os.lstat(path)
                if (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns):
                    raise RuntimeError('checkout entry changed during readback')
                add(h.digest()); files += 1; size += before.st_size
            else:
                raise RuntimeError('checkout contains an unsupported special file')
    walk(top, '')
    return dict(sha256=digest.hexdigest(), files=files, bytes=size)
found = inventory(root)
if action == 'retire':
    if found['sha256'] != expected:
        raise RuntimeError('source changed after destination readback; retained')
    # Rename only after readback, then validate the retired tree again before deleting it.
    # A sibling temp directory is ours and is empty, so rename never targets someone else's data.
    stage = tempfile.mkdtemp(prefix='.acpmux-retired-', dir=os.path.dirname(root))
    try:
        os.rename(root, os.path.join(stage, 'checkout'))
        retired = os.path.join(stage, 'checkout')
        # The source commit stops the moved harness. Detached tools or other sessions
        # with an open descriptor/cwd still pin the source: never delete beneath them.
        busy = subprocess.run(['lsof', '-t', '+D', retired], stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, timeout=60)
        if busy.returncode not in (0, 1) or busy.stdout.strip() or busy.stderr.strip():
            if not os.path.lexists(root):
                os.rename(retired, root)
            raise RuntimeError('source checkout is still open or writer inspection failed; retained')
        if inventory(retired) != found:
            if not os.path.lexists(root):
                os.rename(retired, root)
            raise RuntimeError('source changed during retirement; recovery retained at ' + stage)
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

async fn inventory(ssh: Option<&str>, top: &Path, retire: Option<&str>) -> Result<Value> {
    let top = top.to_str().context("checkout path is not UTF-8")?;
    let script = format!(
        "python3 -c {} {} {} {}",
        data::quote(INVENTORY),
        data::quote(top),
        data::quote(if retire.is_some() { "retire" } else { "read" }),
        data::quote(retire.unwrap_or(""))
    );
    let mut command = data::command(ssh, &script)?;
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
    let (a, b) =
        tokio::try_join!(inventory(source.ssh(), from, None), inventory(Some(target), to, None))?;
    if a != b {
        bail!(
            "destination readback differs from source; source retained (register ignored data directories in .cmux/lane-data.json)"
        );
    }
    Ok(a)
}

pub(super) async fn retire(source: &Source, top: &Path, verified: &Value) -> Result<()> {
    // A local move is commonly invoked from the checkout being moved. Drop only our
    // own cwd reference; detached children retain theirs and are caught by lsof.
    if source.ssh().is_none() && std::env::current_dir()?.starts_with(top) {
        let home = dirs::home_dir().context("move driver has no home outside the checkout")?;
        if home.starts_with(top) {
            bail!("source checkout contains the move driver's home");
        }
        std::env::set_current_dir(home)?;
    }
    let digest = verified["sha256"].as_str().context("readback has no digest")?;
    inventory(source.ssh(), top, Some(digest)).await?;
    Ok(())
}

pub(super) async fn exclusive(src: &Client, id: &str, root: &Path) -> Result<bool> {
    let rows = src.whole_list(method::MUX_SESSIONS, json!({})).await?;
    let rows = rows["sessions"]
        .as_array()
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
        assert!(a.exists(), "an open source file must retain its checkout");
        drop(open);
        retire(&Source::Here, &root, &verified).await.unwrap();
        assert!(!a.exists());
        assert_eq!(std::fs::read_to_string(b.join("file")).unwrap(), "new!");
    }
}
