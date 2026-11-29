use super::*;

fn hub(dir: &Path) -> Arc<Hub> {
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    Hub::new(cfg.clone(), crate::store::open(&cfg.store, dir).unwrap())
}

fn staged_backup(sessions: &Path, id: &str) -> PathBuf {
    let backup = sessions.join(format!(".{id}.replacement-backup"));
    std::fs::create_dir_all(backup.join("events")).unwrap();
    std::fs::write(backup.join("session.json"), "{}").unwrap();
    std::fs::write(backup.join("events").join("000001.ndjson"), "{}\n").unwrap();
    std::fs::write(backup.with_extension("replacement-state.json"), "{}").unwrap();
    backup
}

fn names(dir: &Path) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(dir)
        .unwrap()
        .flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    names
}

#[tokio::test]
async fn a_committed_moves_old_store_leaves_its_backup_path_at_once_and_is_deleted_after() {
    let dir = tempfile::tempdir().unwrap();
    let id = uuid::Uuid::now_v7().to_string();
    let backup = staged_backup(dir.path(), &id);
    retire_committed_backup(&backup);
    assert!(
        std::fs::symlink_metadata(&backup).is_err(),
        "the next move needs the backup path free"
    );
    assert!(!backup.with_extension("replacement-state.json").exists());
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while !names(dir.path()).is_empty() {
        assert!(std::time::Instant::now() < deadline, "left behind: {:?}", names(dir.path()));
        tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    }
}

#[test]
fn a_retire_outside_a_runtime_deletes_in_place() {
    let dir = tempfile::tempdir().unwrap();
    let id = uuid::Uuid::now_v7().to_string();
    retire_committed_backup(&staged_backup(dir.path(), &id));
    assert_eq!(names(dir.path()), Vec::<String>::new());
}

#[tokio::test]
async fn a_start_sweeps_an_old_store_a_stop_left_mid_delete() {
    let dir = tempfile::tempdir().unwrap();
    let hub = hub(dir.path());
    let sessions = hub.store.session_path("probe").unwrap().parent().unwrap().to_path_buf();
    std::fs::create_dir_all(&sessions).unwrap();
    let id = uuid::Uuid::now_v7().to_string();
    let left = sessions.join(format!(".{id}.replacement-backup{RETIRED_BACKUP_TAG}0123"));
    std::fs::create_dir_all(left.join("events")).unwrap();
    std::fs::write(left.join("session.json"), "{}").unwrap();
    let kept = sessions.join(&id);
    std::fs::create_dir_all(&kept).unwrap();
    hub.recover_staged_replacements();
    assert!(!left.exists(), "the half-deleted old store stays");
    assert!(kept.exists(), "the sweep took a live chat's store");
    assert!(!is_retired_backup(&format!(".{id}.replacement-backup")));
}
