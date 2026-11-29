//! One network slot per VM, deny by default.
//!
//! Each VM runs inside its own network namespace `vmd-<slot>` holding an identical `tap0`
//! (172.16.0.1/30, fd00:cafe::1/64) and guest address (172.16.0.2, fd00:cafe::2). A snapshot
//! therefore restores into any slot without re-addressing the guest, so forks need no guest-side
//! work. The namespace reaches the host over a veth pair with a slot-unique /30 (10.201.0.0/16)
//! and /64 (fd01:cafe:<slot>::/64); the namespace source-NATs the guest to its veth address and
//! the host masquerades 10.201.0.0/16 and fd01:cafe::/32 out of its uplink.
//!
//! Policy lives in the host's nftables table `cmux_vmd`: a forward-chain verdict map sends each
//! slot's veth to its own chain; a slot with no chain, and every new connection from a guest to the
//! host itself, is dropped. Inbound connections to guests are dropped (only replies pass).
//!
//! A guest sends only from its own address: the namespace drops anything else tap0 hands it
//! (before its source NAT, which rewrites only the guest's address), and each slot chain drops
//! a source other than the namespace's veth address, for namespaces built before that rule.
//! The blocked ranges (`BLOCKED_V4`, `BLOCKED_V6`) apply ahead of an allow list too, so no
//! policy reaches metadata, the host, the tailnet or another slot.

use std::net::IpAddr;

use anyhow::{Context, Result, bail};
use cmux_process::Command;
use serde::{Deserialize, Serialize};

use crate::cmd;

/// Highest slot number; 10.201.0.0/16 holds 16384 /30s.
pub const MAX_SLOT: u16 = 16383;
pub const GUEST_IP: &str = "172.16.0.2";
pub const GATEWAY_IP: &str = "172.16.0.1";
pub const GUEST_IP6: &str = "fd00:cafe::2";
pub const GATEWAY_IP6: &str = "fd00:cafe::1";
const TABLE: &str = "cmux_vmd";

/// What a guest may reach. The default reaches nothing.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "mode", rename_all = "snake_case")]
pub enum Egress {
    #[default]
    None,
    /// The public internet: private, link-local, CGNAT/tailnet, loopback, multicast and metadata
    /// ranges stay blocked.
    Internet,
    /// Only these CIDRs (v4 or v6), never inside the blocked ranges.
    Allow { cidrs: Vec<String> },
}

impl Egress {
    pub fn validate(&self) -> Result<()> {
        if let Egress::Allow { cidrs } = self {
            for c in cidrs {
                parse_cidr(c)?;
            }
        }
        Ok(())
    }
}

fn parse_cidr(c: &str) -> Result<(IpAddr, u8)> {
    let (addr, len) = c.split_once('/').unwrap_or((c, ""));
    let addr: IpAddr = addr.parse().with_context(|| format!("bad CIDR address {c:?}"))?;
    let max = if addr.is_ipv4() { 32 } else { 128 };
    let len: u8 = if len.is_empty() {
        max
    } else {
        len.parse().with_context(|| format!("bad CIDR length {c:?}"))?
    };
    if len > max {
        bail!("CIDR length over {max} in {c:?}");
    }
    Ok((addr, len))
}

/// Names and addresses of one slot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Slot {
    pub n: u16,
}

impl Slot {
    pub fn netns(&self) -> String {
        format!("vmd-{}", self.n)
    }
    pub fn host_if(&self) -> String {
        format!("vmdh{}", self.n)
    }
    pub fn ns_if(&self) -> String {
        format!("vmdg{}", self.n)
    }
    fn v4(&self, host_side: bool) -> String {
        let base = u32::from(self.n) * 4 + if host_side { 1 } else { 2 };
        format!("10.201.{}.{}", base >> 8, base & 0xff)
    }
    pub fn host_ip(&self) -> String {
        self.v4(true)
    }
    pub fn ns_ip(&self) -> String {
        self.v4(false)
    }
    fn v6(&self, host_side: bool) -> String {
        format!("fd01:cafe:{:x}::{}", self.n, if host_side { 1 } else { 2 })
    }
    pub fn host_ip6(&self) -> String {
        self.v6(true)
    }
    pub fn ns_ip6(&self) -> String {
        self.v6(false)
    }
    fn chain(&self) -> String {
        format!("m{}", self.n)
    }
}

/// Kernel command line fragment that addresses the guest (the agent reads the `cmux.*` keys).
pub fn guest_boot_args(dns: &str) -> String {
    format!(
        "ip={GUEST_IP}::{GATEWAY_IP}:255.255.255.252::eth0:off cmux.ip6={GUEST_IP6}/64,{GATEWAY_IP6} cmux.dns={dns}"
    )
}

async fn run(args: &[&str]) -> Result<()> {
    let (program, rest) = args.split_first().context("an empty command")?;
    let mut c = Command::new(program);
    c.args(rest);
    let out = cmd::output(c, None).await.with_context(|| format!("spawn {program}"))?;
    if !out.status.success() {
        bail!("`{}` failed: {}", args.join(" "), String::from_utf8_lossy(&out.stderr).trim());
    }
    Ok(())
}

async fn nft(script: &str, netns: Option<&str>) -> Result<()> {
    let mut c = match netns {
        Some(ns) => {
            let mut c = Command::new("ip");
            c.args(["netns", "exec", ns, "nft", "-f", "-"]);
            c
        }
        None => {
            let mut c = Command::new("nft");
            c.args(["-f", "-"]);
            c
        }
    };
    c.stdout(cmux_process::Stdio::null());
    let out = cmd::output(c, Some(script.as_bytes().to_vec())).await.context("spawn nft")?;
    if !out.status.success() {
        bail!("nft failed: {}\n{script}", String::from_utf8_lossy(&out.stderr).trim());
    }
    Ok(())
}

/// (Re)create the host table and turn on forwarding. Drops every slot chain; call
/// [`apply_egress`] again for slots that survive a daemon restart.
pub async fn init_host(ipv6: bool) -> Result<()> {
    run(&["sysctl", "-qw", "net.ipv4.ip_forward=1"]).await?;
    if ipv6 {
        // Forwarding turns off router-advertisement intake unless accept_ra is 2.
        run(&[
            "sysctl",
            "-qw",
            "net.ipv6.conf.all.accept_ra=2",
            "net.ipv6.conf.default.accept_ra=2",
        ])
        .await?;
        run(&["sysctl", "-qw", "net.ipv6.conf.all.forwarding=1"]).await?;
    }
    nft(&host_table(), None).await?;
    open_foreign_forward(ipv6).await;
    Ok(())
}

/// A drop in any table is final, so a co-resident firewall whose FORWARD policy is DROP
/// (Docker, ufw, firewalld) silently cuts every guest off even when our egress chain accepts.
/// Accept slot traffic in iptables' FORWARD too; our own `forward` chain still applies each
/// slot's egress verdict, so this widens nothing. Hosts without iptables are skipped.
async fn open_foreign_forward(ipv6: bool) {
    let tools: &[&str] = if ipv6 { &["iptables", "ip6tables"] } else { &["iptables"] };
    for tool in tools {
        for rule in [
            &["-i", "vmdh+", "-j", "ACCEPT"][..],
            &["-o", "vmdh+", "-m", "conntrack", "--ctstate", "ESTABLISHED,RELATED", "-j", "ACCEPT"]
                [..],
        ] {
            let check: Vec<&str> = [*tool, "-w", "-C", "FORWARD"]
                .iter()
                .copied()
                .chain(rule.iter().copied())
                .collect();
            if run(&check).await.is_ok() {
                continue;
            }
            let insert: Vec<&str> = [*tool, "-w", "-I", "FORWARD", "1"]
                .iter()
                .copied()
                .chain(rule.iter().copied())
                .collect();
            if let Err(e) = run(&insert).await {
                eprintln!("cmux-vmd: {tool} FORWARD accept for slots not added: {e:#}");
            }
        }
    }
}

fn host_table() -> String {
    format!(
        r#"add table inet {TABLE}
delete table inet {TABLE}
table inet {TABLE} {{
  map egress {{ type ifname : verdict; }}
  map edge_in {{ type ifname : verdict; }}
  chain forward {{
    type filter hook forward priority 0; policy accept;
    ct state established,related accept
    iifname "vmdh*" iifname vmap @egress
    iifname "vmdh*" drop
    oifname "vmdh*" drop
  }}
  chain input {{
    type filter hook input priority 0; policy accept;
    iifname "vmdh*" ct state established,related accept
    iifname "vmdh*" iifname vmap @edge_in
    iifname "vmdh*" drop
  }}
  chain postrouting {{
    type nat hook postrouting priority 100; policy accept;
    ip saddr 10.201.0.0/16 oifname != "vmdh*" masquerade
    ip6 saddr fd01:cafe::/32 oifname != "vmdh*" masquerade
  }}
}}
"#
    )
}

const BLOCKED_V4: &str = "0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, \
                          172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 240.0.0.0/4";
/// Besides the private v6 ranges: the prefixes that embed a v4 address (IPv4-compatible `::/96`,
/// NAT64 `64:ff9b::/96` and `64:ff9b:1::/48`, Teredo `2001::/32`, 6to4 `2002::/16`), so a guest
/// cannot reach a blocked v4 range such as metadata (169.254.169.254) through a translator or relay.
const BLOCKED_V6: &str = "::/96, ::ffff:0:0/96, 64:ff9b::/96, 64:ff9b:1::/48, 2001::/32, 2002::/16, \
                          fc00::/7, fe80::/10, ff00::/8";

/// The drops every policy that reaches anything starts with.
fn blocked() -> String {
    format!("ip daddr {{ {BLOCKED_V4} }} drop\n    ip6 daddr {{ {BLOCKED_V6} }} drop\n    ")
}

/// `slot`'s whole chain: a source other than its namespace drops, then `egress`'s rules.
fn slot_rules(slot: &Slot, egress: &Egress) -> Result<String> {
    Ok(format!(
        "ip saddr != {} drop\n    ip6 saddr != {} drop\n    {}",
        slot.ns_ip(),
        slot.ns_ip6(),
        egress_rules(egress)?
    ))
}

fn egress_rules(egress: &Egress) -> Result<String> {
    Ok(match egress {
        Egress::None => "drop".to_owned(),
        Egress::Internet => blocked() + "accept",
        Egress::Allow { cidrs } => {
            let mut v4 = Vec::new();
            let mut v6 = Vec::new();
            for c in cidrs {
                let (addr, len) = parse_cidr(c)?;
                if addr.is_ipv4() { &mut v4 } else { &mut v6 }.push(format!("{addr}/{len}"));
            }
            // An allow entry inside a blocked range (metadata, the host, the tailnet, another
            // slot) still drops.
            let mut rules = blocked();
            if !v4.is_empty() {
                rules += &format!("ip daddr {{ {} }} accept\n    ", v4.join(", "));
            }
            if !v6.is_empty() {
                rules += &format!("ip6 daddr {{ {} }} accept\n    ", v6.join(", "));
            }
            rules + "drop"
        }
    })
}

/// Let guests open TCP connections to the host on `port` (the credential proxy), from their own
/// veth only: the input chain otherwise drops every new connection a guest makes to the host.
pub async fn allow_guest_port(port: u16) -> Result<()> {
    nft(&guest_port_rule(port), None).await
}

fn guest_port_rule(port: u16) -> String {
    format!(
        "insert rule inet {TABLE} input iifname \"vmdh*\" tcp dport {port} ct state new accept\n"
    )
}

/// Point `slot`'s veth at a chain holding `egress`'s rules (replacing any earlier policy).
pub async fn apply_egress(slot: &Slot, egress: &Egress) -> Result<()> {
    let (chain, ifname) = (slot.chain(), slot.host_if());
    let rules = slot_rules(slot, egress)?;
    nft(
        &format!(
            "add chain inet {TABLE} {chain}\nflush chain inet {TABLE} {chain}\n\
             add rule inet {TABLE} {chain} {rules}\n\
             add element inet {TABLE} egress {{ \"{ifname}\" : jump {chain} }}\n"
        )
        .replace("\n    ", &format!("\nadd rule inet {TABLE} {chain} ")),
        None,
    )
    .await
}

/// The host input rule that lets `slot`'s namespace reach its own edge listener, and nothing
/// else on the host: from the slot's namespace address, on the slot's veth, to the slot's
/// host-side address on the edge port.
fn edge_input_rule(slot: &Slot) -> String {
    format!(
        "ip saddr {} ip daddr {} tcp dport {} accept",
        slot.ns_ip(),
        slot.host_ip(),
        crate::edge::EDGE_PORT
    )
}

/// The namespace's table sending the guest's TCP to its gateway's port 443 (and nothing else) to
/// the slot's edge listener on the host.
fn edge_ns_table(slot: &Slot) -> String {
    format!(
        "add table inet vmdedge\ndelete table inet vmdedge\ntable inet vmdedge {{\n  chain pre {{\n    \
         type nat hook prerouting priority -100; policy accept;\n    \
         iifname \"tap0\" ip saddr {GUEST_IP} ip daddr {GATEWAY_IP} tcp dport {} dnat ip to {}:{}\n  }}\n}}\n",
        crate::edge::GUEST_PORT,
        slot.host_ip(),
        crate::edge::EDGE_PORT
    )
}

/// Open `slot`'s path to its edge listener: the namespace's DNAT and the host's input allowance.
/// Egress is untouched (the proxy is on the host, not past it). Idempotent.
pub async fn apply_edge(slot: &Slot) -> Result<()> {
    nft(&edge_ns_table(slot), Some(&slot.netns())).await?;
    let (chain, ifname) = (format!("e{}", slot.n), slot.host_if());
    nft(
        &format!(
            "add chain inet {TABLE} {chain}\nflush chain inet {TABLE} {chain}\n\
             add rule inet {TABLE} {chain} {}\n\
             add element inet {TABLE} edge_in {{ \"{ifname}\" : jump {chain} }}\n",
            edge_input_rule(slot)
        ),
        None,
    )
    .await?;
    open_foreign_input().await;
    Ok(())
}

/// Close `slot`'s edge path on the host (its namespace's table goes with the namespace).
pub async fn clear_edge(slot: &Slot) {
    let _ =
        nft(&format!("delete element inet {TABLE} edge_in {{ \"{}\" }}\n", slot.host_if()), None)
            .await;
    let _ = nft(&format!("delete chain inet {TABLE} e{}\n", slot.n), None).await;
}

/// As [`open_foreign_forward`], for iptables' INPUT: a co-resident firewall whose INPUT policy
/// is DROP would cut every guest off its edge listener. Only the edge port from slot veths; our
/// own input chain still admits each slot to its own address only.
async fn open_foreign_input() {
    let port = crate::edge::EDGE_PORT.to_string();
    let rule = ["-i", "vmdh+", "-p", "tcp", "--dport", port.as_str(), "-j", "ACCEPT"];
    let check: Vec<&str> = ["iptables", "-w", "-C", "INPUT"].into_iter().chain(rule).collect();
    if run(&check).await.is_ok() {
        return;
    }
    let insert: Vec<&str> =
        ["iptables", "-w", "-I", "INPUT", "1"].into_iter().chain(rule).collect();
    if let Err(e) = run(&insert).await {
        eprintln!("cmux-vmd: iptables INPUT accept for the edge port not added: {e:#}");
    }
}

/// Run `script` (one `ip` command per line) in a single `ip -batch` process, inside `netns`
/// when given: two processes build a slot instead of one per command. `force` runs every line
/// past a failing one (cleanup of what may not exist).
async fn ip_batch(script: &str, netns: Option<&str>, force: bool) -> Result<()> {
    let mut c = Command::new("ip");
    if let Some(ns) = netns {
        c.args(["-n", ns]);
    }
    if force {
        c.arg("-force");
    }
    c.args(["-batch", "-"]).stdout(cmux_process::Stdio::null());
    let out = cmd::output(c, Some(script.as_bytes().to_vec())).await.context("spawn ip -batch")?;
    if !out.status.success() {
        bail!("ip -batch failed: {}\n{script}", String::from_utf8_lossy(&out.stderr).trim());
    }
    Ok(())
}

/// Build `slot`'s namespace, veth pair, tap0 and NAT, then its egress policy.
pub async fn setup(slot: &Slot, egress: &Egress) -> Result<()> {
    let (ns, hif, nif) = (slot.netns(), slot.host_if(), slot.ns_if());
    let (hip, nip, hip6, nip6) = (slot.host_ip(), slot.ns_ip(), slot.host_ip6(), slot.ns_ip6());
    // A slot left behind by a crash is ours: clear it first.
    let _ = ip_batch(&format!("netns del {ns}\nlink del {hif}\n"), None, true).await;
    let host_side = format!(
        "netns add {ns}\n\
         link add {hif} type veth peer name {nif}\n\
         link set {nif} netns {ns}\n\
         addr add {hip}/30 dev {hif}\n\
         addr add {hip6}/64 dev {hif} nodad\n\
         link set {hif} up\n"
    );
    let ns_side = format!(
        "link set lo up\n\
         addr add {nip}/30 dev {nif}\n\
         addr add {nip6}/64 dev {nif} nodad\n\
         link set {nif} up\n\
         route add default via {hip}\n\
         route add default via {hip6}\n\
         tuntap add dev tap0 mode tap\n\
         addr add {GATEWAY_IP}/30 dev tap0\n\
         addr add {GATEWAY_IP6}/64 dev tap0 nodad\n\
         link set tap0 up\n"
    );
    // tap0 forwards only the guest's own addresses; a spoofed source would skip the source NAT
    // below and leave the host carrying it.
    let ns_nat = format!(
        "table inet vmdns {{\n  chain fwd {{\n    type filter hook forward priority 0; policy accept;\n    \
         iifname \"tap0\" ip saddr != {GUEST_IP} drop\n    \
         iifname \"tap0\" ip6 saddr != {GUEST_IP6} drop\n  }}\n  chain post {{\n    type nat hook postrouting priority 100; policy accept;\n    \
         oifname \"{nif}\" ip saddr {GUEST_IP} snat ip to {nip}\n    \
         oifname \"{nif}\" ip6 saddr {GUEST_IP6} snat ip6 to {nip6}\n  }}\n}}\n"
    );
    let result = async {
        ip_batch(&host_side, None, false).await?;
        ip_batch(&ns_side, Some(&ns), false).await?;
        // Forwarding inside the namespace, then its NAT, in the one process `ip netns exec` costs.
        let mut c = Command::new("ip");
        c.args(["netns", "exec", &ns, "sh", "-c"])
            .arg("sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1 && nft -f -")
            .stdout(cmux_process::Stdio::null());
        let out = cmd::output(c, Some(ns_nat.into_bytes())).await.context("spawn ns setup")?;
        if !out.status.success() {
            bail!(
                "namespace forwarding/NAT failed: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            );
        }
        apply_egress(slot, egress).await
    }
    .await;
    if let Err(e) = result {
        let _ = teardown(slot).await;
        return Err(e);
    }
    Ok(())
}

/// Remove `slot`'s namespace (which takes the veth pair and tap with it) and its policy.
pub async fn teardown(slot: &Slot) -> Result<()> {
    let (chain, ifname) = (slot.chain(), slot.host_if());
    // Two scripts: nft rolls a whole script back on its first error.
    let _ = nft(&format!("delete element inet {TABLE} egress {{ \"{ifname}\" }}\n"), None).await;
    let _ = nft(&format!("delete chain inet {TABLE} {chain}\n"), None).await;
    clear_edge(slot).await;
    let _ = ip_batch(&format!("netns del {}\nlink del {ifname}\n", slot.netns()), None, true).await;
    Ok(())
}

#[cfg(test)]
mod tests {
    #[test]
    fn guest_port_rule_opens_one_port_from_guest_veths_only() {
        let r = guest_port_rule(7071);
        assert_eq!(
            r,
            "insert rule inet cmux_vmd input iifname \"vmdh*\" tcp dport 7071 ct state new accept\n"
        );
    }

    use super::*;

    #[test]
    fn slot_addresses_are_unique_per_slot() {
        let s = Slot { n: 0 };
        assert_eq!((s.host_ip(), s.ns_ip()), ("10.201.0.1".into(), "10.201.0.2".into()));
        let s = Slot { n: 64 };
        assert_eq!((s.host_ip(), s.ns_ip()), ("10.201.1.1".into(), "10.201.1.2".into()));
        let s = Slot { n: MAX_SLOT };
        assert_eq!(s.ns_ip(), "10.201.255.254");
        assert_eq!(s.host_ip6(), "fd01:cafe:3fff::1");
        assert!(s.host_if().len() <= 15);
    }

    #[test]
    fn allow_rules_split_families_and_refuse_injection() {
        let rules = egress_rules(&Egress::Allow {
            cidrs: vec!["1.2.3.0/24".into(), "2001:db8::/32".into()],
        })
        .unwrap();
        assert!(rules.contains("ip daddr { 1.2.3.0/24 } accept"), "{rules}");
        assert!(rules.contains("ip6 daddr { 2001:db8::/32 } accept"), "{rules}");
        assert!(rules.ends_with("drop"));
        assert!(Egress::Allow { cidrs: vec!["1.2.3.4; flush ruleset".into()] }.validate().is_err());
        assert!(Egress::Allow { cidrs: vec!["1.2.3.4/33".into()] }.validate().is_err());
    }

    #[test]
    fn internet_blocks_v6_ranges_that_reach_private_v4() {
        let rules = egress_rules(&Egress::Internet).unwrap();
        let v6 = rules.lines().find(|l| l.contains("ip6 daddr")).unwrap_or_default();
        // Loopback and unspecified (in ::/96), mapped, NAT64, Teredo, 6to4, ULA, link-local, multicast.
        for prefix in [
            "::/96",
            "::ffff:0:0/96",
            "64:ff9b::/96",
            "64:ff9b:1::/48",
            "2001::/32",
            "2002::/16",
            "fc00::/7",
            "fe80::/10",
            "ff00::/8",
        ] {
            assert!(v6.contains(prefix), "{prefix} missing from {v6}");
        }
        assert!(v6.trim_end().ends_with("drop"), "{v6}");
        assert!(rules.ends_with("accept"), "{rules}");
    }

    #[test]
    fn edge_path_is_the_slots_own() {
        let s = Slot { n: 64 };
        assert_eq!(
            edge_input_rule(&s),
            format!(
                "ip saddr 10.201.1.2 ip daddr 10.201.1.1 tcp dport {} accept",
                crate::edge::EDGE_PORT
            )
        );
        let ns = edge_ns_table(&s);
        assert!(ns.contains("iifname \"tap0\" ip saddr 172.16.0.2 ip daddr 172.16.0.1 tcp dport 443 dnat ip to 10.201.1.1:15443"), "{ns}");
        // The host table admits slot traffic to the host only through the edge map, then drops.
        let host = host_table();
        let edge = host.find("vmap @edge_in").unwrap();
        let drop = host[edge..].find("iifname \"vmdh*\" drop").unwrap();
        assert!(drop > 0);
    }

    #[test]
    fn allow_lists_never_reach_blocked_ranges() {
        let rules = egress_rules(&Egress::Allow {
            cidrs: vec!["169.254.169.254/32".into(), "fd00::/8".into()],
        })
        .unwrap();
        let block4 = rules.find("ip daddr { 0.0.0.0/8").expect("v4 block first");
        let block6 = rules.find("ip6 daddr { ::/96").expect("v6 block first");
        let allow4 = rules.find("ip daddr { 169.254.169.254/32 } accept").unwrap();
        let allow6 = rules.find("ip6 daddr { fd00::/8 } accept").unwrap();
        assert!(block4 < allow4 && block6 < allow6, "{rules}");
        assert!(rules.contains("169.254.0.0/16") && rules.contains("fc00::/7"), "{rules}");
    }

    #[test]
    fn a_slot_chain_drops_every_source_but_its_namespace() {
        let slot = Slot { n: 5 };
        for egress in
            [Egress::None, Egress::Internet, Egress::Allow { cidrs: vec!["1.2.3.4".into()] }]
        {
            let rules = slot_rules(&slot, &egress).unwrap();
            let mut lines = rules.lines().map(str::trim);
            assert_eq!(lines.next(), Some("ip saddr != 10.201.0.22 drop"), "{rules}");
            assert_eq!(lines.next(), Some("ip6 saddr != fd01:cafe:5::2 drop"), "{rules}");
        }
    }

    #[test]
    fn default_egress_is_none() {
        assert_eq!(Egress::default(), Egress::None);
        assert_eq!(egress_rules(&Egress::None).unwrap(), "drop");
    }
}
