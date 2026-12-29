//! A storm: every fault a scenario wires, flipped from one seed at every tick, instead of a soak.
//!
//! Leo, 2026-11-27: "forget soaks we just slam stuff and aritificially tick stuff into oblivion"
//! (connectivity, cpu, ram, disk). A soak runs for hours and hopes the bad combinations line up.
//! A storm lines them up on purpose: each tick (a few milliseconds of real time, or any span on a
//! paused tokio clock) it may move the network ([`Proxy`]), the disk ([`DiskFault`]), the CPU
//! ([`CpuLoad`]), memory ([`RamLoad`]) and the wall clock ([`WallClock`], jumps of up to a day) to
//! a new state, then runs one step of the scenario, which checks its invariants and fails the
//! run on the first break. Thousands of fault transitions take seconds, every one in the trace,
//! and the seed replays the same sequence ([`Report::fingerprint`]).
//!
//! At the end every fault is healed, so the scenario's last check is that it recovers.
//!
//! ```ignore
//! let report = Storm::new(seed, &trace).proxy(&proxy).disk(&disk).cpu(&cpu).ram(&mut ram)
//!     .run("relay storm", 2_000, Duration::from_millis(2), |tick| step(tick)).await?;
//! ```

use std::collections::BTreeMap;
use std::time::{Duration, Instant};

use crate::clock::WallClock;
use crate::disk::{DiskFault, Full};
use crate::load::{CpuLoad, RamLoad};
use crate::proxy::{Partition, Proxy};
use crate::rng::Rng;
use crate::trace::Trace;

/// What a storm did, for the scenario's own checks and its `DURESS` line.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Report {
    pub ticks: u64,
    /// Transitions per fault kind (`net`, `disk`, `cpu`, `ram`, `clock`).
    pub flips: BTreeMap<&'static str, u64>,
    /// Real time the whole storm took.
    pub wall: Duration,
    /// The longest single scenario step: how long the scenario stalled at worst.
    pub worst_step: Duration,
    /// A hash of every choice in order: the same seed and wiring give the same value.
    pub fingerprint: u64,
}

impl Report {
    pub fn total_flips(&self) -> u64 {
        self.flips.values().sum()
    }

    /// One line a bench reads: `DURESS storm <name> ticks=.. flips=.. wall_ms=.. worst_step_ms=..`.
    pub fn duress_line(&self, name: &str) -> String {
        let cap =
            72usize.saturating_add(name.len()).saturating_add(self.flips.len().saturating_mul(16));
        let mut out = String::with_capacity(cap);
        out.push_str("DURESS storm ");
        for (i, part) in name.split(' ').enumerate() {
            if i > 0 {
                out.push('-');
            }
            out.push_str(part);
        }
        out.push_str(" ticks=");
        push_u64(&mut out, self.ticks);
        out.push_str(" flips=");
        push_u64(&mut out, self.total_flips());
        out.push(' ');
        for (i, (kind, n)) in self.flips.iter().enumerate() {
            if i > 0 {
                out.push(' ');
            }
            out.push_str(kind);
            out.push('=');
            push_u64(&mut out, *n);
        }
        out.push_str(" wall_ms=");
        push_u128(&mut out, self.wall.as_millis());
        out.push_str(" worst_step_ms=");
        push_u128(&mut out, self.worst_step.as_millis());
        out
    }
}

const KIND_NET: usize = 0;
const KIND_DISK: usize = 1;
const KIND_CPU: usize = 2;
const KIND_RAM: usize = 3;
const KIND_CLOCK: usize = 4;
const KIND_NAMES: [&str; 5] = ["net", "disk", "cpu", "ram", "clock"];

pub struct Storm<'a> {
    rng: Rng,
    trace: Trace,
    flip_percent: u64,
    proxy: Option<&'a Proxy>,
    disk: Option<&'a DiskFault>,
    cpu: Option<&'a CpuLoad>,
    ram: Option<&'a mut RamLoad>,
    clock: Option<&'a WallClock>,
    flips: [u64; 5],
    fingerprint: u64,
}

impl<'a> Storm<'a> {
    /// A storm with nothing wired; each wired fault moves at a tick with a 50% chance.
    pub fn new(seed: u64, trace: &Trace) -> Self {
        Self {
            rng: Rng::new(seed).split(0x5707),
            trace: trace.clone(),
            flip_percent: 50,
            proxy: None,
            disk: None,
            cpu: None,
            ram: None,
            clock: None,
            flips: [0; 5],
            fingerprint: 0xCBF2_9CE4_8422_2325,
        }
    }

    /// The chance in 100 that each wired fault moves at a tick (100: every fault, every tick).
    pub fn flip_percent(mut self, percent: u64) -> Self {
        self.flip_percent = percent.min(100);
        self
    }

    pub fn proxy(mut self, proxy: &'a Proxy) -> Self {
        self.proxy = Some(proxy);
        self
    }

    pub fn disk(mut self, disk: &'a DiskFault) -> Self {
        self.disk = Some(disk);
        self
    }

    pub fn cpu(mut self, cpu: &'a CpuLoad) -> Self {
        self.cpu = Some(cpu);
        self
    }

    pub fn ram(mut self, ram: &'a mut RamLoad) -> Self {
        self.ram = Some(ram);
        self
    }

    pub fn clock(mut self, clock: &'a WallClock) -> Self {
        self.clock = Some(clock);
        self
    }

    /// `ticks` ticks, `every` apart (tokio time: on a paused clock a tick costs no real time).
    /// After each tick's faults, `step(tick)` runs one step of the scenario; its first `Err`
    /// ends the storm with that error and the tick. Every fault is healed before this returns.
    pub async fn run(
        mut self,
        name: &str,
        ticks: u64,
        every: Duration,
        mut step: impl AsyncFnMut(u64) -> Result<(), String>,
    ) -> Result<Report, String> {
        self.trace.note(format_args!("storm {name}: {ticks} ticks every {} ms", every.as_millis()));
        let started = Instant::now();
        let mut worst_step = Duration::ZERO;
        let mut broke = None;
        for tick in 0..ticks {
            self.tick();
            let stepped = Instant::now();
            let result = step(tick).await;
            worst_step = worst_step.max(stepped.elapsed());
            if let Err(error) = result {
                broke = Some(format!("storm {name} broke at tick {tick}: {error}"));
                break;
            }
            tokio::time::sleep(every).await;
        }
        self.heal();
        let mut flips = BTreeMap::new();
        for (&kind, &count) in KIND_NAMES.iter().zip(self.flips.iter()) {
            if count > 0 {
                flips.insert(kind, count);
            }
        }
        let report = Report {
            ticks,
            flips,
            wall: started.elapsed(),
            worst_step,
            fingerprint: self.fingerprint,
        };
        self.trace.note(report.duress_line(name));
        match broke {
            Some(error) => Err(error),
            None => Ok(report),
        }
    }

    fn moves(&mut self) -> bool {
        self.rng.chance(self.flip_percent)
    }

    #[inline]
    fn fnv_bytes(&mut self, bytes: &[u8]) {
        // FNV-1a over the kind and the choice, in order.
        let mut h = self.fingerprint;
        for &byte in bytes {
            h = (h ^ u64::from(byte)).wrapping_mul(0x0100_0000_01B3);
        }
        self.fingerprint = h;
    }

    #[inline]
    fn chose_bytes(&mut self, kind_idx: usize, choice: &[u8]) {
        if let Some(slot) = self.flips.get_mut(kind_idx) {
            *slot = slot.saturating_add(1);
        }
        if let Some(&kind) = KIND_NAMES.get(kind_idx) {
            self.fnv_bytes(kind.as_bytes());
        }
        self.fnv_bytes(b"=");
        self.fnv_bytes(choice);
        self.fnv_bytes(b";");
    }

    #[inline]
    fn chose_parts(&mut self, kind_idx: usize, prefix: &[u8], num: u64, suffix: &[u8]) {
        let mut buf = [0u8; 20];
        let digits = format_u64_stack(&mut buf, num);
        if let Some(slot) = self.flips.get_mut(kind_idx) {
            *slot = slot.saturating_add(1);
        }
        if let Some(&kind) = KIND_NAMES.get(kind_idx) {
            self.fnv_bytes(kind.as_bytes());
        }
        self.fnv_bytes(b"=");
        self.fnv_bytes(prefix);
        self.fnv_bytes(digits);
        self.fnv_bytes(suffix);
        self.fnv_bytes(b";");
    }

    fn tick(&mut self) {
        if let Some(proxy) = self.proxy
            && self.moves()
        {
            match self.rng.range(0, 6) {
                0 | 1 => {
                    proxy.set(Partition::Pass);
                    self.chose_bytes(KIND_NET, b"Pass");
                }
                2 => {
                    let ms = self.rng.range(1, 50);
                    proxy.set(Partition::Delay(Duration::from_millis(ms)));
                    self.chose_parts(KIND_NET, b"Delay(", ms, b"ms)");
                }
                3 => {
                    proxy.set(Partition::Blackhole);
                    self.chose_bytes(KIND_NET, b"Blackhole");
                }
                4 => {
                    proxy.set(Partition::HalfOpen);
                    self.chose_bytes(KIND_NET, b"HalfOpen");
                }
                5 => {
                    proxy.set(Partition::Drop);
                    self.chose_bytes(KIND_NET, b"Drop");
                }
                _ => {
                    proxy.cut();
                    self.chose_bytes(KIND_NET, b"cut");
                }
            }
        }
        self.tick_rest();
    }

    fn tick_rest(&mut self) {
        if let Some(disk) = self.disk
            && self.moves()
        {
            match self.rng.range(0, 3) {
                0 => {
                    disk.free();
                    self.chose_bytes(KIND_DISK, b"healthy");
                }
                1 => {
                    let _ = disk.fill(Full::NoSpace);
                    self.chose_bytes(KIND_DISK, b"enospc");
                }
                2 => {
                    let _ = disk.fill(Full::Quota);
                    self.chose_bytes(KIND_DISK, b"edquot");
                }
                _ => {
                    let ms = self.rng.range(1, 200);
                    let _ = disk.slow_fsync(Duration::from_millis(ms));
                    self.chose_parts(KIND_DISK, b"slow-fsync ", ms, b"");
                }
            }
        }
        if let Some(cpu) = self.cpu
            && self.moves()
        {
            let duty = *self.rng.pick(&[0_u32, 25, 50, 100]);
            cpu.set_duty(duty);
            self.chose_bytes(KIND_CPU, duty_bytes(duty));
        }
        if self.ram.is_some() && self.moves() {
            let percent = *self.rng.pick(&[0_u32, 25, 50, 100]);
            if let Some(ram) = self.ram.as_deref_mut() {
                ram.set_percent(percent);
            }
            self.chose_bytes(KIND_RAM, duty_bytes(percent));
        }
        if let Some(clock) = self.clock
            && self.moves()
        {
            // Mostly forward (a sleep, a resumed VM: up to a day), sometimes back (an NTP step).
            if self.rng.chance(90) {
                let by = self.rng.range(1, 86_400);
                clock.jump_forward(Duration::from_secs(by));
                self.chose_parts(KIND_CLOCK, b"+", by, b"");
            } else {
                let by = self.rng.range(1, 120);
                clock.jump_back(Duration::from_secs(by));
                self.chose_parts(KIND_CLOCK, b"-", by, b"");
            }
        }
    }

    fn heal(&mut self) {
        self.trace.note("storm heal: every fault off");
        if let Some(proxy) = self.proxy {
            proxy.set(Partition::Pass);
        }
        if let Some(disk) = self.disk {
            disk.free();
        }
        if let Some(cpu) = self.cpu {
            cpu.set_duty(0);
        }
        if let Some(ram) = self.ram.as_deref_mut() {
            ram.set(0);
        }
    }
}

fn duty_bytes(v: u32) -> &'static [u8] {
    match v {
        0 => b"0",
        25 => b"25",
        50 => b"50",
        _ => b"100",
    }
}

fn format_u64_stack(buf: &mut [u8; 20], mut n: u64) -> &[u8] {
    let mut pos = buf.len();
    loop {
        pos = pos.saturating_sub(1);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add(u8::try_from(n.wrapping_rem(10)).unwrap_or(0));
        }
        n = n.wrapping_div(10);
        if n == 0 {
            break;
        }
    }
    buf.get(pos..).unwrap_or(b"0")
}

fn push_u64(out: &mut String, n: u64) {
    let mut buf = [0u8; 20];
    if let Ok(text) = std::str::from_utf8(format_u64_stack(&mut buf, n)) {
        out.push_str(text);
    }
}

fn push_u128(out: &mut String, mut n: u128) {
    let mut buf = [0u8; 39];
    let mut pos = buf.len();
    loop {
        pos = pos.saturating_sub(1);
        if let Some(slot) = buf.get_mut(pos) {
            *slot = b'0'.saturating_add(u8::try_from(n.wrapping_rem(10)).unwrap_or(0));
        }
        n = n.wrapping_div(10);
        if n == 0 {
            break;
        }
    }
    if let Some(slice) = buf.get(pos..)
        && let Ok(text) = std::str::from_utf8(slice)
    {
        out.push_str(text);
    }
}

#[cfg(test)]
#[path = "storm_tests.rs"]
mod tests;
