use super::super::tests::{fake_machine, machine};
use super::*;

#[test]
fn contract_capacity_counts_evictable_memory_and_running_vcpus() {
    let ms = [
        machine("run", RunState::Running, false, 1, 1),
        machine("mem", RunState::Paused, false, 1, 1),
        machine("disk", RunState::Paused, true, 1, 1),
    ];
    // 16 GiB budget: 8 GiB resident (run + mem), 1 GiB reserved, so 7 GiB unspent.
    let c = contract_capacity(&ms, 16384, 1024, true, 8, 4096, 100);
    assert_eq!(c["mem_mib_free"], 7168 + 4096, "a paused in-memory machine can be written out");
    assert_eq!(c["vcpus_free"], 6, "only running machines use vCPUs");
    assert_eq!(c["vms"], 3);
    assert_eq!(c["max_vms"], 3 + 1, "one more default-size machine fits the unspent budget");
    let c = contract_capacity(&ms, 16384, 1024, false, 8, 4096, 100);
    assert_eq!(c["mem_mib_free"], 7168);
    assert_eq!(contract_capacity(&ms, 1 << 30, 0, true, 8, 4096, 5)["max_vms"], 5, "slot cap");
}

#[test]
fn a_draining_host_reports_no_room() {
    let ms = [machine("run", RunState::Running, false, 1, 1)];
    let mut c = contract_capacity(&ms, 16384, 0, true, 8, 4096, 100);
    assert!(c["max_vms"].as_u64().unwrap() > 1);
    drained(&mut c);
    assert_eq!(c["max_vms"], 1, "the machines it has, none more");
    assert_eq!(c["mem_mib_free"], 0);
    assert_eq!(c["draining"], true);
}

/// A draining host starts nothing: a resume answers host_full until the marker goes.
#[tokio::test]
async fn a_draining_host_refuses_to_start_machines() {
    let m = fake_machine("drain", RunState::Paused, &[], 0).await;
    std::fs::write(m.root.join(DRAIN_FILE), "").unwrap();
    assert!(m.host.draining());
    let err = m.host.resume(&m.id).await.unwrap_err();
    assert!(matches!(err, VmdError::HostFull(ref msg) if msg.contains("draining")), "{err}");
    assert_eq!(m.host.capacity()["draining"], true);
    assert_eq!(m.host.contract_capacity()["max_vms"], 1);
    std::fs::remove_file(m.root.join(DRAIN_FILE)).unwrap();
    assert!(!m.host.draining());
    m.host.resume(&m.id).await.unwrap();
    std::fs::remove_dir_all(&m.root).unwrap();
}
