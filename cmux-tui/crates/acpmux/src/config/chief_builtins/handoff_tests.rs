use super::*;
use std::os::unix::fs::{PermissionsExt, symlink};

fn fixture(test: impl FnOnce(&Path, &Path, &Path, &Path)) {
    let dir = cmux_unix_socket::short_test_dir("chh");
    let user = std::fs::canonicalize(dir.path()).unwrap();
    let root = user.join("chief");
    let home = root.join("acpmux");
    let socket = home.join("acpmux.sock");
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir(root.join("optchat")).unwrap();
    for folder in [&root, &home, &root.join("optchat")] {
        std::fs::set_permissions(folder, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    test(&user, &home, &socket, &root);
}

#[test]
fn consumes_a_recent_binding_once_and_defers_to_any_explicit_setting() {
    fixture(|user, home, socket, root| {
        assert_eq!(take(home, socket, user, false), None);
        let record = home.join(FILE);
        let put =
            || home_fs::write(&record, binding(home, socket, root).unwrap().as_bytes()).unwrap();
        put();
        assert_eq!(take(home, socket, user, false), Some((root.to_owned(), None)));
        assert_eq!(take(home, socket, user, false), None);
        put();
        assert_eq!(take(home, socket, user, true), None);
        assert!(!record.exists());
        put();
        let earlier = std::time::SystemTime::now() - MAX_AGE - Duration::from_secs(1);
        std::fs::File::open(&record).unwrap().set_modified(earlier).unwrap();
        assert_eq!(take(home, socket, user, false), None);
        assert!(!record.exists());
    });
}

#[test]
fn changed_socket_replaced_directory_and_client_selected_path_never_restore() {
    fixture(|user, home, socket, root| {
        let record = home.join(FILE);
        let key = binding(home, socket, root).unwrap();
        home_fs::write(&record, key.as_bytes()).unwrap();
        assert_eq!(take(home, &home.join("other.sock"), user, false), None);
        home_fs::write(&record, user.as_os_str().as_encoded_bytes()).unwrap();
        assert_eq!(take(home, socket, user, false), None);
        home_fs::write(&record, key.as_bytes()).unwrap();
        std::fs::rename(root.join("optchat"), root.join("older")).unwrap();
        std::fs::create_dir(root.join("optchat")).unwrap();
        std::fs::set_permissions(root.join("optchat"), std::fs::Permissions::from_mode(0o700))
            .unwrap();
        assert_eq!(take(home, socket, user, false), None);
        assert!(candidate(&user.join("other"), user).is_none());
        assert!(candidate(&user.join("acpmux"), user).is_none());
        assert!(candidate(Path::new("relative/acpmux"), user).is_none());
    });
}

#[test]
fn replacing_the_acpmux_home_at_the_same_path_invalidates_the_binding() {
    fixture(|user, home, socket, root| {
        let key = binding(home, socket, root).unwrap();
        std::fs::rename(home, root.join("first")).unwrap();
        std::fs::create_dir(home).unwrap();
        std::fs::set_permissions(home, std::fs::Permissions::from_mode(0o700)).unwrap();
        home_fs::write(home.join(FILE), key.as_bytes()).unwrap();
        assert_eq!(take(home, socket, user, false), None);
    });
}

#[test]
fn refuses_redirects_a_writable_parent_and_nonprivate_data() {
    fixture(|user, home, socket, root| {
        let elsewhere = home.join("elsewhere");
        home_fs::write(&elsewhere, binding(home, socket, root).unwrap().as_bytes()).unwrap();
        symlink(&elsewhere, home.join(FILE)).unwrap();
        assert_eq!(take(home, socket, user, false), None);
        assert!(elsewhere.exists());
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert!(binding(home, socket, root).is_some());
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o775)).unwrap();
        assert!(binding(home, socket, root).is_none());
        std::fs::set_permissions(root, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::set_permissions(root.join("optchat"), std::fs::Permissions::from_mode(0o755))
            .unwrap();
        assert!(binding(home, socket, root).is_none());
        std::fs::set_permissions(root.join("optchat"), std::fs::Permissions::from_mode(0o700))
            .unwrap();
        std::fs::rename(root.join("optchat"), root.join("older")).unwrap();
        symlink(root.join("older"), root.join("optchat")).unwrap();
        assert!(binding(home, socket, root).is_none());
    });
}

#[test]
fn a_saved_pin_cannot_encode_a_second_key() {
    let together = Pins::from([("CMUX_TUI_SOCKET".into(), "a\0CMUX_MUX_SOCKET\0b".into())]);
    let separate = Pins::from([
        ("CMUX_TUI_SOCKET".into(), "a".into()),
        ("CMUX_MUX_SOCKET".into(), "b".into()),
    ]);
    assert_ne!(direct_marker(&together), direct_marker(&separate));
}
