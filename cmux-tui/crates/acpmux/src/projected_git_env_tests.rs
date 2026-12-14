use super::*;
use std::path::Path;

fn env(pairs: &[(&str, &str)]) -> Vec<(String, String)> {
    pairs.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect()
}

#[test]
fn the_stat_config_goes_after_the_environments_own_entries() {
    let out = entries_with(&env(&[
        ("GIT_CONFIG_COUNT", "2"),
        ("GIT_CONFIG_KEY_0", "credential.helper"),
        ("GIT_CONFIG_VALUE_0", "x"),
        ("GIT_CONFIG_KEY_1", "a.b"),
        ("GIT_CONFIG_VALUE_1", "c"),
    ]));
    assert_eq!(
        out,
        env(&[
            ("GIT_CONFIG_KEY_2", "core.checkStat"),
            ("GIT_CONFIG_VALUE_2", "minimal"),
            ("GIT_CONFIG_KEY_3", "core.trustctime"),
            ("GIT_CONFIG_VALUE_3", "false"),
            ("GIT_CONFIG_COUNT", "4"),
        ])
    );
}

#[test]
fn with_no_entries_the_stat_config_starts_at_zero() {
    let out = entries_with(&[]);
    assert_eq!(out[0], ("GIT_CONFIG_KEY_0".to_owned(), "core.checkStat".to_owned()));
    assert_eq!(out.last().unwrap(), &("GIT_CONFIG_COUNT".to_owned(), "2".to_owned()));
}

#[test]
fn a_folder_that_is_no_projection_gets_nothing() {
    let dir = tempfile::tempdir().unwrap();
    assert!(entries(&[], dir.path()).is_empty());
}

#[test]
fn git_reads_the_entries_it_is_given() {
    let dir = tempfile::tempdir().unwrap();
    assert!(
        std::process::Command::new("git")
            .args(["init", "-q"])
            .arg(dir.path())
            .status()
            .unwrap()
            .success()
    );
    let out = std::process::Command::new("git")
        .arg("-C")
        .arg(dir.path())
        .args(["config", "--get", "core.checkStat"])
        .envs(entries_with(&env(&[("GIT_CONFIG_COUNT", "0")])))
        .output()
        .unwrap();
    assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), "minimal");
}

#[test]
fn only_projection_mounts_enable_the_stat_config() {
    let table = "22 1 8:1 / / rw - ext4 /dev/vda1 rw\n\
        40 22 0:41 / /home/cmux/work/empty\\040folder rw - fuse.cmux cmux-projection:/Users/p/Desktop/empty%20folder rw\n\
        41 22 0:42 / /home/cmux/work/other rw - fuse.sshfs host:/x rw\n";
    assert!(is_projection(Path::new("/home/cmux/work/empty folder/src"), table));
    assert!(!is_projection(Path::new("/home/cmux/work/other"), table));
    assert!(!is_projection(Path::new("/home/cmux/work/plain"), table));
}

#[test]
fn malformed_projection_sources_are_rejected() {
    let table = "40 22 0:41 / /w rw - fuse.cmux cmux-projectionX rw\n\
        41 22 0:41 / /v rw - fuse.cmux cmux-projection:%zz rw\n";
    assert!(!is_projection(Path::new("/w"), table));
    assert!(!is_projection(Path::new("/v"), table));
}
