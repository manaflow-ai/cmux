use super::*;

/// `sources.json`: the installed git apps, and the tree digest of every
/// commit fetched (kept after an uninstall, so a reinstall is checked).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Index {
    #[serde(default)]
    pub apps: BTreeMap<String, GitSource>,
    #[serde(default)]
    pub digests: BTreeMap<String, String>,
    /// The release asset SHA-256 of each digest key fetched from a release.
    #[serde(default)]
    pub assets: BTreeMap<String, String>,
}

impl Index {
    pub fn load(git_dir: &Path) -> Self {
        std::fs::read(git_dir.join(INDEX))
            .ok()
            .and_then(|raw| serde_json::from_slice(&raw).ok())
            .unwrap_or_default()
    }

    /// Writes durably: temp file, fsync, rename.
    pub fn save(&self, git_dir: &Path) -> std::io::Result<()> {
        use std::io::Write as _;
        std::fs::create_dir_all(git_dir)?;
        let temp = git_dir.join(format!("{INDEX}.tmp"));
        let body = serde_json::to_vec_pretty(self).map_err(std::io::Error::other)?;
        let mut file = std::fs::File::create(&temp)?;
        file.write_all(&body)?;
        file.sync_all()?;
        std::fs::rename(&temp, git_dir.join(INDEX))
    }
}

/// `<state>/apps/git`, next to the local directory (`<state>/apps/local`).
pub fn git_dir(sources: &Sources) -> Option<PathBuf> {
    sources.local.as_ref()?.parent().map(|apps| apps.join("git"))
}

/// A relative directory of the index that stays inside the git directory.
pub fn inside(git_dir: &Path, relative: &str) -> Option<PathBuf> {
    let path = Path::new(relative);
    path.components().all(|c| matches!(c, Component::Normal(_))).then(|| git_dir.join(path))
}

/// Validates a fetched package: the one validator, the id rule, engines.
pub fn validate(dir: &Path, host: &str, owner: &str) -> Result<Package, String> {
    let package = catalog::package(dir, DirKind::Git)?;
    if package.id == catalog::CUSTOMIZE_APP {
        return Err(format!("{} loads only from the customize folder", catalog::CUSTOMIZE_APP));
    }
    check_id(&package.id, host, owner)?;
    check_engines(&package.manifest, crate::release::distribution_version())?;
    Ok(package)
}

/// Adds the installed git apps of `sources.json` to `catalog` (after the
/// shipped and local apps: a git app never shadows one).
pub fn load_into(catalog: &mut Catalog, sources: &Sources) {
    let Some(git_dir) = git_dir(sources) else { return };
    for (id, source) in Index::load(&git_dir).apps {
        let Some(dir) = inside(&git_dir, &source.dir) else {
            catalog.rejected.push((git_dir.join(&source.dir), format!("{id}: bad directory")));
            continue;
        };
        match catalog::package(&dir, DirKind::Git) {
            Ok(package) if package.id != id => {
                catalog.rejected.push((dir, format!("{id}: the package's id is {}", package.id)));
            }
            Ok(_) if catalog.packages.contains_key(&id) => catalog
                .rejected
                .push((dir, format!("{id}: an app with this id already ships with cmux"))),
            Ok(package) => {
                catalog.git.insert(id.clone(), source);
                catalog.packages.insert(id, package);
            }
            Err(issue) => catalog.rejected.push((dir, issue)),
        }
    }
}

/// Bytes under `dir`, counting only until `cap` is passed.
pub(super) fn dir_bytes(dir: &Path, cap: u64) -> u64 {
    let mut total = 0u64;
    let mut stack = vec![dir.to_path_buf()];
    while let Some(next) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&next) else { continue };
        for entry in entries.flatten() {
            let Ok(meta) = entry.metadata() else { continue };
            if meta.is_dir() {
                stack.push(entry.path());
            } else {
                total += meta.len();
            }
            if total > cap {
                return total;
            }
        }
    }
    total
}

/// Runs `git args` to its end, killing it when `deadline` passes or the
/// bytes it writes under `work` pass `limit`. Its streams are discarded:
/// the error is the fixed [`GIT_DOWNLOAD_FAILED`] (or the size limit).
pub(super) fn run_git(
    args: &[&str],
    work: &Path,
    limit: u64,
    deadline: std::time::Instant,
) -> Result<(), String> {
    let mut child = cmux_process::Command::new("git")
        .args(["-c", "protocol.allow=never", "-c", "protocol.https.allow=always"])
        .args(args)
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .stdin(cmux_process::Stdio::null())
        .stdout(cmux_process::Stdio::null())
        .stderr(cmux_process::Stdio::null())
        .spawn()
        .map_err(|_| "git is not available to fetch from this host".to_string())?;
    loop {
        match child.wait_timeout(std::time::Duration::from_millis(200)) {
            Ok(Some(status)) if status.success() => return Ok(()),
            Ok(Some(_)) | Err(_) => return Err(GIT_DOWNLOAD_FAILED.to_string()),
            Ok(None) => {}
        }
        let too_big = dir_bytes(work, limit) > limit;
        if too_big || std::time::Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            return Err(if too_big {
                format!("the repository is larger than {} MiB", limit >> 20)
            } else {
                GIT_DOWNLOAD_FAILED.to_string()
            });
        }
    }
}

/// The network transport: reqwest on a runtime of its own (the caller is a
/// worker thread), `git` for hosts without an archive endpoint.
pub struct HttpTransport;

impl HttpTransport {
    fn runtime() -> Result<tokio::runtime::Runtime, String> {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|e| e.to_string())
    }

    fn client() -> Result<reqwest::Client, String> {
        // Through the egress gate (docs/privacy.md): the person's own repository host is
        // allowed where they name it (`git_install`), the archive hosts are listed.
        cmux_egress::client_builder("cmux_tui_core::apps::git_source")
            .redirect(reqwest::redirect::Policy::custom(|attempt| {
                if attempt.previous().len() >= 5 || attempt.url().scheme() != "https" {
                    attempt.stop()
                } else {
                    attempt.follow()
                }
            }))
            // Hosts answer the smart ref list only to a git client.
            .user_agent(concat!("git/2.0 (cmux/", env!("CARGO_PKG_VERSION"), ")"))
            .connect_timeout(std::time::Duration::from_secs(15))
            .timeout(std::time::Duration::from_secs(120))
            .build()
            .map_err(|e| e.to_string())
    }
}

impl GitTransport for HttpTransport {
    fn get(&self, url: &str, accept: &str, limit: u64) -> Result<(u16, Vec<u8>), String> {
        let client = Self::client()?;
        Self::runtime()?.block_on(async {
            let mut response = client
                .get(url)
                .header("accept", accept)
                .send()
                .await
                .map_err(|e| format!("{url}: {e}"))?;
            let status = response.status().as_u16();
            if response.content_length().is_some_and(|len| len > limit) {
                return Err(format!("{url}: larger than {} MiB", limit >> 20));
            }
            let mut body = Vec::new();
            while let Some(chunk) = response.chunk().await.map_err(|e| format!("{url}: {e}"))? {
                body.extend_from_slice(&chunk);
                if body.len() as u64 > limit {
                    return Err(format!("{url}: larger than {} MiB", limit >> 20));
                }
            }
            Ok((status, body))
        })
    }

    fn git_archive(&self, clone_url: &str, commit: &str, limit: u64) -> Result<Vec<u8>, String> {
        if !is_commit(commit) || !clone_url.starts_with("https://") {
            return Err("git fetches only an https repository at a commit".into());
        }
        let work = std::env::temp_dir().join(format!(
            "cmux-git-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        let run = |args: &[&str]| -> Result<Vec<u8>, String> {
            let output = cmux_process::Command::new("git")
                .args(["-c", "protocol.allow=never", "-c", "protocol.https.allow=always"])
                .args(args)
                .env("GIT_TERMINAL_PROMPT", "0")
                .env("GIT_CONFIG_NOSYSTEM", "1")
                .output()
                .map_err(|e| format!("git is not available to fetch from this host: {e}"))?;
            if output.status.success() {
                Ok(output.stdout)
            } else {
                Err(format!("git: {}", String::from_utf8_lossy(&output.stderr).trim()))
            }
        };
        let dir = work.to_string_lossy().into_owned();
        let result = (|| {
            run(&["init", "-q", "--bare", dir.as_str()])?;
            run(&[
                "-C",
                dir.as_str(),
                "fetch",
                "-q",
                "--depth",
                "1",
                "--no-tags",
                "--",
                clone_url,
                commit,
            ])?;
            run(&["-C", dir.as_str(), "archive", "--format=tar", "--prefix=tree/", commit])
        })();
        let _ = std::fs::remove_dir_all(&work);
        let tar = result?;
        if tar.len() as u64 > limit {
            return Err(format!("the tree is larger than {} MiB", limit >> 20));
        }
        Ok(tar)
    }

    fn post_json(&self, url: &str, body: &Value) -> Result<(), String> {
        let client = Self::client()?;
        Self::runtime()?.block_on(async {
            let request = client.post(url).json(body).timeout(std::time::Duration::from_secs(5));
            request.send().await.map(|_| ()).map_err(|e| e.to_string())
        })
    }
}

/// The extension registry (cmux-platform): `CMUX_EXTENSIONS_REGISTRY_URL`,
/// else production.
pub fn registry_base() -> String {
    std::env::var("CMUX_EXTENSIONS_REGISTRY_URL")
        .ok()
        .filter(|url| url.starts_with("https://"))
        .unwrap_or_else(|| "https://cloud-api.cmux.dev".into())
        .trim_end_matches('/')
        .to_string()
}

/// The community list of record (`manaflow-ai/cmux-extensions`'s
/// `extensions.json` on main): `CMUX_EXTENSIONS_INDEX_URL`, else that file.
pub fn community_index_url() -> String {
    std::env::var("CMUX_EXTENSIONS_INDEX_URL")
        .ok()
        .filter(|url| url.starts_with("https://"))
        .unwrap_or_else(|| {
            "https://raw.githubusercontent.com/manaflow-ai/cmux-extensions/main/extensions.json"
                .into()
        })
}

/// Whether the community list lists this package: an entry whose `repo`
/// (`OWNER/REPO` for GitHub, or `https://HOST/OWNER/REPO`) and `path` name
/// it. Listing is the review (the registry repo's CI and a person merge
/// it); anything else, or no answer, is not reviewed.
pub fn reviewed(transport: &dyn GitTransport, reference: &RepoRef) -> bool {
    let Ok((200, body)) = transport.get(&community_index_url(), "application/json", 8 << 20) else {
        return false;
    };
    let Ok(Value::Array(entries)) = serde_json::from_slice::<Value>(&body) else { return false };
    entries.iter().any(|entry| {
        let Some(repo) = entry.get("repo").and_then(Value::as_str) else { return false };
        let named = match repo.strip_prefix("https://") {
            Some(url) => url.trim_end_matches('/').trim_end_matches(".git").to_string(),
            None => format!("github.com/{repo}"),
        };
        let path = entry.get("path").and_then(Value::as_str).unwrap_or_default().trim_matches('/');
        named.eq_ignore_ascii_case(&format!(
            "{}/{}/{}",
            reference.host, reference.owner, reference.repo
        )) && path == reference.path
            // A registry listing's `status`: only "reviewed" counts (absent: listed on main is approved).
            && entry.get("status").and_then(Value::as_str).is_none_or(|status| status == "reviewed")
    })
}

/// Whether `tag` is a GitHub-verified signed tag (best effort, never
/// required): the tag object's `verification.verified`.
pub fn signed_tag(
    transport: &dyn GitTransport,
    reference: &RepoRef,
    refs: &Refs,
    tag: &str,
) -> bool {
    if reference.host != "github.com" {
        return false;
    }
    let Some(object) = refs.tag_objects.get(&format!("refs/tags/{tag}")) else { return false };
    let url = format!(
        "https://api.github.com/repos/{}/{}/git/tags/{object}",
        reference.owner, reference.repo
    );
    match transport.get(&url, "application/vnd.github+json", 1 << 20) {
        Ok((200, body)) => serde_json::from_slice::<Value>(&body)
            .ok()
            .is_some_and(|tag| tag.pointer("/verification/verified") == Some(&Value::Bool(true))),
        _ => false,
    }
}

/// The anonymous install count: `POST /v1/extensions/installs {ref, commit}`,
/// no user id. Off with `CMUX_EXTENSIONS_NO_PING`.
pub fn ping_install(transport: &dyn GitTransport, reference: &RepoRef, commit: &str) {
    if std::env::var_os("CMUX_EXTENSIONS_NO_PING").is_some() {
        return;
    }
    let url = format!("{}/v1/extensions/installs", registry_base());
    let body = serde_json::json!({ "ref": reference.canonical(), "commit": commit });
    let _ = transport.post_json(&url, &body);
}
