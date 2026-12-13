// The machine's own workload for Cloud v2's idle-pause decision (cmux#76271):
// - listening TCP sockets (dev servers on 127.0.0.1 / ::1 / 0.0.0.0 / ::) that do not belong
//   to the system or to this agent's own internal listeners (model-proxy, NFSv4 projection, sshd),
// - active non-system child processes running inside a terminal a person is currently viewing
//   (e.g. a watcher, log tail, build or TUI — not a bare idle shell prompt).
//
// Probed only on demand right before the control plane would idle-pause the machine, using
// async fs/promises reads so it never blocks this process's event loop (including projected
// folders served on this thread).

import { readdir, readFile, readlink } from "node:fs/promises";
import { basename, join, resolve } from "node:path";

const NAMES_MAX = 8;

/** System processes by `comm` (exact), matching cmux-host `cloud/workload.rs`: their listeners never count. */
export const SYSTEM_PROCESSES: ReadonlySet<string> = new Set([
  "systemd",
  "(sd-pam)",
  "init",
  "systemd-journal",
  "systemd-logind",
  "systemd-udevd",
  "systemd-network",
  "systemd-resolve",
  "systemd-timesyn",
  "systemd-oomd",
  "systemd-userdbd",
  "systemd-userwor",
  "sshd",
  "sshd-session",
  "cron",
  "crond",
  "atd",
  "rsyslogd",
  "dbus-daemon",
  "dbus-broker",
  "dbus-broker-lau",
  "agetty",
  "polkitd",
  "chronyd",
  "irqbalance",
  "multipathd",
  "unattended-upgr",
  "snapd",
  "tailscaled",
  "containerd",
  "dockerd",
  "cmux-host",
  "cmux",
  "acpmux",
  "cmux-machine-he",
  "Xtigervnc",
  "Xvnc",
  "openbox",
  "tint2",
  "vncconfig",
  "websockify",
  "at-spi-bus-laun",
  "at-spi2-registr",
  "cmux-desktop-bo",
]);

const SYSTEM_PROCESS_PREFIXES = ["cmux-tui", "__terminal"] as const;

export function isSystemProcess(comm: string): boolean {
  return SYSTEM_PROCESSES.has(comm) || SYSTEM_PROCESS_PREFIXES.some((p) => comm.startsWith(p));
}

export type ProcInfo = {
  pid: number;
  ppid: number;
  comm: string;
  kthread: boolean;
  zombie: boolean;
};

export type TcpListener = {
  port: number;
  inode: number;
};

export type WorkloadResult = {
  busy: boolean;
  ports: number[];
  processes: string[];
};

const PF_KTHREAD = 0x0020_0000;

/** Parses `/proc/<pid>/stat` (comm may hold spaces and parentheses). */
export function parseProcStat(pid: number, text: string): ProcInfo | null {
  const open = text.indexOf("(");
  const close = text.lastIndexOf(")");
  if (open < 0 || close <= open) return null;
  const comm = text.slice(open + 1, close);
  const rest = text.slice(close + 1).trim().split(/\s+/);
  // rest[0] is field 3 (state); field k is rest[k - 3].
  const state = rest[0] ?? "";
  const ppid = Number(rest[1]);
  const flags = Number(rest[6]);
  if (!Number.isFinite(ppid) || !Number.isFinite(flags)) return null;
  return {
    pid,
    ppid,
    comm,
    kthread: (flags & PF_KTHREAD) !== 0,
    zombie: state === "Z" || state === "X",
  };
}

/** Parses TCP LISTEN sockets (state 0A, inode > 0) from Linux `/proc/net/tcp` or `/proc/net/tcp6`. */
export function parseProcTcpListeners(text: string): TcpListener[] {
  const out: TcpListener[] = [];
  const lines = text.split("\n");
  for (let i = 1; i < lines.length; i++) {
    const line = lines[i]?.trim();
    if (!line) continue;
    const f = line.split(/\s+/);
    const local = f[1];
    const state = f[3];
    const inodeStr = f[9];
    if (!local || !state || !inodeStr) continue;
    if (parseInt(state, 16) !== 0x0a) continue;
    const colon = local.lastIndexOf(":");
    if (colon < 0) continue;
    const port = parseInt(local.slice(colon + 1), 16);
    const inode = Number(inodeStr);
    if (port > 0 && port <= 65535 && Number.isFinite(inode) && inode > 0) {
      out.push({ port, inode });
    }
  }
  return out;
}

/** Strict descendants of `roots` in the process tree (excludes `roots` themselves). */
export function descendantPids(procs: readonly ProcInfo[], roots: Iterable<number>): Set<number> {
  const byParent = new Map<number, number[]>();
  for (const p of procs) {
    if (p.kthread || p.zombie) continue;
    let list = byParent.get(p.ppid);
    if (!list) byParent.set(p.ppid, (list = []));
    list.push(p.pid);
  }
  const seen = new Set<number>();
  const queue: number[] = [];
  for (const r of roots) {
    for (const child of byParent.get(r) ?? []) {
      if (!seen.has(child)) {
        seen.add(child);
        queue.push(child);
      }
    }
  }
  for (let i = 0; i < queue.length; i++) {
    const pid = queue[i]!;
    for (const child of byParent.get(pid) ?? []) {
      if (!seen.has(child)) {
        seen.add(child);
        queue.push(child);
      }
    }
  }
  return seen;
}

/** Active non-system processes running under any viewed terminal's shell (empty when every viewed terminal is an idle shell). */
export function viewedActiveProcesses(procs: readonly ProcInfo[], viewedShellPids: Iterable<number>): string[] {
  const active = descendantPids(procs, viewedShellPids);
  if (!active.size) return [];
  const names = new Set<string>();
  for (const p of procs) {
    if (!active.has(p.pid) || p.kthread || p.zombie || isSystemProcess(p.comm)) continue;
    names.add(p.comm);
  }
  return [...names].sort().slice(0, NAMES_MAX);
}

export type ProbeOpts = {
  procDir?: string;
  ownPid: number;
  ownPorts: ReadonlySet<number>;
  viewedShellPids: readonly number[];
  /**
   * Set for `LocalDriver` simulated machines sharing a host OS: scope listening sockets to
   * descendants of `ownPid` or processes whose cwd is inside `localHome`, so unrelated host
   * processes (e.g. the test runner or control plane) never keep a simulated machine awake.
   */
  localHome?: string;
};

/** Linux `/proc` workload probe (async fs/promises only). */
export async function probeLinuxWorkload(opts: ProbeOpts): Promise<WorkloadResult> {
  const procDir = opts.procDir ?? "/proc";
  let entries: string[];
  try {
    entries = await readdir(procDir);
  } catch {
    return { busy: false, ports: [], processes: [] };
  }
  const pids = entries.filter((e) => /^\d+$/.test(e)).map(Number);
  const parsed = await Promise.all(
    pids.map(async (pid) => {
      try {
        return parseProcStat(pid, await readFile(join(procDir, String(pid), "stat"), "utf8"));
      } catch {
        return null;
      }
    }),
  );
  const procs = parsed.filter((p): p is ProcInfo => p !== null);
  const processes = viewedActiveProcesses(procs, opts.viewedShellPids);

  const listeners: TcpListener[] = [];
  for (const table of ["net/tcp", "net/tcp6"]) {
    try {
      const text = await readFile(join(procDir, table), "utf8");
      for (const l of parseProcTcpListeners(text)) {
        if (!opts.ownPorts.has(l.port)) listeners.push(l);
      }
    } catch {
      // No IPv6 table or unreadable table.
    }
  }

  const ports = new Set<number>();
  if (listeners.length) {
    const wanted = new Set(listeners.map((l) => l.inode));
    let candidates: ProcInfo[];
    if (opts.localHome) {
      const home = resolve(opts.localHome);
      const prefix = home.endsWith("/") ? home : `${home}/`;
      const desc = descendantPids(procs, [opts.ownPid]);
      const inHome = await Promise.all(
        procs
          .filter((p) => !p.kthread && !p.zombie && p.pid !== opts.ownPid && !desc.has(p.pid))
          .map(async (p) => {
            try {
              const cwd = await readlink(join(procDir, String(p.pid), "cwd"));
              return cwd === home || cwd.startsWith(prefix) ? p.pid : 0;
            } catch {
              return 0;
            }
          }),
      );
      const allowed = new Set<number>(desc);
      for (const pid of inHome) if (pid > 0) allowed.add(pid);
      candidates = procs.filter((p) => allowed.has(p.pid));
    } else {
      candidates = procs.filter((p) => !p.kthread && !p.zombie && p.pid !== opts.ownPid);
    }

    const owners = new Map<number, ProcInfo>();
    for (const p of candidates) {
      let fds: string[];
      try {
        fds = await readdir(join(procDir, String(p.pid), "fd"));
      } catch {
        continue;
      }
      await Promise.all(
        fds.map(async (fd) => {
          try {
            const target = await readlink(join(procDir, String(p.pid), "fd", fd));
            if (!target.startsWith("socket:[") || !target.endsWith("]")) return;
            const inode = Number(target.slice(8, -1));
            if (!wanted.has(inode)) return;
            const prev = owners.get(inode);
            if (!prev || isSystemProcess(prev.comm)) owners.set(inode, p);
          } catch {}
        }),
      );
      if (owners.size === wanted.size && [...owners.values()].every((o) => !isSystemProcess(o.comm))) break;
    }

    for (const l of listeners) {
      const owner = owners.get(l.inode);
      if (owner && !isSystemProcess(owner.comm)) ports.add(l.port);
    }
  }

  const portList = [...ports].sort((a, b) => a - b).slice(0, NAMES_MAX);
  return { busy: portList.length > 0 || processes.length > 0, ports: portList, processes };
}

async function execText(cmd: string[]): Promise<string> {
  try {
    const p = Bun.spawn(cmd, { stdout: "pipe", stderr: "ignore" });
    const [out, code] = await Promise.all([new Response(p.stdout).text(), p.exited]);
    return code === 0 ? out : "";
  } catch {
    return "";
  }
}

export function parseLsofCwds(text: string, localHome: string): Set<number> {
  const home = resolve(localHome);
  const prefix = home.endsWith("/") ? home : `${home}/`;
  const pids = new Set<number>();
  let pid = 0;
  for (const line of text.split("\n")) {
    if (!line) continue;
    const tag = line[0];
    const value = line.slice(1);
    if (tag === "p") {
      pid = Number(value);
    } else if (tag === "n" && pid > 0 && (value === home || value.startsWith(prefix))) {
      pids.add(pid);
    }
  }
  return pids;
}

/** macOS fallback (`ps` + `lsof`) for local tests; real Cloud VMs run Linux `/proc`. */
async function probeDarwinWorkload(opts: ProbeOpts): Promise<WorkloadResult> {
  const psOut = await execText(["ps", "-Ao", "pid=,ppid=,stat=,comm="]);
  const procs: ProcInfo[] = [];
  for (const line of psOut.split("\n")) {
    const m = /^\s*(\d+)\s+(\d+)\s+(\S+)\s+(.+?)\s*$/.exec(line);
    if (!m) continue;
    procs.push({
      pid: Number(m[1]),
      ppid: Number(m[2]),
      zombie: m[3]!.startsWith("Z"),
      kthread: false,
      comm: basename(m[4]!),
    });
  }
  const processes = viewedActiveProcesses(procs, opts.viewedShellPids);
  let allowed: Set<number> | null = null;
  if (opts.localHome) {
    allowed = descendantPids(procs, [opts.ownPid]);
    const cwdOut = await execText(["lsof", "-nP", "-a", "-d", "cwd", "-F", "pn"]);
    for (const pid of parseLsofCwds(cwdOut, opts.localHome)) allowed.add(pid);
  }
  const ports = new Set<number>();
  if (!allowed || allowed.size > 0) {
    // Query the table once and filter by the process snapshot below. Passing a comma-separated
    // `-p` list is racy on macOS because a terminal child can exit between `ps` and `lsof`,
    // which makes lsof return no rows for the still-live listeners in that list.
    const lsofCmd = ["lsof", "-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcn"];
    const lsofOut = await execText(lsofCmd);
    let pid = 0;
    let comm = "";
    for (const line of lsofOut.split("\n")) {
      if (!line) continue;
      const tag = line[0];
      const val = line.slice(1);
      if (tag === "p") {
        pid = Number(val);
        comm = "";
      } else if (tag === "c") {
        comm = val;
      } else if (tag === "n") {
        if (!pid || pid === opts.ownPid) continue;
        if (allowed && !allowed.has(pid)) continue;
        if (comm && isSystemProcess(comm)) continue;
        const colon = val.lastIndexOf(":");
        const port = colon >= 0 ? Number(val.slice(colon + 1)) : 0;
        if (port > 0 && port <= 65535 && !opts.ownPorts.has(port)) ports.add(port);
      }
    }
  }
  const portList = [...ports].sort((a, b) => a - b).slice(0, NAMES_MAX);
  return { busy: portList.length > 0 || processes.length > 0, ports: portList, processes };
}

/** Probes this machine for listening user ports (dev servers) and active viewed terminal processes. */
export async function probeMachineWorkload(opts: ProbeOpts): Promise<WorkloadResult> {
  if (process.platform === "linux") return probeLinuxWorkload(opts);
  if (process.platform === "darwin") return probeDarwinWorkload(opts);
  return { busy: false, ports: [], processes: [] };
}
