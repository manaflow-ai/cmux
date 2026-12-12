use super::*;

fn studio() -> Reading {
    Reading {
        os: "macos",
        arch: "aarch64",
        cpus: 12,
        ram_total: 64 << 30,
        ram_free_fraction: Some(0.5),
        disk_free: Some(300 << 30),
        cpu_busy_pct: Some(25.0),
        sessions: 3,
    }
}

#[test]
fn a_reading_reports_what_is_left_free() {
    let c = capacity_from("studio", &studio()).unwrap();
    assert_eq!(c.host_id, "studio");
    assert_eq!(c.region, "joined");
    assert_eq!(c.state, "ready");
    assert_eq!(c.capabilities.arch, "arm64");
    assert_eq!(c.capabilities.os, "macos");
    assert_eq!(c.capabilities.max_vcpu, 12.0);
    assert_eq!(c.capabilities.max_mem_gib, 64.0);
    assert_eq!(c.free_vcpu, 9.0);
    assert_eq!(c.free_mem_gib, 32.0);
    assert_eq!(c.free_disk_gib, 300.0);
    assert_eq!(c.sessions_running, 3);
    assert_eq!(c.load, 3.0);
}

#[test]
fn an_unknown_or_overloaded_reading_is_never_more_free_than_the_box() {
    let busy = Reading { cpu_busy_pct: Some(400.0), ram_free_fraction: Some(1.7), ..studio() };
    let c = capacity_from("studio", &busy).unwrap();
    assert_eq!(c.free_vcpu, 0.0);
    assert_eq!(c.free_mem_gib, 64.0);
    let unknown =
        Reading { cpu_busy_pct: None, ram_free_fraction: None, disk_free: None, ..studio() };
    let c = capacity_from("studio", &unknown).unwrap();
    assert_eq!(c.free_vcpu, 12.0);
    assert_eq!(c.free_mem_gib, 0.0, "no meter sample is no free memory");
    assert_eq!(c.free_disk_gib, 0.0);
}

#[test]
fn only_the_platforms_the_contract_names_report() {
    assert!(capacity_from("pc", &Reading { os: "windows", ..studio() }).is_none());
    assert!(capacity_from("pi", &Reading { arch: "arm", ..studio() }).is_none());
    let linux = Reading { os: "linux", arch: "x86_64", ..studio() };
    assert_eq!(capacity_from("box", &linux).unwrap().capabilities.arch, "x86_64");
    let long = "m".repeat(300);
    assert_eq!(capacity_from(&long, &studio()).unwrap().host_id.len(), 128);
    assert_eq!(capacity_from("", &studio()).unwrap().host_id, "joined");
}
