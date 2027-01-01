//! The hub node keys of this OS account's cmux installs that joined on this very box, so a second
//! cmux here is not taken for another machine.
//!
//! SECURITY: read from this box's own join records only, never from what a machine says about
//! itself (its host name).

use std::path::Path;

use super::{load_at, record_own_here};

/// Whether node key `key` (a hub `daemonId`) is of an install of this account on this box.
pub(crate) fn is_here(key: &str) -> bool {
    crate::machine_consent::account_home().is_ok_and(|account| is_here_in(&account, key))
}

/// [`is_here`] over the acpmux homes of `account`: the shared one and each build's own
/// (`builds/<key>`). A record copied here from another box holds that box's key, so it never counts.
fn is_here_in(account: &Path, key: &str) -> bool {
    let shared = crate::config::resolve_supervised_home(account);
    let builds = std::fs::read_dir(shared.join("builds")).into_iter().flatten().flatten();
    std::iter::once(shared)
        .chain(builds.map(|build| build.path()))
        .filter(|home| record_own_here(home))
        .filter_map(|home| load_at(&home).ok().flatten())
        .any(|record| {
            !record.cloned && !record.credential.is_empty() && record.wg_public_key == key
        })
}

#[cfg(test)]
mod tests {
    use super::super::{CREDENTIAL_FILE, MachineCredential};
    use super::is_here_in;

    #[test]
    fn only_an_install_joined_on_this_box_is_here() {
        let account = tempfile::tempdir().unwrap();
        let here = crate::host_fingerprint::current().unwrap();
        let shared = crate::config::resolve_supervised_home(account.path());
        let join = |home: &str, key: &str, change: &dyn Fn(&mut MachineCredential)| {
            let home = shared.join(home);
            std::fs::create_dir_all(&home).unwrap();
            let mut record = MachineCredential {
                credential: "cmm_x".into(),
                wg_public_key: key.into(),
                host_fingerprint: Some(here.clone()),
                ..Default::default()
            };
            change(&mut record);
            let file = home.join(CREDENTIAL_FILE);
            std::fs::write(&file, serde_json::to_vec(&record).unwrap()).unwrap();
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).unwrap();
            }
        };
        let is_here = |key: &str| is_here_in(account.path(), key);
        assert!(!is_here("main"), "no acpmux home");
        join("", "main", &|_| {});
        join("builds/trial", "trial", &|_| {});
        // The whole home came from another Mac: the key is that Mac's.
        join("builds/a", "copied", &|r| r.host_fingerprint = Some("other".into()));
        join("builds/b", "settled", &|r| {
            r.cloned = true;
            r.cloned_on = Some(here.clone());
        });
        join("builds/c", "revoked", &|r| r.revoked = true);
        join("builds/d", "unproven", &|r| r.host_fingerprint = None);
        assert!(is_here("main") && is_here("trial"));
        for key in ["copied", "settled", "revoked", "unproven", "", "elsewhere"] {
            assert!(!is_here(key), "{key}");
        }
    }
}
