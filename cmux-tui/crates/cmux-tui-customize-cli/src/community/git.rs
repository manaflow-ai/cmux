//! Git reference parsing, remote ref resolution, and fetch helpers for community packs.

use cmux_process::{Command, Stdio};
use std::path::{Path, PathBuf};

use cmux_customize::community::{self, SNIPPET_FILES, Tier};
use serde_json::Value;
use sha2::{Digest as _, Sha256};

use super::REGISTRY_REPO;

/// A parsed reference: `[https://]HOST/OWNER/REPO[/PATH][@REF]`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct RepoRef {
    pub host: String,
    pub owner: String,
    pub repo: String,
    pub path: String,
    pub git_ref: Option<String>,
}

fn segment_ok(segment: &str) -> bool {
    !segment.is_empty()
        && segment.len() <= 100
        && !segment.starts_with(['.', '-'])
        && segment.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
}

impl RepoRef {
    pub fn parse(input: &str) -> Result<RepoRef, String> {
        let text = input.trim();
        let bad = |why: &str| Err(format!("{text}: {why}"));
        if text.is_empty()
            || text.len() > 512
            || text.chars().any(|c| c.is_whitespace() || c.is_control())
        {
            return bad("not a repository reference (HOST/OWNER/REPO[/PATH][@REF])");
        }
        let rest = match text.strip_prefix("https://") {
            Some(rest) => rest,
            None if text.contains("://") || text.starts_with("git@") => {
                return bad("only https repositories install (HOST/OWNER/REPO)");
            }
            None => text,
        };
        let (location, git_ref) = match rest.split_once('@') {
            Some((location, git_ref)) => (location, Some(git_ref.to_owned())),
            None => (rest, None),
        };
        let segments: Vec<&str> = location.trim_end_matches('/').split('/').collect();
        let [host, owner, repo, path @ ..] = segments.as_slice() else {
            return bad("name the repository as HOST/OWNER/REPO");
        };
        let host = host.to_ascii_lowercase();
        if !host.contains('.')
            || host.parse::<std::net::IpAddr>().is_ok()
            || !host.split('.').all(|label| {
                !label.is_empty() && label.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')
            })
        {
            return bad("the host is not a public host name");
        }
        let owner = (*owner).to_owned();
        let repo = repo.trim_end_matches(".git").to_owned();
        if !segment_ok(&owner) || !segment_ok(&repo) {
            return bad("the owner or repository name has characters a repository cannot have");
        }
        let path: Vec<&str> = path.to_vec();
        if path.iter().any(|segment| !segment_ok(segment)) {
            return bad("the path has an empty, hidden or unusual directory name");
        }
        if let Some(git_ref) = &git_ref {
            let fine = !git_ref.is_empty()
                && git_ref.len() <= 200
                && !git_ref.starts_with(['-', '/', '.'])
                && !git_ref.contains("..")
                && git_ref
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-' | '/'));
            if !fine {
                return bad("the ref has characters a branch or tag cannot have");
            }
        }
        Ok(RepoRef { host, owner, repo, path: path.join("/"), git_ref })
    }

    /// `HOST/OWNER/REPO[/PATH]`.
    pub fn canonical(&self) -> String {
        let mut out = format!("{}/{}/{}", self.host, self.owner, self.repo);
        if !self.path.is_empty() {
            out.push('/');
            out.push_str(&self.path);
        }
        out
    }

    /// `HOST/OWNER/REPO[/PATH][@REF]`.
    pub fn reference(&self) -> String {
        match &self.git_ref {
            Some(git_ref) => format!("{}@{git_ref}", self.canonical()),
            None => self.canonical(),
        }
    }

    pub fn repository_url(&self) -> String {
        format!("https://{}/{}/{}", self.host, self.owner, self.repo)
    }
}

/// What a reference pins.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Resolved {
    pub commit: String,
    pub tag: Option<String>,
}

fn is_commit(text: &str) -> bool {
    text.len() == 40 && text.chars().all(|c| c.is_ascii_hexdigit())
}

/// A version tag: the manifest version, `1.2.0` or `v1.2.0`.
fn version_of(tag: &str) -> Option<(u64, u64, u64)> {
    let mut parts = tag.strip_prefix('v').unwrap_or(tag).split('.');
    let triple =
        (parts.next()?.parse().ok()?, parts.next()?.parse().ok()?, parts.next()?.parse().ok()?);
    parts.next().is_none().then_some(triple)
}

/// `git ls-remote` output: the commit `git_ref` names (no ref: the newest
/// version tag, else HEAD), and the tag when it is one.
pub(crate) fn resolve_in(listing: &str, git_ref: Option<&str>) -> Result<Resolved, String> {
    let mut head = None;
    let mut tags: Vec<(String, String)> = Vec::new();
    let mut heads: Vec<(String, String)> = Vec::new();
    for line in listing.lines() {
        let Some((sha, name)) = line.split_once('\t') else { continue };
        if !is_commit(sha) {
            continue;
        }
        if name == "HEAD" {
            head = Some(sha.to_owned());
        } else if let Some(tag) = name.strip_prefix("refs/tags/") {
            // A peeled annotated tag (`^{}`) names the commit; it wins.
            match tag.strip_suffix("^{}") {
                Some(tag) => {
                    tags.retain(|(have, _)| have != tag);
                    tags.push((tag.to_owned(), sha.to_owned()));
                }
                None if !tags.iter().any(|(have, _)| have == tag) => {
                    tags.push((tag.to_owned(), sha.to_owned()));
                }
                None => {}
            }
        } else if let Some(branch) = name.strip_prefix("refs/heads/") {
            heads.push((branch.to_owned(), sha.to_owned()));
        }
    }
    match git_ref {
        None => match tags.iter().filter_map(|(tag, sha)| Some((version_of(tag)?, tag, sha))).max()
        {
            Some((_, tag, sha)) => Ok(Resolved { commit: sha.clone(), tag: Some(tag.clone()) }),
            None => head.map(|commit| Resolved { commit, tag: None }).ok_or_else(|| {
                "the repository has no default branch and no version tag".to_owned()
            }),
        },
        Some(git_ref) if is_commit(git_ref) => {
            Ok(Resolved { commit: git_ref.to_ascii_lowercase(), tag: None })
        }
        Some(git_ref) => {
            if let Some((tag, sha)) = tags.iter().find(|(tag, _)| tag == git_ref) {
                return Ok(Resolved { commit: sha.clone(), tag: Some(tag.clone()) });
            }
            heads
                .iter()
                .find(|(branch, _)| branch == git_ref)
                .map(|(_, sha)| Resolved { commit: sha.clone(), tag: None })
                .ok_or_else(|| format!("the repository has no branch or tag {git_ref}"))
        }
    }
}

/// `git`, run with no prompt, no system config, https only (tests: also
/// local paths), and a stall limit.
pub(crate) struct Git {
    /// Tests: the clone URL of a reference is `<base>/OWNER/REPO` on disk.
    local_base: Option<PathBuf>,
}

impl Git {
    pub(super) fn network() -> Git {
        Git { local_base: None }
    }

    #[cfg(test)]
    pub(crate) fn local(base: &Path) -> Git {
        Git { local_base: Some(base.to_path_buf()) }
    }

    fn clone_url(&self, reference: &RepoRef) -> String {
        match &self.local_base {
            Some(base) => {
                base.join(&reference.owner).join(&reference.repo).to_string_lossy().into_owned()
            }
            None => format!("{}.git", reference.repository_url()),
        }
    }

    fn run(&self, dir: Option<&Path>, args: &[&str]) -> Result<Vec<u8>, String> {
        let mut command = Command::new("git");
        command.args(["-c", "protocol.allow=never", "-c", "protocol.https.allow=always"]);
        if self.local_base.is_some() {
            command.args(["-c", "protocol.file.allow=always"]);
        }
        command.args([
            "-c",
            "http.lowSpeedLimit=1000",
            "-c",
            "http.lowSpeedTime=30",
            "-c",
            "core.hooksPath=/dev/null",
        ]);
        if let Some(dir) = dir {
            command.arg("-C").arg(dir);
        }
        let output = command
            .args(args)
            .env("GIT_TERMINAL_PROMPT", "0")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .stdin(Stdio::null())
            .output()
            .map_err(|e| format!("git is needed to install from a repository: {e}"))?;
        if output.status.success() {
            Ok(output.stdout)
        } else {
            Err(format!("git: {}", String::from_utf8_lossy(&output.stderr).trim()))
        }
    }

    pub(crate) fn resolve(&self, reference: &RepoRef) -> Result<Resolved, String> {
        let url = self.clone_url(reference);
        let listing =
            self.run(None, &["ls-remote", "--", &url, "HEAD", "refs/tags/*", "refs/heads/*"])?;
        resolve_in(&String::from_utf8_lossy(&listing), reference.git_ref.as_deref())
            .map_err(|why| format!("{}: {why}", reference.canonical()))
    }

    /// Fetches `commit` and writes the files a theme or snippet installs
    /// (under the reference's path) into `dest`; answers the SHA-256 of
    /// what it wrote (each path and its content hash, sorted).
    pub(crate) fn fetch_files(
        &self,
        reference: &RepoRef,
        commit: &str,
        dest: &Path,
    ) -> Result<String, String> {
        let scratch = tempfile::tempdir().map_err(|e| e.to_string())?;
        let repo = scratch.path();
        self.run(None, &["init", "-q", "--bare", &repo.to_string_lossy()])?;
        let url = self.clone_url(reference);
        self.run(Some(repo), &["fetch", "-q", "--depth", "1", "--no-tags", "--", &url, commit])
            .map_err(|why| format!("{}: fetching {commit}: {why}", reference.canonical()))?;
        let prefix =
            if reference.path.is_empty() { String::new() } else { format!("{}/", reference.path) };
        let listing = self.run(Some(repo), &["ls-tree", "-r", "-l", "--full-tree", commit])?;
        let mut wanted: Vec<(String, u64)> = Vec::new();
        for line in String::from_utf8_lossy(&listing).lines() {
            // `MODE TYPE SHA SIZE\tPATH`
            let Some((meta, path)) = line.split_once('\t') else { continue };
            let fields: Vec<&str> = meta.split_whitespace().collect();
            let [mode, "blob", _, size] = fields.as_slice() else { continue };
            if *mode != "100644" && *mode != "100755" {
                continue; // no links, no submodules
            }
            let Some(relative) = path.strip_prefix(&prefix) else { continue };
            let installs = relative == community::THEME_MARKER
                || relative == community::SNIPPET_MARKER
                || SNIPPET_FILES.contains(&relative)
                || relative
                    .strip_prefix("themes/")
                    .is_some_and(|name| !name.contains('/') && name.ends_with(".json"))
                || community::art::is_art_path(relative)
                || community::fonts::is_fonts_path(relative);
            if installs {
                wanted.push((relative.to_owned(), size.parse().unwrap_or(u64::MAX)));
            }
        }
        let most = community::MAX_THEMES
            .saturating_add(SNIPPET_FILES.len())
            .saturating_add(2)
            .saturating_add(community::art::MAX_IMAGES)
            .saturating_add(cmux_config::font_faces::MAX_FACES)
            .saturating_add(community::fonts::MAX_LICENSE_FILES);
        if wanted.len() > most {
            return Err(format!(
                "{}: too many files to be a theme or snippet",
                reference.canonical()
            ));
        }
        let mut digest = Vec::new();
        let mut art_bytes: u64 = 0;
        for (relative, size) in wanted {
            let cap = if community::art::is_art_path(&relative) {
                art_bytes = art_bytes.saturating_add(size);
                if art_bytes > community::art::MAX_ART_BYTES {
                    return Err(format!(
                        "{}: images larger than {} MiB together",
                        reference.canonical(),
                        community::art::MAX_ART_BYTES / (1024 * 1024)
                    ));
                }
                community::art::MAX_IMAGE_BYTES
            } else if community::fonts::is_font_path(&relative) {
                cmux_config::font_faces::MAX_FACE_BYTES
            } else if community::fonts::is_license_path(&relative) {
                community::fonts::MAX_LICENSE_BYTES
            } else {
                community::MAX_MARKER_BYTES
            };
            if size > cap {
                return Err(format!("{relative}: larger than {} KiB", cap / 1024));
            }
            let bytes = self
                .run(Some(repo), &["cat-file", "blob", &format!("{commit}:{prefix}{relative}")])?;
            let file = dest.join(&relative);
            if let Some(parent) = file.parent() {
                std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
            }
            std::fs::write(&file, &bytes).map_err(|e| e.to_string())?;
            digest.push(format!("{relative}\0{}", hex(&Sha256::digest(&bytes))));
        }
        digest.sort();
        Ok(hex(&Sha256::digest(digest.join("\n").as_bytes())))
    }

    /// Which tier the repository at `reference` is (its marker file at the
    /// path), or `None` (an extension, or anything else): one `ls-remote`
    /// and a shallow fetch of the commit's trees only (no file contents).
    pub(crate) fn tier_of(&self, reference: &RepoRef) -> Result<Option<Tier>, String> {
        let resolved = self.resolve(reference)?;
        let scratch = tempfile::tempdir().map_err(|e| e.to_string())?;
        let repo = scratch.path();
        self.run(None, &["init", "-q", "--bare", &repo.to_string_lossy()])?;
        let url = self.clone_url(reference);
        self.run(
            Some(repo),
            &[
                "fetch",
                "-q",
                "--depth",
                "1",
                "--no-tags",
                "--filter=blob:none",
                "--",
                &url,
                &resolved.commit,
            ],
        )?;
        let tree = if reference.path.is_empty() {
            resolved.commit
        } else {
            format!("{}:{}", resolved.commit, reference.path)
        };
        let listing = self.run(Some(repo), &["ls-tree", "--name-only", &tree])?;
        let names = String::from_utf8_lossy(&listing);
        Ok([Tier::Theme, Tier::Snippet]
            .into_iter()
            .find(|tier| names.lines().any(|name| name == tier.marker())))
    }

    /// Whether the registry repository's list for `tier` lists this
    /// repository (and path): best effort; no answer is not reviewed.
    pub(super) fn reviewed(&self, tier: Tier, reference: &RepoRef) -> bool {
        if self.local_base.is_some() {
            return false;
        }
        let Ok(scratch) = tempfile::tempdir() else { return false };
        let repo = scratch.path();
        let list = format!("{}s.json", tier.name());
        let text = self
            .run(None, &["init", "-q", "--bare", &repo.to_string_lossy()])
            .and_then(|_| {
                self.run(Some(repo), &["fetch", "-q", "--depth", "1", "--", REGISTRY_REPO, "main"])
            })
            .and_then(|_| {
                self.run(Some(repo), &["cat-file", "blob", &format!("FETCH_HEAD:{list}")])
            });
        text.is_ok_and(|text| listed(&String::from_utf8_lossy(&text), reference))
    }
}

/// Whether a registry list (`[{repo, path?}, ...]`) names `reference`.
pub(crate) fn listed(list: &str, reference: &RepoRef) -> bool {
    let Ok(Value::Array(entries)) = serde_json::from_str::<Value>(list) else { return false };
    let want = format!("{}/{}/{}", reference.host, reference.owner, reference.repo);
    entries.iter().any(|entry| {
        let Some(repo) = entry["repo"].as_str() else { return false };
        let named = match repo.strip_prefix("https://") {
            Some(url) => url.trim_end_matches('/').trim_end_matches(".git").to_owned(),
            None => format!("github.com/{repo}"),
        };
        named.eq_ignore_ascii_case(&want)
            && entry["path"].as_str().unwrap_or_default().trim_matches('/') == reference.path
    })
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}
