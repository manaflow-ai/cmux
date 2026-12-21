use super::*;

// Real output, captured 2026-12-10 on a Mac (macOS 27.2.1) and a
// Linux server (Ubuntu, iproute2 `ss`, busybox `netstat`); public
// addresses are replaced with documentation ranges.
const MACOS_NETSTAT_ANV: &str = include_str!("../tests/fixtures/macos-netstat-anv.txt");
const MACOS_LSOF: &str = include_str!("../tests/fixtures/macos-lsof.txt");
const MACOS_NETSTAT_LTN: &str = include_str!("../tests/fixtures/macos-netstat-ltn.txt");
const LINUX_SS_LTNP: &str = include_str!("../tests/fixtures/linux-ss-ltnp.txt");
const LINUX_NETSTAT_LTN: &str = include_str!("../tests/fixtures/linux-netstat-ltn.txt");

#[test]
fn macos_netstat_dot_separated_listeners_only() {
    assert_eq!(
        listening_ports(MACOS_NETSTAT_ANV),
        vec![
            88, 3283, 4026, 7319, 18431, 18432, 18433, 18434, 18435, 18436, 18440, 18765, 18766,
            18788, 40000, 47536, 52605, 63005
        ],
        "IPv4 `a.b.c.d.port`, IPv6 `x::.port`, `*.port`; ESTABLISHED rows are not listeners"
    );
}

#[test]
fn macos_lsof_listeners() {
    assert_eq!(
        listening_ports(MACOS_LSOF),
        vec![4026, 7319, 18433, 18434, 18435, 18436, 18440, 18790, 47613, 47614, 62514, 63005]
    );
}

#[test]
fn macos_netstat_ltn_is_the_bug_it_lists_connections_not_listeners() {
    // What the daemon ran on macOS before: BSD netstat ignores -l and
    // prints connections, so its rows must yield no listening port.
    assert!(MACOS_NETSTAT_LTN.contains("ESTABLISHED"));
    assert_eq!(listening_ports(MACOS_NETSTAT_LTN), Vec::<u16>::new());
}

#[test]
fn linux_ss_colon_separated_with_scopes_and_brackets() {
    assert_eq!(
        listening_ports(LINUX_SS_LTNP),
        vec![22, 53, 3900, 5432, 7076, 8797, 47959, 49368, 49855]
    );
}

#[test]
fn linux_netstat_colon_separated_ipv6_without_brackets() {
    assert_eq!(
        listening_ports(LINUX_NETSTAT_LTN),
        vec![22, 53, 3306, 3900, 7076, 8797, 47959, 49855]
    );
}

#[test]
fn endpoint_fields_need_an_address_before_the_separator() {
    assert_eq!(endpoint_port("127.0.0.1:631"), Some(631));
    assert_eq!(endpoint_port("127.0.0.1.631"), Some(631));
    assert_eq!(endpoint_port("::1.631"), Some(631));
    assert_eq!(endpoint_port(":::22"), Some(22));
    assert_eq!(endpoint_port("*.88"), Some(88));
    assert_eq!(endpoint_port("*:88"), Some(88));
    assert_eq!(endpoint_port("[::]:22"), Some(22));
    assert_eq!(endpoint_port("[2001:db8::1]%wg0:47959"), Some(47959));
    assert_eq!(endpoint_port("fe80::1%lo0.5000"), Some(5000));
    assert_eq!(endpoint_port("python3.11"), None, "an lsof command name");
    assert_eq!(endpoint_port("0.0.0.0:*"), None);
    assert_eq!(endpoint_port("*.*"), None);
    assert_eq!(endpoint_port("4096"), None);
    assert_eq!(endpoint_port("127.0.0.1:0"), None);
    assert_eq!(endpoint_port("127.0.0.1:70000"), None);
}

fn listener(addr: &str, port: u16) -> Listener {
    Listener { addr: addr.parse().unwrap(), port, uid: 0, v4_too: false }
}

#[test]
fn ss_rows_read_back_as_ss_output() {
    let table = [listener("127.0.0.1", 631), listener("::", 22), listener("0.0.0.0", 22)];
    let holders =
        [(listener("127.0.0.1", 631), Holder { command: "cupsd".into(), pid: 42, fd: 7 })];
    let rows = ss_rows(&table, &holders);
    assert_eq!(
        rows,
        "LISTEN 0 0 0.0.0.0:22 0.0.0.0:*\n\
         LISTEN 0 0 [::]:22 [::]:*\n\
         LISTEN 0 0 127.0.0.1:631 0.0.0.0:* users:((\"cupsd\",pid=42,fd=7))\n"
    );
    assert_eq!(listening_ports(&rows), vec![22, 631]);
    // The same columns as `ss -H -ltnp`: the local endpoint is field 3.
    let fields: Vec<&str> = rows.lines().nth(2).unwrap().split_whitespace().collect();
    assert_eq!(fields[3], "127.0.0.1:631");
}

#[test]
fn ss_rows_list_a_listener_libproc_alone_found() {
    let holders = [
        (listener("127.0.0.1", 5173), Holder { command: "node".into(), pid: 9, fd: 21 }),
        (listener("127.0.0.1", 5173), Holder { command: "node".into(), pid: 10, fd: 21 }),
    ];
    let rows = ss_rows(&[], &holders);
    assert_eq!(
        rows,
        "LISTEN 0 0 127.0.0.1:5173 0.0.0.0:* users:((\"node\",pid=9,fd=21),(\"node\",pid=10,fd=21))\n"
    );
}

#[test]
fn bsd_netstat_listeners_keep_family_and_wildcards() {
    let found = bsd_netstat_listeners(MACOS_NETSTAT_ANV);
    assert_eq!(found.len(), 18, "the LISTEN rows only");
    let ard = found.iter().find(|l| l.port == 3283).unwrap();
    assert_eq!(ard.addr, "::".parse::<IpAddr>().unwrap());
    assert!(ard.v4_too, "tcp46 is dual stack");
    let local = found.iter().find(|l| l.port == 18766).unwrap();
    assert_eq!(local.addr, "127.0.0.1".parse::<IpAddr>().unwrap());
    assert!(bsd_netstat_listeners(MACOS_NETSTAT_LTN).is_empty());
}
