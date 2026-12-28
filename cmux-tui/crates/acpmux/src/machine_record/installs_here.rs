//! The machine ids of this OS account's cmux installs that joined on this very box, so a list of
//! the person's machines can say "on this Mac" from this box's own records.
//!
//! SECURITY: never from what a machine says about itself (its name or host name): an install is here
//! only when its record in this account's own acpmux homes was provably joined on this box.
use std::path::Path;

use super::{load_at, record_own_here};

/// The ids, sorted: the shared acpmux home of `account` and each build's own (`builds/<key>`), with
/// a live join made on this box. A home moved here from another box names that box's id, so it never
/// counts, also once it was settled here.
fn machine_ids_here(account: &Path) -> Vec<String> {
    let shared = crate::config::resolve_supervised_home(account);
    let builds = std::fs::read_dir(shared.join("builds")).into_iter().flatten().flatten();
    let mut ids: Vec<String> = std::iter::once(shared)
        .chain(builds.map(|build| build.path()))
        .filter(|home| record_own_here(home))
        .filter_map(|home| load_at(&home).ok().flatten())
        .filter(|record| !record.cloned && !record.credential.is_empty())
        .map(|record| record.machine_id)
        .collect();
    ids.sort();
    ids.dedup();
    ids
}

/// [`machine_ids_here`] for the account this process runs as.
pub(crate) fn ids() -> Vec<String> {
    crate::machine_consent::account_home()
        .map(|account| machine_ids_here(&account))
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::super::MachineCredential;
    use super::machine_ids_here;

    #[test]
    fn only_an_install_joined_on_this_box_is_here() {
        let account = tempfile::tempdir().unwrap();
        let here = crate::host_fingerprint::current().unwrap();
        let shared = crate::config::resolve_supervised_home(account.path());
        let join = |home: &str, id: &str, change: &dyn Fn(&mut MachineCredential)| {
            let home = shared.join(home);
            std::fs::create_dir_all(&home).unwrap();
            let mut record = MachineCredential {
                credential: "cmm_x".into(),
                machine_id: id.into(),
                host_fingerprint: Some(here.clone()),
                ..Default::default()
            };
            change(&mut record);
            crate::cloud_join::save_at(&home, &record).unwrap();
        };
        assert!(machine_ids_here(account.path()).is_empty(), "no acpmux home");
        join("", "machine_main", &|_| {});
        join("builds/release", "machine_release", &|_| {});
        // Moved here from another Mac with its whole home: its id is that Mac's, also once settled here.
        join("builds/a", "machine_copied", &|r| r.host_fingerprint = Some("other".into()));
        join("builds/b", "machine_settled", &|r| {
            r.cloned = true;
            r.cloned_on = Some(here.clone());
        });
        join("builds/c", "machine_revoked", &|r| r.revoked = true);
        join("builds/d", "machine_unproven", &|r| r.host_fingerprint = None);
        join("builds/e", "machine_left", &|r| r.credential.clear());
        std::fs::create_dir_all(shared.join("builds/f")).unwrap();
        std::fs::write(shared.join("builds/f/machine-credential.json"), "{").unwrap();
        assert_eq!(machine_ids_here(account.path()), ["machine_main", "machine_release"]);
    }
}
