//! The machine ids of this OS account's cmux installs that joined on this very box, so a list of
//! the person's machines can say "on this Mac" from this box's own records.
//!
//! SECURITY: never from what a machine says about itself (its name or host name): an install is here
//! only when its record in this account's own acpmux homes was provably joined on this box.
use std::path::Path;

fn machine_ids_here(_account: &Path) -> Vec<String> {
    Vec::new()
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
        let join = |home: &str, id: &str, change: &dyn Fn(&mut MachineCredential)| {
            let home = account.path().join(home);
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
        join(".acpmux", "machine_main", &|_| {});
        join(".acpmux/builds/com.cmuxterm.app", "machine_release", &|_| {});
        // Moved here from another Mac with its whole home: its id is that Mac's, also once settled here.
        join(".acpmux/builds/a", "machine_copied", &|r| r.host_fingerprint = Some("other".into()));
        join(".acpmux/builds/b", "machine_settled", &|r| {
            r.cloned = true;
            r.cloned_on = Some(here.clone());
        });
        join(".acpmux/builds/c", "machine_revoked", &|r| r.revoked = true);
        join(".acpmux/builds/d", "machine_unproven", &|r| r.host_fingerprint = None);
        join(".acpmux/builds/e", "machine_left", &|r| r.credential.clear());
        std::fs::create_dir_all(account.path().join(".acpmux/builds/f")).unwrap();
        std::fs::write(account.path().join(".acpmux/builds/f/machine-credential.json"), "{")
            .unwrap();
        assert_eq!(machine_ids_here(account.path()), ["machine_main", "machine_release"]);
    }
}
