//! Secret file and folder name checks shared by `cmux link access` and `cmux link seed fetch`.

/// File names that never go from a shared folder (ASCII case folded):
/// env, credential and key files. Best effort: a secret under any other
/// name goes with the folder the person shared.
pub const SECRET_NAMES: &[&str] = &[
    ".netrc",
    ".git-credentials",
    ".npmrc",
    ".pypirc",
    ".pgpass",
    ".htpasswd",
    ".vault-token",
    ".boto",
    ".s3cfg",
    ".terraformrc",
    ".dockercfg",
    ".yarnrc.yml",
    "credentials",
    "credentials.json",
    "credentials.toml",
    ".credentials.json",
    ".claude.json",
    "id_rsa",
    "id_dsa",
    "id_ecdsa",
    "id_ecdsa_sk",
    "id_ed25519",
    "id_ed25519_sk",
];

/// File name endings that never go from a shared folder.
pub const SECRET_SUFFIXES: &[&str] = &[
    ".keychain",
    ".keychain-db",
    ".pem",
    ".key",
    ".p12",
    ".pfx",
    ".ppk",
    ".jks",
    ".keystore",
    ".tfstate",
    ".tfvars",
];

/// Paths (ending a relative path, ASCII case folded) of agent and tool sign-ins that never go: a
/// project's own `.claude` or `.config` files do.
pub const SECRET_PATHS: &[&str] = &[
    ".codex/auth.json",
    ".claude/.credentials.json",
    ".config/gh/hosts.yml",
    ".docker/config.json",
];

/// cmux's sign-in, `.config/<dir>/auth.json`, never goes, in Classic's folder or NEXT's own.
pub const CMUX_CONFIG_DIRS: &[&str] = &["cmux", "cmux-next"];

/// Folders whose files never go from a shared folder.
pub const SECRET_FOLDERS: &[&str] =
    &[".ssh", ".aws", ".gnupg", ".kube", ".docker", ".azure", "gcloud", ".gem", ".cargo"];

/// Whether the file at `relative` (in a shared folder) is a secret file.
pub fn is_secret(relative: &str) -> bool {
    let folded = relative.to_ascii_lowercase();
    let ends = |path: &str| folded == path || folded.ends_with(&format!("/{path}"));
    if SECRET_PATHS.iter().any(|path| ends(path))
        || CMUX_CONFIG_DIRS.iter().any(|dir| ends(&format!(".config/{dir}/auth.json")))
    {
        return true;
    }
    let mut names = relative.split('/').peekable();
    while let Some(name) = names.next() {
        let lower = name.to_ascii_lowercase();
        if names.peek().is_some() {
            if SECRET_FOLDERS.contains(&lower.as_str()) {
                return true;
            }
            continue;
        }
        return lower.starts_with(".env")
            || SECRET_NAMES.contains(&lower.as_str())
            || SECRET_SUFFIXES.iter().any(|suffix| lower.ends_with(suffix));
    }
    false
}
