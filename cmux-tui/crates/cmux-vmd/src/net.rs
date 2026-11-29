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
//! Before that verdict, and before established traffic is let through, a second map (`limits`)
//! sends each slot's veth to its abuse-limit chain ([`Limits`]): outbound mail ports are blocked,
//! new connections and packets are rate-capped, an hourly egress byte ceiling can apply, and
//! named counters record mail and mining-pool connection attempts for the host's abuse report.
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

/// Outbound mail submission and relay ports.
pub const SMTP_PORTS: &str = "25, 465, 587";
/// Ports public mining pools commonly serve stratum on. Only counted, never dropped here: the
/// abuse report reads the counter beside the machine's CPU.
pub const POOL_PORTS: &str =
    "3333, 3334, 4444, 5555, 6666, 7777, 8888, 9999, 14433, 14444, 45560, 45700";

/// Per-VM abuse limits, the same for every slot on a host. Zero turns a cap off.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Limits {
    /// Drop new outbound connections to the mail ports ([`SMTP_PORTS`]).
    pub block_smtp: bool,
    /// New outbound connections per second (burst the same); 0 is off.
    pub new_conns_per_sec: u32,
    /// Outbound packets per second (burst the same); 0 is off.
    pub pps: u32,
    /// Outbound bytes per VM per hour, in GB; past it the VM's egress drops until the hourly
    /// reset. 0 is off (the default, matching `CLOUD_EGRESS_LIMIT_GB_HOUR` being unset).
    pub egress_gb_hour: u32,
}

impl Default for Limits {
    fn default() -> Self {
        Self { block_smtp: true, new_conns_per_sec: 0, pps: 0, egress_gb_hour: 0 }
    }
}

static LIMITS: std::sync::RwLock<Option<Limits>> = std::sync::RwLock::new(None);

fn limits() -> Limits {
    LIMITS.read().ok().and_then(|l| l.clone()).unwrap_or_default()
}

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
pub async fn init_host(ipv6: bool, limits: &Limits) -> Result<()> {
    if let Ok(mut l) = LIMITS.write() {
        *l = Some(limits.clone());
    }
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
  map limits {{ type ifname : verdict; }}
  chain forward {{
    type filter hook forward priority 0; policy accept;
    iifname "vmdh*" iifname vmap @limits
    ct state established,related accept
    iifname "vmdh*" iifname vmap @egress
    iifname "vmdh*" drop
    oifname "vmdh*" drop
  }}
  chain input {{
    type filter hook input priority 0; policy accept;
    iifname "vmdh*" ct state established,related accept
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

/// The nft script that (re)builds `slot`'s abuse-limit chain `l<slot>`, its counters
/// (`smtp<slot>`, `pool<slot>`) and quota (`q<slot>`), and points the `limits` map at it.
/// Rebuilding resets the counters and the quota. The chain ends without a verdict, so the
/// forward chain carries on to the established accept and the slot's egress verdict.
fn limits_script(slot: &Slot, l: &Limits) -> String {
    let n = slot.n;
    let (chain, ifname) = (format!("l{n}"), slot.host_if());
    let mut s = format!(
        "add chain inet {TABLE} {chain}\nflush chain inet {TABLE} {chain}\n\
         add counter inet {TABLE} smtp{n}\ndelete counter inet {TABLE} smtp{n}\n\
         add counter inet {TABLE} smtp{n}\n\
         add counter inet {TABLE} pool{n}\ndelete counter inet {TABLE} pool{n}\n\
         add counter inet {TABLE} pool{n}\n\
         add quota inet {TABLE} q{n} {{ over 1 bytes }}\ndelete quota inet {TABLE} q{n}\n"
    );
    let rule = |r: &str| format!("add rule inet {TABLE} {chain} {r}\n");
    if l.pps > 0 {
        s += &rule(&format!("limit rate over {0}/second burst {0} packets drop", l.pps));
    }
    if l.egress_gb_hour > 0 {
        // nft has no unit past mbytes (MiB); the limit is decimal GB, as the cloud's meter counts.
        let bytes = u64::from(l.egress_gb_hour) * 1_000_000_000;
        s += &format!("add quota inet {TABLE} q{n} {{ over {bytes} bytes }}\n");
        s += &rule(&format!("quota name \"q{n}\" drop"));
    }
    s += &rule(&format!("tcp dport {{ {POOL_PORTS} }} ct state new counter name \"pool{n}\""));
    s += &rule(&format!("tcp dport {{ {SMTP_PORTS} }} ct state new counter name \"smtp{n}\""));
    if l.block_smtp {
        s += &rule(&format!("tcp dport {{ {SMTP_PORTS} }} drop"));
    }
    if l.new_conns_per_sec > 0 {
        s += &rule(&format!(
            "ct state new limit rate over {0}/second burst {0} packets drop",
            l.new_conns_per_sec
        ));
    }
    s + &format!("add element inet {TABLE} limits {{ \"{ifname}\" : jump {chain} }}\n")
}

/// Start the hour over for every slot's egress quota.
pub async fn reset_quotas() -> Result<()> {
    nft(&format!("reset quotas table inet {TABLE}\n"), None).await
}

/// Reset every slot's egress quota once an hour, for as long as the host runs.
pub async fn reset_quotas_hourly() {
    let mut tick = tokio::time::interval(std::time::Duration::from_secs(3600));
    tick.tick().await;
    loop {
        tick.tick().await;
        if let Err(e) = reset_quotas().await {
            eprintln!("cmux-vmd: hourly egress quota reset failed: {e:#}");
        }
    }
}

/// Connection attempts a slot's guest made since its limits were last applied.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AbuseCounters {
    /// New connections to the mail ports (dropped or not).
    pub smtp: u64,
    /// New connections to common mining-pool ports.
    pub pool: u64,
}

/// Read every slot's abuse counters from the host table.
pub async fn read_counters() -> Result<std::collections::BTreeMap<u16, AbuseCounters>> {
    let mut c = Command::new("nft");
    c.args(["-j", "list", "counters", "table", "inet", TABLE]);
    let out = cmd::output(c, None).await.context("spawn nft")?;
    if !out.status.success() {
        bail!("nft list counters failed: {}", String::from_utf8_lossy(&out.stderr).trim());
    }
    parse_counters(&out.stdout)
}

fn parse_counters(json: &[u8]) -> Result<std::collections::BTreeMap<u16, AbuseCounters>> {
    let v: serde_json::Value = serde_json::from_slice(json).context("nft -j output")?;
    let mut by_slot = std::collections::BTreeMap::<u16, AbuseCounters>::new();
    for item in v.get("nftables").and_then(|a| a.as_array()).into_iter().flatten() {
        let Some(c) = item.get("counter") else { continue };
        let name = c.get("name").and_then(|n| n.as_str()).unwrap_or_default();
        let packets = c.get("packets").and_then(|p| p.as_u64()).unwrap_or(0);
        let (field, rest) = if let Some(rest) = name.strip_prefix("smtp") {
            (0, rest)
        } else if let Some(rest) = name.strip_prefix("pool") {
            (1, rest)
        } else {
            continue;
        };
        let Ok(n) = rest.parse::<u16>() else { continue };
        let e = by_slot.entry(n).or_default();
        if field == 0 { e.smtp = packets } else { e.pool = packets }
    }
    Ok(by_slot)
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

/// Point `slot`'s veth at a chain holding `egress`'s rules (replacing any earlier policy), and
/// (re)build its abuse limits from the host's [`Limits`].
pub async fn apply_egress(slot: &Slot, egress: &Egress) -> Result<()> {
    let (chain, ifname) = (slot.chain(), slot.host_if());
    let rules = slot_rules(slot, egress)?;
    let script = format!(
        "add chain inet {TABLE} {chain}\nflush chain inet {TABLE} {chain}\n\
         add rule inet {TABLE} {chain} {rules}\n\
         add element inet {TABLE} egress {{ \"{ifname}\" : jump {chain} }}\n"
    )
    .replace("\n    ", &format!("\nadd rule inet {TABLE} {chain} "));
    nft(&(limits_script(slot, &limits()) + &script), None).await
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
    let n = slot.n;
    let _ = nft(&format!("delete element inet {TABLE} limits {{ \"{ifname}\" }}\n"), None).await;
    let _ = nft(&format!("delete chain inet {TABLE} l{n}\n"), None).await;
    for obj in [
        format!("counter inet {TABLE} smtp{n}"),
        format!("counter inet {TABLE} pool{n}"),
        format!("quota inet {TABLE} q{n}"),
    ] {
        let _ = nft(&format!("delete {obj}\n"), None).await;
    }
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
    fn default_limits_block_smtp_and_leave_caps_off() {
        let l = Limits::default();
        assert!(l.block_smtp);
        assert_eq!((l.new_conns_per_sec, l.pps, l.egress_gb_hour), (0, 0, 0));
        let s = limits_script(&Slot { n: 7 }, &l);
        assert!(s.contains("add rule inet cmux_vmd l7 tcp dport { 25, 465, 587 } drop"), "{s}");
        assert!(s.contains("counter name \"smtp7\""), "{s}");
        assert!(s.contains("counter name \"pool7\""), "{s}");
        assert!(!s.contains("limit rate"), "{s}");
        assert!(!s.contains("quota name"), "{s}");
        assert!(s.ends_with("add element inet cmux_vmd limits { \"vmdh7\" : jump l7 }\n"), "{s}");
        // Every rule line targets the slot's own chain.
        for line in s.lines().filter(|l| l.starts_with("add rule")) {
            assert!(line.starts_with("add rule inet cmux_vmd l7 "), "{line}");
        }
    }

    #[test]
    fn limits_caps_render_in_order() {
        let l = Limits { block_smtp: false, new_conns_per_sec: 50, pps: 20000, egress_gb_hour: 10 };
        let s = limits_script(&Slot { n: 3 }, &l);
        assert!(!s.contains("587 } drop"), "{s}");
        // SMTP attempts still count when not blocked, for the abuse report.
        assert!(s.contains("counter name \"smtp3\""), "{s}");
        let pps = s.find("limit rate over 20000/second burst 20000 packets drop").expect("pps");
        let quota = s.find("quota name \"q3\" drop").expect("quota");
        let conns =
            s.find("ct state new limit rate over 50/second burst 50 packets drop").expect("conns");
        assert!(pps < quota && quota < conns, "{s}");
        assert!(s.contains("add quota inet cmux_vmd q3 { over 10000000000 bytes }"), "{s}");
    }

    #[test]
    fn limits_map_runs_before_established_accept() {
        let t = host_table();
        let lim = t.find("vmap @limits").unwrap();
        let est = t.find("ct state established,related accept").unwrap();
        assert!(lim < est, "{t}");
    }

    #[test]
    fn counters_parse_by_slot() {
        let json = br#"{"nftables":[{"metainfo":{}},
          {"counter":{"family":"inet","name":"smtp4","table":"cmux_vmd","packets":12,"bytes":720}},
          {"counter":{"family":"inet","name":"pool4","table":"cmux_vmd","packets":3,"bytes":180}},
          {"counter":{"family":"inet","name":"pool9","table":"cmux_vmd","packets":1,"bytes":60}},
          {"counter":{"family":"inet","name":"other","table":"cmux_vmd","packets":5,"bytes":1}}]}"#;
        let m = parse_counters(json).unwrap();
        assert_eq!(m[&4], AbuseCounters { smtp: 12, pool: 3 });
        assert_eq!(m[&9], AbuseCounters { smtp: 0, pool: 1 });
        assert_eq!(m.len(), 2);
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
