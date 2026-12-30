use super::{apply, for_machine, hosts_with};
use crate::config::Paths;

#[test]
fn each_machine_gets_its_own_valid_label() {
    let a = for_machine("vm_k3x9aaaaaaaaaaaaaaaa").unwrap();
    let b = for_machine("vm_k3x9aaaaaaaaaaaaaaab").unwrap();
    assert_eq!(a, "cmux-k3x9aaaaaaaaaaaaaaaa");
    assert_ne!(a, b);
    for name in [a, b, for_machine("VM_WEIRD.._id!").unwrap()] {
        assert!(name.len() <= 63, "{name}");
        assert!(name.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-'));
        assert!(!name.ends_with('-') && !name.starts_with('-'), "{name}");
    }
    assert_eq!(for_machine("vm_"), None);
    assert_eq!(for_machine(&format!("vm_{}", "a".repeat(200))).unwrap().len(), 63);
}

#[test]
fn hosts_gets_one_line_for_the_name() {
    let hosts = "127.0.0.1\tlocalhost\n127.0.1.1\tcmux\n::1\tlocalhost\n";
    let next = hosts_with(hosts, "cmux-abc");
    assert_eq!(next, "127.0.0.1\tlocalhost\n127.0.1.1\tcmux-abc\n::1\tlocalhost\n");
    assert_eq!(hosts_with(&next, "cmux-abc"), next);
    assert_eq!(
        hosts_with("127.0.0.1 localhost\n", "cmux-x"),
        "127.0.0.1 localhost\n127.0.1.1\tcmux-x\n"
    );
}

#[test]
fn apply_writes_the_files_under_a_test_root() {
    let root = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(root.path().join("etc")).unwrap();
    std::fs::write(root.path().join("etc/hostname"), "cmux\n").unwrap();
    std::fs::write(root.path().join("etc/hosts"), "127.0.0.1 localhost\n127.0.1.1 cmux\n").unwrap();
    let paths = Paths::new(root.path());
    let name = apply(&paths, "vm_k3x9aaaaaaaaaaaaaaaa").unwrap().unwrap();
    assert_eq!(
        std::fs::read_to_string(root.path().join("etc/hostname")).unwrap(),
        format!("{name}\n")
    );
    let hosts = std::fs::read_to_string(root.path().join("etc/hosts")).unwrap();
    assert!(hosts.contains(&format!("127.0.1.1\t{name}")) && !hosts.contains(" cmux\n"), "{hosts}");
}

#[test]
fn for_machine_and_hosts_with_handle_edge_cases() {
    // Non-ASCII and leading/trailing dashes are stripped cleanly.
    assert_eq!(for_machine("vm_---AbC_123---é---").as_deref(), Some("cmux-abc123"));
    assert_eq!(for_machine("vm_---"), None);

    // Duplicate 127.0.1.1 lines collapse into a single replacement, empty input adds one line.
    assert_eq!(hosts_with("", "cmux-x"), "127.0.1.1\tcmux-x\n");
    assert_eq!(
        hosts_with(
            "127.0.0.1\tlocalhost\n127.0.1.1\told1\n127.0.1.1\told2\n::1\tlocalhost\n",
            "cmux-new"
        ),
        "127.0.0.1\tlocalhost\n127.0.1.1\tcmux-new\n::1\tlocalhost\n",
    );
}
