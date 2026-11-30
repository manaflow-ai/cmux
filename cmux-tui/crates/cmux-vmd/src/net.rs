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
//! Abuse limits ([`Limits`], all off by default) ride in the same table: a slot whose egress
//! reaches anything gets an SMTP (tcp/25) drop and a new-connection rate limit in its egress chain,
//! and a bandwidth cap in its own `b<slot>` chain, which `forward` jumps to before it accepts
//! established traffic (a cap on new packets alone would cap nothing). Each limit counts what it
//! drops in a named counter (`abuse_<kind>_m<slot>`) that [`abuse_counters`] reads. A quarantined
//! slot's veth sits in the `quarantined` set, dropped before anything else, established flows too.
//! With an egress pool each slot leaves through `pool[slot % len]` instead of the host's address.
//!
//! A guest sends only from its own address: the namespace drops anything else tap0 hands it
//! (before its source NAT, which rewrites only the guest's address), and each slot chain drops
//! a source other than the namespace's veth address, for namespaces built before that rule.
//! The blocked ranges (`BLOCKED_V4`, `BLOCKED_V6`) apply ahead of an allow list too, so no
//! policy reaches metadata, the host, the tailnet or another slot.

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr};
use std::sync::RwLock;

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

/// Which daemon's network objects these are, so two daemons can share a host (a bench beside a
/// live daemon). The default names every object exactly as before: table `cmux_vmd`, namespaces
/// `vmd-<n>`, veths `vmdh<n>`/`vmdg<n>`, 10.201.0.0/16 and fd01:cafe::/32. A named instance
/// `TAG` uses table `cmux_vmd_TAG`, namespaces `vmd-TAG-<n>`, veths `vhTAG-<n>`/`vgTAG-<n>`
/// (never matching the default's `vmdh*`, and no other tag's, since the tag ends at `-`),
/// 10.OCTET.0.0/16 and fd01:c0OO::/32 (OO the octet in hex, never `cafe`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Instance {
    tag: Option<String>,
    v4_octet: u8,
}

/// Longest tag: `vh` + tag + `-` + a 5-digit slot fits IFNAMSIZ (15 usable bytes).
pub const MAX_TAG_LEN: usize = 7;
const DEFAULT_OCTET: u8 = 201;

static DEFAULT_INSTANCE: Instance = Instance { tag: None, v4_octet: DEFAULT_OCTET };
static INSTANCE: std::sync::OnceLock<Instance> = std::sync::OnceLock::new();

impl Default for Instance {
    fn default() -> Self {
        DEFAULT_INSTANCE.clone()
    }
}

impl Instance {
    /// A named instance on 10.`v4_octet`.0.0/16: the tag is 1 to [`MAX_TAG_LEN`] of `[a-z0-9]`,
    /// and the octet is not the default's 201.
    pub fn named(tag: &str, v4_octet: u8) -> Result<Self> {
        if tag.is_empty()
            || tag.len() > MAX_TAG_LEN
            || !tag.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
        {
            bail!("--net-instance must be 1 to {MAX_TAG_LEN} of [a-z0-9], got {tag:?}");
        }
        if v4_octet == DEFAULT_OCTET {
            bail!("a named --net-instance needs a --net-base-octet other than {DEFAULT_OCTET}");
        }
        Ok(Instance { tag: Some(tag.to_owned()), v4_octet })
    }
    pub fn table(&self) -> String {
        match &self.tag {
            None => "cmux_vmd".to_owned(),
            Some(t) => format!("cmux_vmd_{t}"),
        }
    }
    fn netns(&self, n: u16) -> String {
        match &self.tag {
            None => format!("vmd-{n}"),
            Some(t) => format!("vmd-{t}-{n}"),
        }
    }
    fn host_prefix(&self) -> String {
        match &self.tag {
            None => "vmdh".to_owned(),
            Some(t) => format!("vh{t}-"),
        }
    }
    fn ns_prefix(&self) -> String {
        match &self.tag {
            None => "vmdg".to_owned(),
            Some(t) => format!("vg{t}-"),
        }
    }
    /// Every host-side veth of this instance, as an nft wildcard.
    fn host_glob(&self) -> String {
        format!("{}*", self.host_prefix())
    }
    /// The same, as an iptables interface wildcard.
    fn host_glob_ipt(&self) -> String {
        format!("{}+", self.host_prefix())
    }
    fn v4_net(&self) -> String {
        format!("10.{}.0.0/16", self.v4_octet)
    }
    fn v6_prefix(&self) -> String {
        match &self.tag {
            None => "fd01:cafe".to_owned(),
            Some(_) => format!("fd01:{:x}", 0xc000 + u32::from(self.v4_octet)),
        }
    }
}

/// Name this daemon's network objects; call once, before [`init_host`]. Unset is the default.
pub fn set_instance(i: Instance) -> Result<()> {
    INSTANCE.set(i).map_err(|_| anyhow::anyhow!("the network instance is already set"))
}

/// The instance [`set_instance`] named, else the default.
pub fn instance() -> &'static Instance {
    INSTANCE.get().unwrap_or(&DEFAULT_INSTANCE)
}

/// Per-machine abuse limits for every slot with egress. The default limits nothing.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Limits {
    /// Drop outbound tcp/25 (direct-to-MX mail, the spam path). Submission ports (465, 587)
    /// stay open: they need a mailbox's credentials.
    pub block_smtp: bool,
    /// New connections per second a machine may open (burst: twice that); 0 is off.
    pub new_conns_per_sec: u32,
    /// Outbound bandwidth per machine in Mbit/s (burst: one second's worth); 0 is off.
    pub egress_mbit: u32,
    /// IPv4 addresses routed to this host that guests leave through (slot `n` uses
    /// `pool[n % len]`), so untrusted traffic never carries the host's own address. Empty: the
    /// host's address (masquerade).
    pub egress_pool: Vec<Ipv4Addr>,
}

impl Limits {
    pub fn any(&self) -> bool {
        *self != Limits::default()
    }

    /// The pool address `slot` leaves through, if there is a pool.
    pub fn egress_ip(&self, slot: &Slot) -> Option<Ipv4Addr> {
        let i = usize::from(slot.n).checked_rem(self.egress_pool.len())?;
        self.egress_pool.get(i).copied()
    }
}

static LIMITS: RwLock<Limits> = RwLock::new(Limits {
    block_smtp: false,
    new_conns_per_sec: 0,
    egress_mbit: 0,
    egress_pool: Vec::new(),
});

/// The limits [`init_host`] installed.
pub fn limits() -> Limits {
    LIMITS.read().unwrap_or_else(|p| p.into_inner()).clone()
}

/// What one slot's limits dropped since its chain was (re)built.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
pub struct AbuseCounts {
    /// tcp/25 connection attempts (SYN packets) dropped.
    pub smtp_packets: u64,
    /// New connections over the rate limit, dropped.
    pub rate_packets: u64,
    /// Packets over the bandwidth cap, dropped, and their bytes.
    pub bw_packets: u64,
    pub bw_bytes: u64,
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
        instance().netns(self.n)
    }
    pub fn host_if(&self) -> String {
        format!("{}{}", instance().host_prefix(), self.n)
    }
    pub fn ns_if(&self) -> String {
        format!("{}{}", instance().ns_prefix(), self.n)
    }
    fn v4(&self, host_side: bool) -> String {
        let base = u32::from(self.n) * 4 + if host_side { 1 } else { 2 };
        format!("10.{}.{}.{}", instance().v4_octet, base >> 8, base & 0xff)
    }
    pub fn host_ip(&self) -> String {
        self.v4(true)
    }
    pub fn ns_ip(&self) -> String {
        self.v4(false)
    }
    fn v6(&self, host_side: bool) -> String {
        format!("{}:{:x}::{}", instance().v6_prefix(), self.n, if host_side { 1 } else { 2 })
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
    fn shape_chain(&self) -> String {
        format!("b{}", self.n)
    }
    fn counter(&self, kind: &str) -> String {
        format!("abuse_{kind}_m{}", self.n)
    }
}

const COUNTER_KINDS: [&str; 3] = ["smtp", "rate", "bw"];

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
    *LIMITS.write().unwrap_or_else(|p| p.into_inner()) = limits.clone();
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
    nft(&host_table(limits), None).await?;
    open_foreign_forward(ipv6).await;
    Ok(())
}

/// A drop in any table is final, so a co-resident firewall whose FORWARD policy is DROP
/// (Docker, ufw, firewalld) silently cuts every guest off even when our egress chain accepts.
/// Accept slot traffic in iptables' FORWARD too; our own `forward` chain still applies each
/// slot's egress verdict, so this widens nothing. Hosts without iptables are skipped.
async fn open_foreign_forward(ipv6: bool) {
    let glob = instance().host_glob_ipt();
    let tools: &[&str] = if ipv6 { &["iptables", "ip6tables"] } else { &["iptables"] };
    for tool in tools {
        for rule in [
            &["-i", glob.as_str(), "-j", "ACCEPT"][..],
            &[
                "-o",
                glob.as_str(),
                "-m",
                "conntrack",
                "--ctstate",
                "ESTABLISHED,RELATED",
                "-j",
                "ACCEPT",
            ][..],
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

fn host_table(limits: &Limits) -> String {
    host_table_in(limits, instance())
}

fn host_table_in(limits: &Limits, i: &Instance) -> String {
    let (table, glob, v4, v6) =
        (i.table(), i.host_glob(), i.v4_net(), format!("{}::/32", i.v6_prefix()));
    // Slots with a pool address leave through it; the masquerade below catches the rest.
    let pool = if limits.egress_pool.is_empty() {
        String::new()
    } else {
        format!("\n    ip saddr {v4} oifname != \"{glob}\" snat ip to ip saddr map @pool4")
    };
    format!(
        r#"add table inet {table}
delete table inet {table}
table inet {table} {{
  map egress {{ type ifname : verdict; }}
  map edge_in {{ type ifname : verdict; }}
  map shape {{ type ifname : verdict; }}
  set quarantined {{ type ifname; }}
  map pool4 {{ type ipv4_addr : ipv4_addr; }}
  chain forward {{
    type filter hook forward priority 0; policy accept;
    iifname @quarantined drop
    oifname @quarantined drop
    iifname "{glob}" iifname vmap @shape
    ct state established,related accept
    iifname "{glob}" iifname vmap @egress
    iifname "{glob}" drop
    oifname "{glob}" drop
  }}
  chain input {{
    type filter hook input priority 0; policy accept;
    iifname @quarantined drop
    iifname "{glob}" ct state established,related accept
    iifname "{glob}" iifname vmap @edge_in
    iifname "{glob}" drop
  }}
  chain output {{
    type filter hook output priority 0; policy accept;
    oifname @quarantined drop
  }}
  chain postrouting {{
    type nat hook postrouting priority 100; policy accept;{pool}
    ip saddr {v4} oifname != "{glob}" masquerade
    ip6 saddr {v6} oifname != "{glob}" masquerade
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

/// `slot`'s whole chain: a source other than its namespace drops, then its abuse limits and
/// `egress`'s rules.
fn slot_rules(slot: &Slot, egress: &Egress, limits: &Limits) -> Result<String> {
    Ok(format!(
        "ip saddr != {} drop\n    ip6 saddr != {} drop\n    {}",
        slot.ns_ip(),
        slot.ns_ip6(),
        egress_rules(slot, egress, limits)?
    ))
}

/// `slot`'s abuse limits (when it reaches anything), then `egress`'s allow rules.
fn egress_rules(slot: &Slot, egress: &Egress, limits: &Limits) -> Result<String> {
    let allow = match egress {
        Egress::None => return Ok("drop".to_owned()),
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
    };
    let mut rules = String::new();
    if limits.block_smtp {
        rules += &format!("tcp dport 25 counter name {} drop\n    ", slot.counter("smtp"));
    }
    if limits.new_conns_per_sec > 0 {
        let r = limits.new_conns_per_sec;
        rules += &format!(
            "ct state new limit rate over {r}/second burst {} packets counter name {} drop\n    ",
            r.saturating_mul(2),
            slot.counter("rate")
        );
    }
    Ok(rules + &allow)
}

/// `slot`'s bandwidth chain, or `None` without a cap. nft has no Mbit unit: 1 Mbit/s is 125 kB/s.
fn shape_rule(slot: &Slot, limits: &Limits) -> Option<String> {
    (limits.egress_mbit > 0).then(|| {
        let kbytes = limits.egress_mbit.saturating_mul(125);
        format!(
            "limit rate over {kbytes} kbytes/second burst {kbytes} kbytes counter name {} drop",
            slot.counter("bw")
        )
    })
}

/// Let guests open TCP connections to the host on `port` (the credential proxy), from their own
/// veth only: the input chain otherwise drops every new connection a guest makes to the host.
pub async fn allow_guest_port(port: u16) -> Result<()> {
    nft(&guest_port_rule(port), None).await?;
    open_foreign_input(port).await;
    Ok(())
}

fn guest_port_rule(port: u16) -> String {
    let (table, glob) = (instance().table(), instance().host_glob());
    // `index 1`: after the input chain's first rule, the quarantine drop, so a quarantined
    // machine cannot reach the proxy either.
    format!(
        "insert rule inet {table} input index 1 iifname \"{glob}\" tcp dport {port} ct state new accept\n"
    )
}

/// Point `slot`'s veth at a chain holding `egress`'s rules (replacing any earlier policy), with
/// the host's [`Limits`]. Its counters start again from zero.
pub async fn apply_egress(slot: &Slot, egress: &Egress) -> Result<()> {
    apply_egress_with(slot, egress, &limits()).await
}

async fn apply_egress_with(slot: &Slot, egress: &Egress, limits: &Limits) -> Result<()> {
    let table = instance().table();
    let (chain, ifname) = (slot.chain(), slot.host_if());
    let rules = slot_rules(slot, egress, limits)?;
    let mut script = String::new();
    // Rules naming a counter need it first; `add` keeps an existing one (and its count).
    for kind in COUNTER_KINDS {
        script += &format!("add counter inet {table} {}\n", slot.counter(kind));
    }
    script += &format!(
        "add chain inet {table} {chain}\nflush chain inet {table} {chain}\n\
         add rule inet {table} {chain} {rules}\n\
         add element inet {table} egress {{ \"{ifname}\" : jump {chain} }}\n"
    )
    .replace("\n    ", &format!("\nadd rule inet {table} {chain} "));
    let shape = slot.shape_chain();
    match shape_rule(slot, limits) {
        Some(rule) if *egress != Egress::None => {
            script += &format!(
                "add chain inet {table} {shape}\nflush chain inet {table} {shape}\n\
                 add rule inet {table} {shape} {rule}\n\
                 add element inet {table} shape {{ \"{ifname}\" : jump {shape} }}\n"
            );
        }
        // A slot that reaches nothing needs no cap; `add` then `delete` clears a stale one
        // without failing when there is none.
        _ => {
            script += &format!(
                "add element inet {table} shape {{ \"{ifname}\" : drop }}\n\
                 delete element inet {table} shape {{ \"{ifname}\" }}\n"
            );
        }
    }
    if let Some(ip) = limits.egress_ip(slot) {
        let src = slot.ns_ip();
        script += &format!(
            "add element inet {table} pool4 {{ {src} : {ip} }}\n\
             delete element inet {table} pool4 {{ {src} }}\n\
             add element inet {table} pool4 {{ {src} : {ip} }}\n"
        );
    }
    nft(&script, None).await?;
    // Counters restart with the chain, so a count reads "since this policy". A separate batch:
    // nft cannot reset a counter the same batch creates.
    let mut reset = String::new();
    for kind in COUNTER_KINDS {
        reset += &format!("reset counter inet {table} {}\n", slot.counter(kind));
    }
    nft(&reset, None).await
}

/// Cut `slot` off: drop every packet to or from its veth, established flows included, until
/// [`release`]. Its egress chain is left as it was so a release restores it.
pub async fn quarantine(slot: &Slot) -> Result<()> {
    let table = instance().table();
    nft(&format!("add element inet {table} quarantined {{ \"{}\" }}\n", slot.host_if()), None).await
}

/// Undo [`quarantine`]. Succeeds when `slot` was not quarantined.
pub async fn release(slot: &Slot) -> Result<()> {
    let table = instance().table();
    let ifname = slot.host_if();
    nft(
        &format!(
            "add element inet {table} quarantined {{ \"{ifname}\" }}\n\
             delete element inet {table} quarantined {{ \"{ifname}\" }}\n"
        ),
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
    let table = instance().table();
    nft(&edge_ns_table(slot), Some(&slot.netns())).await?;
    let (chain, ifname) = (format!("e{}", slot.n), slot.host_if());
    nft(
        &format!(
            "add chain inet {table} {chain}\nflush chain inet {table} {chain}\n\
             add rule inet {table} {chain} {}\n\
             add element inet {table} edge_in {{ \"{ifname}\" : jump {chain} }}\n",
            edge_input_rule(slot)
        ),
        None,
    )
    .await?;
    open_foreign_input(crate::edge::EDGE_PORT).await;
    Ok(())
}

/// Close `slot`'s edge path on the host (its namespace's table goes with the namespace).
pub async fn clear_edge(slot: &Slot) {
    let table = instance().table();
    let _ =
        nft(&format!("delete element inet {table} edge_in {{ \"{}\" }}\n", slot.host_if()), None)
            .await;
    let _ = nft(&format!("delete chain inet {table} e{}\n", slot.n), None).await;
}

/// As [`open_foreign_forward`], for iptables' INPUT: a co-resident firewall whose INPUT policy
/// is DROP (ufw, firewalld) cuts every guest off a host listener even when our own input chain
/// accepts, since a drop in any table is final. Only `port` from slot veths, v4 and v6 (guests
/// reach the credential proxy on either); our own input chain still admits each slot to its own
/// address only. Hosts without iptables or ip6tables skip that family.
async fn open_foreign_input(port: u16) {
    let port = port.to_string();
    let glob = instance().host_glob_ipt();
    let rule = ["-i", glob.as_str(), "-p", "tcp", "--dport", port.as_str(), "-j", "ACCEPT"];
    for tool in ["iptables", "ip6tables"] {
        let check: Vec<&str> = [tool, "-w", "-C", "INPUT"].into_iter().chain(rule).collect();
        if run(&check).await.is_ok() {
            continue;
        }
        let insert: Vec<&str> = [tool, "-w", "-I", "INPUT", "1"].into_iter().chain(rule).collect();
        if let Err(e) = run(&insert).await {
            eprintln!("cmux-vmd: {tool} INPUT accept for guest port {port} not added: {e:#}");
        }
    }
}

/// Every slot's abuse counters, from one `nft -j list counters`.
pub async fn abuse_counters() -> Result<HashMap<u16, AbuseCounts>> {
    let table = instance().table();
    let mut c = Command::new("nft");
    c.args(["-j", "list", "counters", "table", "inet", &table]);
    let out = cmd::output(c, None).await.context("spawn nft")?;
    if !out.status.success() {
        bail!("nft list counters failed: {}", String::from_utf8_lossy(&out.stderr).trim());
    }
    parse_counters(&out.stdout)
}

fn parse_counters(json: &[u8]) -> Result<HashMap<u16, AbuseCounts>> {
    let v: serde_json::Value = serde_json::from_slice(json).context("nft -j output")?;
    let mut by_slot: HashMap<u16, AbuseCounts> = HashMap::new();
    for item in v.get("nftables").and_then(|a| a.as_array()).into_iter().flatten() {
        let Some(c) = item.get("counter") else { continue };
        let Some(name) = c.get("name").and_then(|n| n.as_str()) else { continue };
        let Some((kind, n)) = name.strip_prefix("abuse_").and_then(|r| r.split_once("_m")) else {
            continue;
        };
        let Ok(n) = n.parse::<u16>() else { continue };
        let (packets, bytes) = (
            c.get("packets").and_then(|x| x.as_u64()).unwrap_or(0),
            c.get("bytes").and_then(|x| x.as_u64()).unwrap_or(0),
        );
        let e = by_slot.entry(n).or_default();
        match kind {
            "smtp" => e.smtp_packets = packets,
            "rate" => e.rate_packets = packets,
            "bw" => (e.bw_packets, e.bw_bytes) = (packets, bytes),
            _ => {}
        }
    }
    Ok(by_slot)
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

/// The namespace's own table: tap0 forwards only the guest's own addresses (a spoofed source
/// would skip the source NAT and leave the host carrying it), then the guest's source NAT.
/// Chain names must not be nft keywords (`fwd` is one, and fails the whole script).
fn ns_table(nif: &str, nip: &str, nip6: &str) -> String {
    format!(
        "table inet vmdns {{\n  chain forward {{\n    type filter hook forward priority 0; policy accept;\n    \
         iifname \"tap0\" ip saddr != {GUEST_IP} drop\n    \
         iifname \"tap0\" ip6 saddr != {GUEST_IP6} drop\n  }}\n  chain postrouting {{\n    type nat hook postrouting priority 100; policy accept;\n    \
         oifname \"{nif}\" ip saddr {GUEST_IP} snat ip to {nip}\n    \
         oifname \"{nif}\" ip6 saddr {GUEST_IP6} snat ip6 to {nip6}\n  }}\n}}\n"
    )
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
    let ns_nat = ns_table(&nif, &nip, &nip6);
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
    let table = instance().table();
    let (chain, ifname) = (slot.chain(), slot.host_if());
    // Two scripts: nft rolls a whole script back on its first error.
    let _ = nft(&format!("delete element inet {table} egress {{ \"{ifname}\" }}\n"), None).await;
    let _ = nft(&format!("delete element inet {table} shape {{ \"{ifname}\" }}\n"), None).await;
    let _ = release(slot).await;
    let _ = nft(&format!("delete element inet {table} pool4 {{ {} }}\n", slot.ns_ip()), None).await;
    let _ = nft(&format!("delete chain inet {table} {chain}\n"), None).await;
    clear_edge(slot).await;
    let _ = nft(&format!("delete chain inet {table} {}\n", slot.shape_chain()), None).await;
    for kind in COUNTER_KINDS {
        let _ = nft(&format!("delete counter inet {table} {}\n", slot.counter(kind)), None).await;
    }
    let _ = ip_batch(&format!("netns del {}\nlink del {ifname}\n", slot.netns()), None, true).await;
    Ok(())
}

#[cfg(test)]
mod tests {
    /// Every chain in the scripts this module feeds nft has a name a real nft parsed: a keyword
    /// (`fwd`, `dup`, `queue`, ...) as a chain name fails the whole script on a real host, which
    /// unit tests without nft never see (the real-VM drill did, #67658).
    #[test]
    fn nft_chain_names_are_ones_nft_parses() {
        const PARSED_ON_A_REAL_HOST: &[&str] =
            &["forward", "input", "output", "postrouting", "post"];
        for script in [host_table(&all_limits()), ns_table("vmdg1", "10.201.0.6", "fd01:cafe:1::2")]
        {
            for name in script.lines().filter_map(|l| l.trim().strip_prefix("chain ")) {
                let name = name.trim_end_matches(" {").trim();
                assert!(PARSED_ON_A_REAL_HOST.contains(&name), "chain {name:?} in:\n{script}");
            }
        }
    }

    #[test]
    fn guest_port_rule_opens_one_port_from_guest_veths_only() {
        let r = guest_port_rule(7071);
        assert_eq!(
            r,
            "insert rule inet cmux_vmd input index 1 iifname \"vmdh*\" tcp dport 7071 ct state new accept\n"
        );
    }

    use super::*;

    #[test]
    fn default_instance_names_are_unchanged() {
        let i = Instance::default();
        assert_eq!(i.table(), "cmux_vmd");
        assert_eq!(i.netns(7), "vmd-7");
        assert_eq!(format!("{}{}", i.host_prefix(), 7), "vmdh7");
        assert_eq!(format!("{}{}", i.ns_prefix(), 7), "vmdg7");
        assert_eq!((i.host_glob(), i.host_glob_ipt()), ("vmdh*".into(), "vmdh+".into()));
        assert_eq!(i.v4_net(), "10.201.0.0/16");
        assert_eq!(i.v6_prefix(), "fd01:cafe");
        assert_eq!(instance(), &i, "unset is the default");
    }

    #[test]
    fn named_instance_owns_its_own_names() {
        let i = Instance::named("pack", 202).unwrap();
        assert_eq!(i.table(), "cmux_vmd_pack");
        assert_eq!(i.netns(7), "vmd-pack-7");
        assert_eq!(format!("{}{}", i.host_prefix(), 7), "vhpack-7");
        assert_eq!(format!("{}{}", i.ns_prefix(), 7), "vgpack-7");
        assert_eq!(i.v4_net(), "10.202.0.0/16");
        assert_eq!(i.v6_prefix(), "fd01:c0ca");
        // The default's glob never matches a named instance's veth, nor the reverse.
        assert!(!format!("{}{}", i.host_prefix(), 7).starts_with("vmdh"));
        assert!(!"vmdh7".starts_with(&i.host_prefix()));
        let host = host_table_in(&Limits::default(), &i);
        assert!(host.contains("table inet cmux_vmd_pack {"), "{host}");
        assert!(
            !host.contains("10.201.") && !host.contains("vmdh") && !host.contains("cafe"),
            "{host}"
        );
        if let Some(r) = nft_check(&host) {
            r.unwrap();
        }
    }

    #[test]
    fn named_instance_veths_fit_ifnamsiz() {
        let i = Instance::named(&"z".repeat(MAX_TAG_LEN), 9).unwrap();
        for p in [i.host_prefix(), i.ns_prefix()] {
            let name = format!("{p}{MAX_SLOT}");
            assert!(name.len() <= 15, "{name} is {} bytes", name.len());
        }
    }

    #[test]
    fn named_instance_rejects_bad_tags_and_the_default_octet() {
        for bad in ["", "Pack", "pa-ck", "toolongtag"] {
            assert!(Instance::named(bad, 202).is_err(), "{bad:?}");
        }
        assert!(Instance::named("pack", 201).is_err());
    }

    /// `nft -c` (parse and check, no change) on `script` in a throwaway user and network
    /// namespace, so it needs no root. `None` where this machine has no `unshare` or `nft`.
    fn nft_check(script: &str) -> Option<Result<(), String>> {
        let out = Command::new("unshare")
            .args([
                "-rn",
                "sh",
                "-c",
                "command -v nft >/dev/null || exit 99; printf %s \"$1\" | nft -c -f -",
                "sh",
                script,
            ])
            .output()
            .ok()?;
        match out.status.code() {
            Some(0) => Some(Ok(())),
            Some(99) => None,
            // unshare itself refused (no user namespaces here).
            _ if out.stderr.starts_with(b"unshare:") => None,
            _ => Some(Err(String::from_utf8_lossy(&out.stderr).into_owned())),
        }
    }

    /// Every whole script cmux-vmd hands nft parses: a chain named after an nft keyword
    /// (`fwd`) once failed every machine's setup, and only a root test on real nftables saw it.
    #[test]
    fn nft_scripts_parse() {
        let slot = Slot { n: 5 };
        for (name, script) in [
            ("host table, limits off", host_table(&Limits::default())),
            ("host table, every limit", host_table(&all_limits())),
            ("namespace table", ns_table(&slot.ns_if(), &slot.ns_ip(), &slot.ns_ip6())),
        ] {
            match nft_check(&script) {
                None => return eprintln!("nft_scripts_parse: skipped, no unshare or nft here"),
                Some(Err(e)) => panic!("{name} does not parse:\n{e}\n{script}"),
                Some(Ok(())) => {}
            }
        }
    }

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
        let rules = egress_rules(
            &Slot { n: 1 },
            &Egress::Allow { cidrs: vec!["1.2.3.0/24".into(), "2001:db8::/32".into()] },
            &Limits::default(),
        )
        .unwrap();
        assert!(rules.contains("ip daddr { 1.2.3.0/24 } accept"), "{rules}");
        assert!(rules.contains("ip6 daddr { 2001:db8::/32 } accept"), "{rules}");
        assert!(rules.ends_with("drop"));
        assert!(Egress::Allow { cidrs: vec!["1.2.3.4; flush ruleset".into()] }.validate().is_err());
        assert!(Egress::Allow { cidrs: vec!["1.2.3.4/33".into()] }.validate().is_err());
    }

    #[test]
    fn internet_blocks_v6_ranges_that_reach_private_v4() {
        let rules = egress_rules(&Slot { n: 1 }, &Egress::Internet, &Limits::default()).unwrap();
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
        let host = host_table(&Limits::default());
        let edge = host.find("vmap @edge_in").unwrap();
        let drop = host[edge..].find("iifname \"vmdh*\" drop").unwrap();
        assert!(drop > 0);
    }

    #[test]
    fn allow_lists_never_reach_blocked_ranges() {
        let rules = egress_rules(
            &Slot { n: 1 },
            &Egress::Allow { cidrs: vec!["169.254.169.254/32".into(), "fd00::/8".into()] },
            &Limits::default(),
        )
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
            let rules = slot_rules(&slot, &egress, &all_limits()).unwrap();
            let mut lines = rules.lines().map(str::trim);
            assert_eq!(lines.next(), Some("ip saddr != 10.201.0.22 drop"), "{rules}");
            assert_eq!(lines.next(), Some("ip6 saddr != fd01:cafe:5::2 drop"), "{rules}");
        }
    }

    #[test]
    fn default_egress_is_none() {
        assert_eq!(Egress::default(), Egress::None);
        assert_eq!(
            egress_rules(&Slot { n: 1 }, &Egress::None, &Limits::default()).unwrap(),
            "drop"
        );
        assert!(!Limits::default().any());
    }

    fn all_limits() -> Limits {
        Limits {
            block_smtp: true,
            new_conns_per_sec: 50,
            egress_mbit: 100,
            egress_pool: vec!["198.51.100.7".parse().unwrap(), "198.51.100.8".parse().unwrap()],
        }
    }

    #[test]
    fn limits_come_before_the_allow_rules_and_count_per_slot() {
        let slot = Slot { n: 7 };
        let rules = egress_rules(&slot, &Egress::Internet, &all_limits()).unwrap();
        let lines: Vec<&str> = rules.lines().map(str::trim).collect();
        assert_eq!(lines[0], "tcp dport 25 counter name abuse_smtp_m7 drop");
        assert_eq!(
            lines[1],
            "ct state new limit rate over 50/second burst 100 packets counter name abuse_rate_m7 drop"
        );
        assert!(lines[2].starts_with("ip daddr"), "{rules}");
        // A slot that reaches nothing gets no limit rules (it drops everything anyway).
        assert_eq!(egress_rules(&slot, &Egress::None, &all_limits()).unwrap(), "drop");
        assert_eq!(
            shape_rule(&slot, &all_limits()).unwrap(),
            "limit rate over 12500 kbytes/second burst 12500 kbytes counter name abuse_bw_m7 drop"
        );
        assert!(shape_rule(&slot, &Limits::default()).is_none());
    }

    #[test]
    fn pool_addresses_spread_by_slot() {
        let l = all_limits();
        assert_eq!(l.egress_ip(&Slot { n: 0 }).unwrap().to_string(), "198.51.100.7");
        assert_eq!(l.egress_ip(&Slot { n: 3 }).unwrap().to_string(), "198.51.100.8");
        assert!(Limits::default().egress_ip(&Slot { n: 3 }).is_none());
        assert!(host_table(&l).contains("snat ip to ip saddr map @pool4"));
        assert!(!host_table(&Limits::default()).contains("snat"));
    }

    #[test]
    fn quarantine_drops_before_established_flows_pass() {
        let t = host_table(&Limits::default());
        let at = |needle: &str| t.find(needle).unwrap_or_else(|| panic!("{needle} missing:\n{t}"));
        assert!(at("iifname @quarantined drop") < at("ct state established,related accept"));
        assert!(at("iifname vmap @shape") < at("ct state established,related accept"));
        // The host's own connections into a quarantined machine (the front door) too.
        let output = &t[at("chain output")..];
        assert!(output.contains("oifname @quarantined drop"), "{t}");
    }

    #[test]
    fn counters_parse_by_slot_and_kind() {
        let json = br#"{"nftables":[{"metainfo":{"version":"1.0.9"}},
            {"counter":{"family":"inet","name":"abuse_smtp_m3","table":"cmux_vmd","packets":4,"bytes":240}},
            {"counter":{"family":"inet","name":"abuse_bw_m3","table":"cmux_vmd","packets":9,"bytes":9000}},
            {"counter":{"family":"inet","name":"abuse_rate_m12","table":"cmux_vmd","packets":2,"bytes":120}},
            {"counter":{"family":"inet","name":"other","table":"cmux_vmd","packets":1,"bytes":1}}]}"#;
        let c = parse_counters(json).unwrap();
        assert_eq!(
            c[&3],
            AbuseCounts { smtp_packets: 4, rate_packets: 0, bw_packets: 9, bw_bytes: 9000 }
        );
        assert_eq!(c[&12].rate_packets, 2);
        assert_eq!(c.len(), 2);
    }
}
