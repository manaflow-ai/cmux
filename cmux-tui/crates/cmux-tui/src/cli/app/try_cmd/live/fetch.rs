//! Reading files for a live try: small GETs, curl with an optional GitHub token, and the
//! (zstd) downloads hashed as they arrive (split out of live.rs, over the godfile budget).

use std::fs;
use std::io::Read as _;
use std::path::Path;

use cmux_host::updater::channel::Binary;
use sha2::{Digest as _, Sha256};

/// A small file at `url`: `None` when there is none (404, or 403 as the bucket
/// answers for a missing key; a missing `file://`).
pub(in super::super) fn get_small(url: &str, max: u64) -> Result<Option<Vec<u8>>, String> {
    if let Some(path) = url.strip_prefix("file://") {
        return match fs::read(path) {
            Ok(body) if body.len() as u64 <= max => Ok(Some(body)),
            Ok(_) => Err(format!("{url} is over {max} bytes")),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(format!("{url}: {error}")),
        };
    }
    let (status, body) = curl_get(url, &[], max)?;
    match status {
        200 => Ok(Some(body)),
        403 | 404 => Ok(None),
        other => Err(format!("{url} answered HTTP {other}")),
    }
}

/// `curl` GET of `url` (https only, no redirects): the status and body.
pub(in super::super) fn curl_get(
    url: &str,
    headers: &[&str],
    max: u64,
) -> Result<(u16, Vec<u8>), String> {
    curl_get_authorized(url, headers, None, max)
}

/// [`curl_get`] signed in with `token` (the person's GitHub token, cli/github_read.rs): the header goes
/// through a file only this user can read (`-H @FILE`), never the argument list `ps` shows.
pub(in super::super) fn curl_get_authorized(
    url: &str,
    headers: &[&str],
    token: Option<&str>,
    max: u64,
) -> Result<(u16, Vec<u8>), String> {
    let out = tempfile::NamedTempFile::new().map_err(|e| e.to_string())?;
    let mut command = cmux_process::Command::new("curl");
    command.args(["-sS", "--proto", "=https", "--max-time", "60", "-A", "cmux-app-try/1"]);
    command.args(["--max-filesize", &max.to_string(), "-w", "%{http_code}", "-o"]);
    command.arg(out.path());
    for header in headers {
        command.args(["-H", header]);
    }
    // NamedTempFile is created 0600; it is deleted when this returns.
    let auth = match token {
        Some(token) => {
            let mut file = tempfile::NamedTempFile::new().map_err(|e| e.to_string())?;
            std::io::Write::write_all(
                &mut file,
                format!("Authorization: Bearer {token}\n").as_bytes(),
            )
            .map_err(|e| e.to_string())?;
            Some(file)
        }
        None => None,
    };
    if let Some(file) = &auth {
        let mut arg = std::ffi::OsString::from("@");
        arg.push(file.path());
        command.arg("-H").arg(arg);
    }
    let output = command.arg(url).output().map_err(|e| format!("curl: {e}"))?;
    if !output.status.success() {
        return Err(format!("{url}: {}", String::from_utf8_lossy(&output.stderr).trim()));
    }
    let status = String::from_utf8_lossy(&output.stdout).trim().parse::<u16>().unwrap_or(0);
    let body = fs::read(out.path()).map_err(|e| e.to_string())?;
    Ok((status, body))
}

pub(in super::super) fn download(url: &str, to: &Path, max: u64) -> Result<(), String> {
    if let Some(path) = url.strip_prefix("file://") {
        let size = fs::metadata(path).map_err(|e| format!("{url}: {e}"))?.len();
        if size > max {
            return Err(format!("{url} is {size} bytes, over {max}"));
        }
        return fs::copy(path, to).map(|_| ()).map_err(|e| format!("{url}: {e}"));
    }
    let output = cmux_process::Command::new("curl")
        .args(["-fsS", "--proto", "=https", "--max-time", "900", "-A", "cmux-app-try/1"])
        .args(["--max-filesize", &max.to_string(), "-o"])
        .arg(to)
        .arg(url)
        .output()
        .map_err(|e| format!("curl: {e}"))?;
    if output.status.success() {
        Ok(())
    } else {
        Err(format!("{url}: {}", String::from_utf8_lossy(&output.stderr).trim()))
    }
}

/// `url`, a zstd frame of at most `max` bytes, decompressed into `to` as it arrives and hashed on
/// the way: `to` holds `binary`'s bytes (its size and sha256) or this fails.
pub(in super::super) fn download_zst(
    url: &str,
    to: &Path,
    max: u64,
    binary: &Binary,
) -> Result<(), String> {
    let mut child = None;
    let source: Box<dyn std::io::Read> = if let Some(path) = url.strip_prefix("file://") {
        let file = fs::File::open(path).map_err(|e| format!("{url}: {e}"))?;
        if file.metadata().map_err(|e| format!("{url}: {e}"))?.len() > max {
            return Err(format!("{url} is over {max} bytes"));
        }
        Box::new(file.take(max))
    } else {
        let mut spawned = cmux_process::Command::new("curl")
            .args(["-fsS", "--proto", "=https", "--max-time", "900", "-A", "cmux-app-try/1"])
            .args(["--max-filesize", &max.to_string(), "-o", "-"])
            .arg(url)
            .stdin(cmux_process::Stdio::null())
            .stdout(cmux_process::Stdio::piped())
            .stderr(cmux_process::Stdio::piped())
            .spawn()
            .map_err(|e| format!("curl: {e}"))?;
        let stdout = spawned.stdout.take().ok_or("curl: no stdout")?;
        child = Some(spawned);
        Box::new(stdout.take(max))
    };
    let unpacked = unpack_into(source, to, binary);
    if let Some(mut child) = child {
        // Read to the end (or failed): curl has written all it will; a short read kills it.
        if unpacked.is_err() {
            let _ = child.kill();
        }
        let output = child.wait_with_output().map_err(|e| format!("curl: {e}"))?;
        if !output.status.success() {
            return Err(format!("{url}: {}", String::from_utf8_lossy(&output.stderr).trim()));
        }
    }
    unpacked.map_err(|error| format!("{url}: {error}"))
}

/// `source`'s zstd frame decompressed into `to`, its size and sha256 `binary`'s.
fn unpack_into(source: Box<dyn std::io::Read>, to: &Path, binary: &Binary) -> Result<(), String> {
    use std::io::Write as _;
    let mut decoder = zstd::stream::read::Decoder::new(source).map_err(|e| e.to_string())?;
    let mut out = std::io::BufWriter::new(
        fs::File::create(to).map_err(|e| format!("{}: {e}", to.display()))?,
    );
    let mut hasher = Sha256::new();
    let mut buffer = vec![0u8; 1 << 20];
    let mut size = 0u64;
    loop {
        let read = decoder.read(&mut buffer).map_err(|e| e.to_string())?;
        if read == 0 {
            break;
        }
        size += read as u64;
        if size > binary.size {
            return Err(format!("unpacks to over {} bytes", binary.size));
        }
        let chunk = buffer.get(..read).unwrap_or_default();
        hasher.update(chunk);
        out.write_all(chunk).map_err(|e| e.to_string())?;
    }
    out.flush().map_err(|e| e.to_string())?;
    if size != binary.size {
        return Err(format!("unpacks to {size} bytes, not {}", binary.size));
    }
    let have = format!("{:x}", hasher.finalize());
    if have != binary.sha256 {
        return Err(format!("unpacks to sha256 {have}, not {}", binary.sha256));
    }
    Ok(())
}
