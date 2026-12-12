use super::*;
use std::os::unix::fs::PermissionsExt as _;

fn stage(home: &Path, files: &[(&str, &str)]) {
    let conf = home.join(".config/cmux");
    let stage_dir = conf.join("environment-files");
    std::fs::create_dir_all(&stage_dir).unwrap();
    std::fs::set_permissions(&stage_dir, std::fs::Permissions::from_mode(0o700)).unwrap();

    let mut manifest = String::new();
    for (rel, body) in files {
        let enc = base64::engine::general_purpose::STANDARD.encode(rel.as_bytes());
        manifest.push_str(&enc);
        manifest.push('\n');
        let dst = stage_dir.join(rel);
        if let Some(parent) = dst.parent() {
            std::fs::create_dir_all(parent).unwrap();
        }
        std::fs::write(&dst, body).unwrap();
        std::fs::set_permissions(&dst, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    let manifest_path = conf.join("environment-files.manifest");
    std::fs::write(&manifest_path, manifest).unwrap();
    std::fs::set_permissions(&manifest_path, std::fs::Permissions::from_mode(0o600)).unwrap();
}

#[test]
fn materializes_nested_env_into_copied_local_folder_and_subdirs() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let project = home.join("work/cmuxterm-hq-a1b2c3");
    let subdir = project.join("packages/api");
    std::fs::create_dir_all(&subdir).unwrap();
    stage(
        home,
        &[("apps/web/.env", "NEXT_PUBLIC_APP=cmux\n"), ("packages/api/.env", "PORT=4000\n")],
    );

    // Launching in a subdirectory still places files at the project root under $HOME/work/<top>.
    apply_in(home, &subdir);

    assert_eq!(
        std::fs::read_to_string(project.join("apps/web/.env")).unwrap(),
        "NEXT_PUBLIC_APP=cmux\n"
    );
    assert_eq!(std::fs::read_to_string(project.join("packages/api/.env")).unwrap(), "PORT=4000\n");
    let mode =
        std::fs::metadata(project.join("apps/web/.env")).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o600);

    // Updating staged content updates the target on next launch.
    stage(home, &[("apps/web/.env", "NEXT_PUBLIC_APP=updated\n")]);
    apply_in(home, &project);
    assert_eq!(
        std::fs::read_to_string(project.join("apps/web/.env")).unwrap(),
        "NEXT_PUBLIC_APP=updated\n"
    );
}

#[test]
fn skips_cwds_outside_home_work() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let outside = home.join("other/project");
    std::fs::create_dir_all(&outside).unwrap();
    std::fs::create_dir_all(home.join("work")).unwrap();
    stage(home, &[("apps/web/.env", "A=1\n")]);

    apply_in(home, &outside);
    assert!(!outside.join("apps/web/.env").exists());
}

#[test]
fn refuses_symlink_escapes_and_bad_permissions() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let project = home.join("work/app-123456");
    let outside = home.join("outside");
    std::fs::create_dir_all(&project).unwrap();
    std::fs::create_dir_all(&outside).unwrap();
    std::os::unix::fs::symlink(&outside, project.join("apps")).unwrap();
    stage(home, &[("apps/.env", "SECRET=1\n")]);

    apply_in(home, &project);
    assert!(!outside.join(".env").exists());

    // Group-readable manifest is refused.
    let safe_project = home.join("work/safe-123456");
    std::fs::create_dir_all(&safe_project).unwrap();
    stage(home, &[("sub/.env", "A=1\n")]);
    std::fs::set_permissions(
        home.join(".config/cmux/environment-files.manifest"),
        std::fs::Permissions::from_mode(0o644),
    )
    .unwrap();
    apply_in(home, &safe_project);
    assert!(!safe_project.join("sub/.env").exists());
}

#[test]
fn validates_relative_paths() {
    assert!(valid_relative_path("apps/web/.env"));
    assert!(valid_relative_path(".env"));
    assert!(!valid_relative_path(""));
    assert!(!valid_relative_path("/etc/passwd"));
    assert!(!valid_relative_path("~/foo"));
    assert!(!valid_relative_path("../escape/.env"));
    assert!(!valid_relative_path("apps/../.env"));
    assert!(!valid_relative_path(".git/config"));
    assert!(!valid_relative_path(".GIT/hooks/pre-commit"));
    assert!(!valid_relative_path("a\\b/.env"));
}
