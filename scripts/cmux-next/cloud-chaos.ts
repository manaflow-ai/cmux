/**
 * The Cloud journey's chaos leg (`cloud-journey.ts --chaos`): faults injected into a live machine's carrier mid-turn,
 * each timed from the moment its cause ends until the person sees the reply to what they sent, with what they saw.
 *
 * One `cmux carrier dial` stays open the whole leg, the way the app's carrier serve socket holds one. A pinger writes
 * `identify` on it every PING_MS, and every answer is timed. When the dial ends (the session is gone, which a daemon
 * restart does by design), the leg dials again at once, as the app's redial does, and counts it.
 *
 * Each fault starts one turn first (`acp send --no-wait`, a marker in its prompt), so the fault lands mid-turn:
 *
 * - `relay cut`: every established TCP connection to port 443 on the machine is reset (`ss -K`): the session host's
 *   relay sockets drop as when the relay restarts;
 * - `drop 5 s`, `drop 60 s`: the machine drops all of its 443 traffic both ways for that long (iptables, or nft); the
 *   restore is a timer on the machine itself, so it runs even if this run dies;
 * - `session host restart`: the carrier's daemon (the session host, `--relay-slot`) is killed with SIGKILL and its
 *   supervisor (cmux-host) starts it again;
 * - `agent daemon restart`: acpmux on the machine is killed with SIGKILL mid-turn and acpmux.service brings it back.
 *
 * Per fault it records: felt_ms, the time the person feels: at the cause's end a second chat (FeltChat: idle, on its
 * own dial, as the person's other chat tab) sends a prompt, and felt_ms runs from that send to the first record of the
 * agent's reply the client receives (feltAfterSend). A send the dial cannot take yet is tried again with the same
 * prompt_id until it is, as the app holds a send while it reconnects, so the clock starts at the person's send, not
 * at the connection's return. recover_ms is the network's part of it (from the cause's end to the first identify
 * answered after it). Also how the carrier came back (resumed in the same session, or a new dial), and the turn's
 * outcome from `acp history` (completed once, missing, or started twice: a lost or duplicated prompt). Faults it
 * cannot inject from the machine (the vault, an image roll during a spare claim) are recorded as not run with the
 * reason.
 *
 * And whether the person lost output. A second dial is the person's chat as the app holds it (ChatClient: a chat tab
 * on the machine's store, `agent-session-start`, `agent-session-prompt`, `agent-session-attach` and its live records,
 * attached again from the newest seq held after a redial or a close). Each fault's turn is a counting turn: the model
 * stub's turn script (countingTurnScript) makes COUNT_STEPS numbered file reads, and the fault goes in once the client
 * has seen a third of them. A guest terminal prints 1..SEQ_LINES across the same span, tee'd to a file, and the client
 * reads it with `terminal.output_read` from offsets (SeqTerminal). After the turn, judgeLoss compares what the client
 * received with the machine's own journal (`acp tail --since`), and judgeTerminal compares its terminal reads with the
 * tee'd copy; either finding a loss fails the fault, with the verdict in its detail.
 */
import { spawn } from "node:child_process";
import { createHash } from "node:crypto";

export type ChaosExec = (command: string, timeoutMs?: number) => Promise<{ code: number; stdout: string; stderr: string }>;

export type ChaosResult = {
  fault: string;
  outcome: "ok" | "fail" | "not run";
  /** From a send at the cause's end to the first record of the reply the client received: the person's felt time. */
  felt_ms: number | null;
  /** From the cause's end to the first identify the carrier answered: the connection's part of felt_ms. */
  recover_ms: number | null;
  carrier: string;
  turn: string;
  detail: string;
  /**
   * Where the fault cut the stream and how the client resumed it, so a red names the frame that went missing: the
   * step of the counting turn the client had seen at the cut, the newest seq it held then (the seq its re-attach asks
   * after: acked), and each re-attach since with the `after_seq` it sent and the seq range its pages replayed.
   */
  resume?: ResumeFacts;
};

export type Replay = { after_seq: number; first: number | null; last: number | null };
export type ResumeFacts = { drop_at: string; acked_seq: number; replays: Replay[] };

/** The seq range the pages of one re-attach delivered: the `received` entries from `from` that came on a page. */
export function replayOf(afterSeq: number, received: Array<{ seq: number; via: string }>, from: number): Replay {
  const seqs = received.slice(from).filter((r) => r.via === "page").map((r) => r.seq);
  return { after_seq: afterSeq, first: seqs.length ? Math.min(...seqs) : null, last: seqs.length ? Math.max(...seqs) : null };
}

/** The resume facts as a clause for a fault's detail: `acked seq 40, replayed 41..77 after 40`. */
export function resumeText(r: ResumeFacts): string {
  const replays = r.replays.length
    ? r.replays.map((p) => (p.first === null ? `nothing after ${p.after_seq}` : `${p.first}..${p.last} after ${p.after_seq}`)).join(", ")
    : "no re-attach";
  return `dropped at ${r.drop_at}, acked seq ${r.acked_seq}, replayed ${replays}`;
}

export type ChaosContext = {
  cmux: string;
  env: Record<string, string | undefined>;
  machine: string;
  team?: string;
  exec: ChaosExec;
  /** The guest shell prefix that sets `$c` to the machine's cmux-tui (cloud-journey.ts GUEST). */
  guest: string;
  session: string;
  /** The harness the client's chat runs (`agent-session-start`), as the journey's `--agent`. */
  harness?: string;
  /**
   * The person's model connection, which the app gives each chat's agent at its start (`agent-session-start`'s
   * `credentials`, cmux#40159: the machine holds no login). The journey's launch credential; none when the machine has
   * a login of its own.
   */
  credentials?: { env: Record<string, string> };
  tag: string;
  log?: (line: string) => void;
};

const PING_MS = 250;
/** A fault that has not recovered this long after its cause ended is a failure, and the leg moves on. */
export const RECOVER_DEADLINE_MS = 120_000;
/** How long a turn may take after its fault recovered. */
const TURN_DEADLINE_MS = 180_000;

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const shq = (s: string) => `'${s.replace(/'/g, `'\\''`)}'`;

/** The faults the leg injects, in order, and the guest command for each. `secs` is how long its cause lasts. */
export const FAULTS: Array<{ name: string; secs: number; command: string }> = [
  { name: "relay cut", secs: 0, command: relayCutCommand() },
  { name: "drop 5 s", secs: 5, command: dropCommand(5) },
  { name: "drop 60 s", secs: 60, command: dropCommand(60) },
  {
    name: "session host restart",
    secs: 0,
    command: sessionHostKillCommand(),
  },
  {
    name: "agent daemon restart",
    secs: 0,
    command: `p=$("$c" acp --json daemon status 2>/dev/null | sed -n 's/.*"pid": *\\([0-9]*\\).*/\\1/p' | head -1); [ -n "$p" ] && kill -KILL "$p" && echo "@@ok $p" && ${restartStatusSampler()}`,
  },
];

/**
 * Reset every established 443 connection on the machine. `ss -K` lists each socket it closed (`-n`, so the port reads
 * `:443`, never `:https`), so `@@ok` needs both its exit status and at least one closed socket: a missing `sudo`, a
 * missing `ss`, or a kernel without SOCK_DESTROY (where `ss -K` closes nothing) prints `@@failed` instead of passing
 * as a cut that never happened.
 */
export function relayCutCommand(): string {
  return "out=$(sudo -n ss -K -H -n state established '( dport = :443 )' 2>&1); rc=$?; " +
    "n=$(printf '%s\\n' \"$out\" | grep -c ':443'); " +
    "if [ \"$rc\" -eq 0 ] && [ \"$n\" -gt 0 ]; then echo \"@@ok $n\"; else echo \"@@failed rc=$rc closed=$n\"; fi";
}

/**
 * SIGKILL the session host: the one process in cmux-host.service's own cgroup started with `--relay-slot`
 * (carrier_entry.rs). Its pid comes from the unit systemd records, never a match across every process on the machine,
 * and only that pid is killed.
 */
export function sessionHostKillCommand(): string {
  return "cg=$(systemctl show -p ControlGroup --value cmux-host.service 2>/dev/null); host=''; " +
    // Every cgroup.procs under the unit (the session host may sit in a child cgroup). The pattern's brackets keep this
    // shell, whose own command line holds the pattern's text, from matching itself, and its own pid is skipped too.
    "for p in $(find \"/sys/fs/cgroup$cg\" -name cgroup.procs -exec cat {} + 2>/dev/null); do [ \"$p\" = \"$$\" ] && continue; " +
    "{ tr '\\0' ' ' < \"/proc/$p/cmdline\"; } 2>/dev/null | grep -q -- ' --relay-slo[t] ' && { host=$p; break; }; done; " +
    "if [ -n \"$cg\" ] && [ -n \"$host\" ] && sudo -n kill -KILL \"$host\"; then echo \"@@ok $host\"; else echo \"@@failed cgroup=$cg pid=$host\"; fi";
}

/** Not injectable from the machine: recorded as not run, with whose lane can run them. */
export const NOT_INJECTED: Array<{ name: string; why: string }> = [
  {
    name: "vault down",
    why: "not applicable yet: no staging path calls cmux-vault (inference leases and edge grants are not built); cloud-vault-integration adds a per-team fail switch when they land",
  },
  {
    name: "image roll during a spare claim",
    why: "not run live: a staging roll remakes every staging team's spares; the race is tested in-process by cmux-platform#1012's claim-vs-roll tests",
  },
];

/**
 * Drop the machine's 443 traffic both ways for `secs`, undone by a timer on the machine. iptables when the image has
 * it, else an nft table of its own (deleted by the timer). The timer is armed before any rule goes in, a rule set that
 * goes in only partly is taken out at once, and `@@ok` is printed only once every rule is in.
 */
export function dropCommand(secs: number): string {
  const ipt = [
    "iptables -I OUTPUT -p tcp --dport 443 -j DROP",
    "iptables -I INPUT -p tcp --sport 443 -j DROP",
  ];
  const undo = ["iptables -D OUTPUT -p tcp --dport 443 -j DROP", "iptables -D INPUT -p tcp --sport 443 -j DROP"];
  const nft = "nft add table inet cmuxchaos && nft add chain inet cmuxchaos out '{ type filter hook output priority 0; }' && nft add rule inet cmuxchaos out tcp dport 443 drop && nft add chain inet cmuxchaos in '{ type filter hook input priority 0; }' && nft add rule inet cmuxchaos in tcp sport 443 drop";
  const restore = undo.join("; ");
  const script = `if command -v iptables >/dev/null 2>&1; then (sleep ${secs}; ${restore}) >/dev/null 2>&1 & ` +
    `if ${ipt.join(" && ")}; then echo @@ok iptables; else ${restore}; echo @@failed iptables; fi; ` +
    `elif command -v nft >/dev/null 2>&1; then (sleep ${secs}; nft delete table inet cmuxchaos) >/dev/null 2>&1 & ` +
    `if ${nft}; then echo @@ok nft; else nft delete table inet cmuxchaos; echo @@failed nft; fi; else echo @@none; fi`;
  return `sudo -n sh -c ${shq(script)}`;
}

/**
 * When a fault's cause is surely over: no earlier than the fault command's answer (a cut or a kill has happened by
 * then, and an identify sent before it may have been answered before the cause), and no earlier than the drop's own
 * length after the command went out. Recovery is timed from here, so an answer to a request sent before the cause
 * never counts as recovery.
 */
export function causeEndedAt(sentAt: number, answeredAt: number, secs: number): number {
  return Math.max(answeredAt, sentAt + secs * 1000);
}

/** One open carrier dial, pinged; every answer's time kept. A dial that ends is replaced at once. */
class Carrier {
  /** Each answered identify: when its request went out, and when the answer came. */
  answers: Array<{ sent: number; at: number }> = [];
  private sentAt = new Map<number, number>();
  routeLines: string[] = [];
  dials = 0;
  ended: string[] = [];
  private child: ReturnType<typeof spawn> | null = null;
  private stopped = false;
  private id = 1;
  private pinger: ReturnType<typeof setInterval> | null = null;

  constructor(private ctx: ChaosContext) {}

  start(): void {
    this.dial();
    this.pinger = setInterval(() => {
      const child = this.child;
      if (!child?.stdin?.writable) return;
      const id = ++this.id;
      this.sentAt.set(id, Date.now());
      child.stdin.write(`${JSON.stringify({ cmd: "identify", id })}\n`);
    }, PING_MS);
  }

  private dial(): void {
    if (this.stopped) return;
    this.dials += 1;
    const args = ["carrier", "dial", "--machine", this.ctx.machine, ...(this.ctx.team ? ["--team", this.ctx.team] : [])];
    const child = spawn(this.ctx.cmux, args, { env: this.ctx.env, stdio: ["pipe", "pipe", "pipe"] });
    this.child = child;
    child.stdin!.on("error", () => undefined);
    const lines = (stream: NodeJS.ReadableStream, each: (line: string) => void) => {
      let buffered = "";
      stream.setEncoding("utf8");
      stream.on("data", (chunk: string) => {
        buffered += chunk;
        for (let at = buffered.indexOf("\n"); at >= 0; at = buffered.indexOf("\n")) {
          each(buffered.slice(0, at));
          buffered = buffered.slice(at + 1);
        }
      });
    };
    lines(child.stdout!, (line) => {
      try {
        const answer = JSON.parse(line);
        const sent = typeof answer?.id === "number" ? this.sentAt.get(answer.id) : undefined;
        if (sent !== undefined && answer.ok === true) {
          this.sentAt.delete(answer.id);
          this.answers.push({ sent, at: Date.now() });
        }
      } catch { /* a pushed event that is not an answer */ }
    });
    lines(child.stderr!, (line) => {
      if (line.startsWith("cloud.connect ")) this.routeLines.push(`${Date.now()} ${line}`);
    });
    child.on("exit", (code) => {
      if (this.child === child) this.child = null;
      if (this.stopped) return;
      this.ended.push(`exit ${code} at ${Date.now()}`);
      this.ctx.log?.(`chaos: carrier dial ended (exit ${code}); dialing again`);
      this.dial();
    });
  }

  /**
   * When the first identify sent at or after `t` was answered, waiting up to `budgetMs`. Only a request sent after `t`
   * counts: an answer to one sent before (held back by the fault, delivered after) does not show the carrier works.
   */
  async answeredAfter(t: number, budgetMs: number): Promise<number | null> {
    const until = Date.now() + budgetMs;
    for (;;) {
      const hit = this.answers.find((a) => a.sent >= t);
      if (hit !== undefined) return hit.at;
      if (Date.now() > until) return null;
      await sleep(50);
    }
  }

  stop(): void {
    this.stopped = true;
    if (this.pinger) clearInterval(this.pinger);
    this.child?.stdin?.end();
    this.child?.kill("SIGTERM");
  }
}

/** A frame's answer: a legacy `{id, ok, data}` line or a `cmux.protocol/2` `{id, ok, result}` response. */
function answerOf(msg: any): any {
  if (msg?.ok !== true) throw new Error(`${msg?.error_code ?? msg?.error?.code ?? "refused"}: ${String(msg?.error?.message ?? msg?.error ?? "").slice(0, 200)}`);
  return msg.data ?? msg.result ?? {};
}

/** What the chat and the guest terminal need of a carrier dial (ClientDial; a fake in the tests). */
export type DialLike = {
  dials: number;
  /** What the dial went through (ClientDial.events); none for a fake. */
  events?: string[];
  /** Only known progress stages and failure codes, safe for the journey summary. */
  startup?: string[];
  start(): void;
  request(frame: Record<string, unknown>, timeoutMs?: number): Promise<any>;
  stop(): void;
  /** Ends the dial without dialing again until `resume` (a machine about to pause: no redial reaches it while paused). */
  suspend?(): void;
  /** Dials again after `suspend`, as the app reconnects after a wake. */
  resume?(): void;
};

/**
 * One more `cmux carrier dial`, the client's: requests matched to their answers by id, every other line handed to
 * `onLine`. A dial that ends rejects what it still owed and is dialed again, and `onDial` runs once each new dial
 * says it connected, so the client can attach again as the app does after its redial.
 */
export class ClientDial implements DialLike {
  dials = 0;
  /**
   * The dial's own story, oldest first: each `cloud.connect` route line (a resume, a fresh session) and each exit, with
   * its time. The chat rides this dial, not the pinged one, so a chat stream that stops while the pinged dial resumed
   * is told from these.
   */
  events: string[] = [];
  startup: string[] = [];
  private child: ReturnType<typeof spawn> | null = null;
  private pending = new Map<string, { resolve: (v: any) => void; reject: (e: Error) => void; timer: ReturnType<typeof setTimeout> }>();
  private n = 0;
  private stopped = false;

  constructor(private ctx: Pick<ChaosContext, "cmux" | "machine" | "team" | "env">, private onLine: (msg: any) => void, private onDial: () => void) {}

  start(): void {
    this.dial();
  }

  private dial(): void {
    if (this.stopped) return;
    this.dials += 1;
    const args = ["carrier", "dial", "--machine", this.ctx.machine, ...(this.ctx.team ? ["--team", this.ctx.team] : [])];
    const child = spawn(this.ctx.cmux, args, { env: this.ctx.env, stdio: ["pipe", "pipe", "pipe"] });
    this.child = child;
    child.stdin!.on("error", () => undefined);
    let out = "";
    child.stdout!.setEncoding("utf8").on("data", (chunk: string) => {
      out += chunk;
      for (let at = out.indexOf("\n"); at >= 0; at = out.indexOf("\n")) {
        const line = out.slice(0, at);
        out = out.slice(at + 1);
        let msg: any;
        try { msg = JSON.parse(line); } catch { continue; }
        const waiting = typeof msg?.id === "string" ? this.pending.get(msg.id) : undefined;
        if (waiting) {
          this.pending.delete(msg.id);
          clearTimeout(waiting.timer);
          waiting.resolve(msg);
        } else this.onLine(msg);
      }
    });
    // The carrier buffers route lines until its status (up to 180s). The
    // chat gives up at 90s, so keep the sampled stages it reports meanwhile.
    const dial = this.dials;
    let lastStage = "";
    const stage = (name: string) => {
      if (lastStage === name) return;
      lastStage = name;
      this.startup.push(`${new Date().toISOString().slice(11, 23)}Z dial ${dial}: ${name}`);
      if (this.startup.length > 12) this.startup.shift();
    };
    let said = false;
    let rest = "";
    child.stderr!.setEncoding("utf8").on("data", (chunk: string) => {
      rest += chunk;
      for (let at = rest.indexOf("\n"); at >= 0; at = rest.indexOf("\n")) {
        const line = rest.slice(0, at);
        rest = rest.slice(at + 1);
        // A subprocess can leave a writer on stderr after the next dial starts.
        if (this.stopped || this.dials !== dial) continue;
        if (line.startsWith("cloud.connect ")) this.note(line.slice(0, 300));
        if (said) continue;
        let status: any;
        try { status = JSON.parse(line); } catch { said = true; continue; }
        // CMUX_CARRIER_PROGRESS puts progress before the one JSON status.
        // Never treat progress, raw stderr or a second status as readiness.
        if (status?.progress !== undefined) {
          const name = status.progress?.stage;
          // Only a standalone progress envelope can precede the status.
          // A malformed line or a mixed refusal consumes the status slot.
          if (Object.keys(status).length !== 1 || typeof name !== "string" || !name.trim()) {
            said = true;
            continue;
          }
          if (["access", "relay", "machine", "waking", "securing", "desktop", "retrying"].includes(name)) stage(name);
          continue;
        }
        said = true;
        if (status?.ok === true && status.route === "carrier" && status.error_code === undefined && status.error_detail === undefined && this.child === child) {
          this.onDial();
        } else if (status?.ok === false && ["ticket", "relay", "parked_timeout", "handshake", "bad_request"].includes(status.error_code)) {
          stage(`failed ${status.error_code}`);
        }
      }
    });
    child.on("exit", (code) => {
      if (this.child === child) this.child = null;
      if (!this.stopped) this.note(`exit ${code}`);
      for (const [id, w] of this.pending) {
        clearTimeout(w.timer);
        w.reject(new Error("the client's dial ended"));
        this.pending.delete(id);
      }
      if (this.stopped) return;
      // At once, as the app's redial; a dial that cannot connect yet ends again and comes back here.
      setTimeout(() => this.dial(), 250);
    });
  }

  /** Keeps the newest 40 of the dial's events. */
  private note(text: string): void {
    this.events.push(`${new Date().toISOString().slice(11, 23)}Z dial ${this.dials}: ${text}`);
    if (this.events.length > 40) this.events.shift();
  }

  /** One request on the current dial; rejects when it is not answered within `timeoutMs` or the dial ends. */
  request(frame: Record<string, unknown>, timeoutMs = 30_000): Promise<any> {
    const child = this.child;
    if (!child?.stdin?.writable) return Promise.reject(new Error("the client has no dial"));
    const id = `chaos-${++this.n}`;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`no answer within ${timeoutMs / 1000} s`));
      }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      child.stdin!.write(`${JSON.stringify({ ...frame, id })}\n`);
    });
  }

  stop(): void {
    this.stopped = true;
    this.child?.stdin?.end();
    this.child?.kill("SIGTERM");
  }

  suspend(): void {
    this.stop();
    this.note("suspended");
  }

  resume(): void {
    if (!this.stopped) return;
    this.stopped = false;
    this.dial();
  }
}

/**
 * The chat tab's current numeric surface, from the machine's tree (`list-workspaces`, as hostd's Cloud ACP adapter
 * resolves its chats): the tab whose stable `tab_resource_id` is `tab`, else (a daemon that gave no tab id, or a tab
 * that lost it) the lowest surface whose agent tab is bound to `session`. A session host restart restores the mux
 * with new surface ids, so a surface held from before it names nothing, or another tab. Null when no tab matches.
 */
export async function resolveChatSurface(request: (frame: Record<string, unknown>) => Promise<any>, tab: string, session: string): Promise<number | null> {
  const tree = answerOf(await request({ cmd: "list-workspaces" }));
  let bySession: number | null = null;
  for (const workspace of Array.isArray(tree?.workspaces) ? tree.workspaces : []) {
    for (const screen of Array.isArray(workspace?.screens) ? workspace.screens : []) {
      for (const pane of Array.isArray(screen?.panes) ? screen.panes : []) {
        for (const t of Array.isArray(pane?.tabs) ? pane.tabs : []) {
          if (typeof t?.surface !== "number") continue;
          if (tab && t.tab_resource_id === tab) return t.surface;
          const bound = t.conversation?.agent_session?.session;
          if (session && bound === session && (bySession === null || t.surface < bySession)) bySession = t.surface;
        }
      }
    }
  }
  return bySession;
}

/** One record as the client received it, and how: on the live push or in a page it read after (re)attaching. */
type Received = { seq: number; record: any; via: "live" | "page"; at: number };

/**
 * The person's chat as the app holds it, over its own carrier dial: a new chat tab on the machine's own store
 * (`new-conversation-tab` with `registry:<id>`), the chat started there (`agent-session-start`), prompts sent with
 * `agent-session-prompt`, and the chat read with `agent-session-attach` and its live `agent-session-record` pushes.
 * After a new dial, or an `agent-session-closed`, it attaches again from the newest seq it holds (`after_seq`) and
 * pages forward until it has caught up, as the attach contract says (cmux-tui-core `agent_session_attach.rs`).
 *
 * It holds the chat by its stable tab id (`tab_resource_id`) and session, never by a numeric surface across a redial:
 * a session host restart restores the mux with new surface ids, so before every (re)attach and every prompt it looks
 * the tab's current surface up again (resolveChatSurface).
 *
 * Every delivery is kept in arrival order, so the judge sees a replay that started early (a seq again) or late (a
 * gap). A live push of a seq it already holds is dropped and counted, as the app drops it (`acp tail -f` does too);
 * live pushes that arrive while it pages are held until the page is in.
 */
/**
 * The guest start answer's notes beside its numbers, for the phase line: `session_new_warm true`
 * from `timings_ms.session_new_warm`, and `agent_home ok false, code agent_home.timeout, ms 5003`
 * from `agent_home` (cmux-tui-core agent_session_home_pull.rs `Pulled::note`).
 */
export function startNotes(data: any): string[] {
  const out: string[] = [];
  const warm = data?.timings_ms?.session_new_warm;
  if (typeof warm === "boolean") out.push(`session_new_warm ${warm}`);
  const cold = data?.timings_ms?.session_new_cold;
  if (typeof cold === "string") out.push(`session_new_cold ${cold}`);
  const home = data?.agent_home;
  if (home && typeof home === "object") {
    const parts = ["ok", "code", "exit", "ms", "queued_ms", "mint_ms"].filter((k) => home[k] !== undefined).map((k) => `${k} ${home[k]}`);
    if (parts.length) out.push(`agent_home ${parts.join(", ")}`);
  }
  return out;
}

export class ChatClient {
  received: Received[] = [];
  /** Indexes into `received` where a re-attach's page began. */
  reconnects: number[] = [];
  /** Each re-attach after the baseline: when, the seq it asked after, and the seq range its pages replayed. */
  replays: Array<Replay & { at: number }> = [];
  held = 0;
  overlaps = 0;
  surface: number | null = null;
  /** The chat tab's stable id (`new-conversation-tab`'s `tab_resource_id`); "" from a daemon that gives none. */
  tab = "";
  /** How many times the tab came back on another surface (a session host restart). */
  surfaceMoves = 0;
  session = "";
  attaches = 0;
  lastError = "";
  private attached = false;
  private paging = false;
  private stash: Array<{ record: any; at: number }> = [];

  /** Every record the client has received from index `from` on, with the live pushes still held while a page loads. */
  arrivals(from: number): Array<{ seq: number; record: any; at: number }> {
    return [...this.received.slice(from), ...this.stash.map((r) => ({ seq: Number(r.record?.seq), record: r.record, at: r.at }))];
  }
  private stopped = false;
  private reattaching = false;
  /** Each re-attach's tries: when each failed (and why) and when one took, epoch ms, for a fault's timeline. */
  reattachLog: { at: number; text: string }[] = [];
  /**
   * The open-and-start's own split, ms each, in order: dial (the client's carrier connect), identify, workspace, tab,
   * start (`agent-session-start`), attach. The journey's "start agent" step reports it, so M3's number names its cost.
   */
  phases: Array<[string, number]> = [];
  private async phase<T>(name: string, run: () => Promise<T>): Promise<T> {
    const at = Date.now();
    try {
      return await run();
    } finally {
      this.phases.push([name, Date.now() - at]);
    }
  }
  /** `phases` as one detail clause: `dial 1602, identify 40, ... ms`, or "" before any. */
  /**
   * The guest's own split of `start`, as its `agent-session-start` answer gave it (`timings_ms`,
   * cmux-tui-core agent_session_start.rs StartTimings::wire): its numeric steps, in the answer's order.
   */
  startSplit: Array<[string, number]> = [];
  /**
   * What the guest's answer says beside those numbers: `session_new_warm` (acpmux served the
   * start from a warm agent) and `agent_home` (how the person's agent home pull ended: ok, code,
   * the machine agent's own ms), each only when the answer carried it.
   */
  startNotes: string[] = [];
  phaseLine(): string {
    if (!this.phases.length) return "";
    const notes = this.startNotes.length ? ` (${this.startNotes.join("; ")})` : "";
    const split = this.startSplit.length ? `; guest start: ${this.startSplit.map(([n, ms]) => `${n} ${ms}`).join(", ")} ms${notes}` : "";
    return `phases: ${this.phases.map(([n, ms]) => `${n} ${ms}`).join(", ")} ms${split}`;
  }
  readonly dial: DialLike;
  private ready: Promise<void>;
  private readyNow!: () => void;

  constructor(private ctx: ChaosContext, makeDial: (onLine: (m: any) => void, onDial: () => void) => DialLike = (onLine, onDial) => new ClientDial(ctx, onLine, onDial)) {
    this.ready = new Promise((r) => (this.readyNow = r));
    this.dial = makeDial((m) => this.onLine(m), () => this.onDial());
  }

  /** Dial, make the chat tab and start the chat in it; the first attach sets the baseline seq. */
  async open(harness: string): Promise<void> {
    await this.openTab(harness);
    const started = answerOf(await this.start(harness));
    this.session = String(started.session ?? "");
    if (!this.session) throw new Error(`agent-session-start gave no session: ${JSON.stringify(started).slice(0, 200)}`);
    await this.attach(undefined);
  }

  /**
   * `start`, then, when it started a session, the attach the app makes before its first send: the daemon refuses
   * `agent-session-prompt` on a tab with no attachment on this connection (`agent_session.not_attached`,
   * agent_session_attach.rs), so a prompt right after a bare start never reaches the chat. The start's answer is
   * returned as it came, a refusal unattached.
   */
  async startAttached(harness: string): Promise<any> {
    const reply = await this.start(harness);
    const session = reply?.ok === true ? String(reply?.data?.session ?? "") : "";
    if (!session) return reply;
    this.session = session;
    await this.phase("attach", () => this.attach(undefined));
    return reply;
  }

  /** Dial and make the chat tab for `harness`, as the app does for a new Cloud chat, before any start. */
  async openTab(harness: string): Promise<void> {
    await this.phase("dial", async () => {
      this.dial.start();
      await Promise.race([this.ready, sleep(90_000).then(() => {
        const stages = this.dial.startup?.join("; ");
        throw new Error(`the client's dial never connected (processes: ${this.dial.dials}; ${stages ? `recent stages: ${stages}` : "no progress reported"})`);
      })]);
    });
    const id = answerOf(await this.phase("identify", () => this.dial.request({ cmd: "identify" })));
    const registry = String(id.registry_id ?? "");
    if (!registry) throw new Error(`identify names no registry_id: ${JSON.stringify(id).slice(0, 200)}`);
    const ws = answerOf(await this.phase("workspace", () => this.dial.request({ cmd: "create-workspace", name: `chaos ${this.ctx.tag}` })));
    const tab = answerOf(await this.phase("tab", () => this.dial.request({ cmd: "new-conversation-tab", workspace: ws.workspace, agent_session: { host: `registry:${registry}`, harness } })));
    if (typeof tab.surface !== "number") throw new Error(`new-conversation-tab gave no surface: ${JSON.stringify(tab).slice(0, 200)}`);
    this.surface = tab.surface;
    this.tab = typeof tab.tab_resource_id === "string" ? tab.tab_resource_id : "";
  }

  /**
   * The app's start of the tab's chat with `harness` on the caller's own machine (`vm_kind: "owner"`), the daemon's
   * answer as it came: `ok` with `data.session`, or a refusal with its `error_code` and `data` (a signed-out agent:
   * `agent_session.sign_in_required` with `data.harness`, hq#11225).
   */
  async start(harness: string): Promise<any> {
    if (this.surface === null) throw new Error("start before openTab");
    const credentials = this.ctx.credentials ? { credentials: this.ctx.credentials } : {};
    const reply = await this.phase("start", () => this.dial.request({ cmd: "agent-session-start", surface: this.surface, harness, vm_kind: "owner", ...credentials }, 120_000));
    const timings = reply?.data?.timings_ms;
    if (timings && typeof timings === "object") {
      this.startSplit = Object.entries(timings).filter((e): e is [string, number] => typeof e[1] === "number");
    }
    this.startNotes = startNotes(reply?.data);
    return reply;
  }

  /**
   * The prompt, as the app sends it; a send tried again keeps its `promptId`, so acpmux takes it once. Each request
   * waits at most until `until` (an absolute time), from the budget left when it goes out.
   */
  async prompt(text: string, promptId = `chaos-${Date.now().toString(36)}`, until = Date.now() + 90_000): Promise<void> {
    const left = (cap: number) => Math.max(1, Math.min(cap, until - Date.now()));
    await this.resolveSurface(left(30_000));
    answerOf(await this.dial.request({ cmd: "agent-session-prompt", surface: this.surface, prompt_id: promptId, text }, left(60_000)));
  }

  /** The highest counting step the client has seen for `tag`. */
  reached(tag: string, from: number): number {
    let k = 0;
    for (const r of this.received.slice(from)) for (const s of journalEvent(tag, r.record)?.ks ?? []) k = Math.max(k, s);
    return k;
  }

  /** Waits until the client holds `seq` (true) or `ms` pass (false). */
  async caughtUp(seq: number, ms: number): Promise<boolean> {
    for (const until = Date.now() + ms; Date.now() < until; await sleep(250)) if (this.held >= seq && this.attached) return true;
    return this.held >= seq;
  }

  /**
   * Why a catch-up wait timed out, as a clause for the verdict. It asks `agent-session-events` past the seq held
   * (the mux Bulk lane, as the chat's own pushes) and then `identify` (the Control lane), and keeps nothing either
   * answers: the client's view, and so the verdict, stays what the product delivered.
   */
  async stallDiagnosis(eventsMs = 10_000, identifyMs = 5_000): Promise<string> {
    const held = this.held;
    const asked = async (frame: Record<string, unknown>, ms: number): Promise<{ answer?: any; error?: string }> => {
      try {
        return { answer: answerOf(await this.dial.request(frame, ms)) };
      } catch (e) {
        return { error: (e as Error).message };
      }
    };
    const events = await asked({ cmd: "agent-session-events", surface: this.surface, after_seq: held, limit: 500 }, eventsMs);
    const identify = await asked({ cmd: "identify" }, identifyMs);
    const timedOut = (r: { error?: string }) => /^no answer within/.test(r.error ?? "");
    const seqs: number[] = (events.answer?.events ?? []).map((e: any) => Number(e?.seq)).filter((s: number) => s > held);
    const eventsText = events.answer
      ? seqs.length ? `events answered from seq ${Math.min(...seqs)} (${seqs.length} records)` : "events answered with nothing past it"
      : timedOut(events) ? `events timed out (${eventsMs / 1000} s)` : `events failed: ${events.error}`;
    const identifyText = identify.answer ? "identify answered" : timedOut(identify) ? `identify timed out (${identifyMs / 1000} s)` : `identify failed: ${identify.error}`;
    const verdict = seqs.length ? "attachment dead, transport fine"
      : timedOut(events) && identify.answer ? "bulk lane stalled"
      : timedOut(events) && timedOut(identify) ? "carrier dead"
      : "no conclusion";
    return `after seq ${held}: ${eventsText}, ${identifyText}: ${verdict}`;
  }

  private onLine(m: any): void {
    if (m?.surface !== this.surface) return;
    if (m.event === "agent-session-record" && m.record && typeof m.record.seq === "number") {
      if (this.paging) this.stash.push({ record: m.record, at: Date.now() });
      else {
        if (!this.attached) return;
        this.live(m.record);
      }
    } else if (m.event === "agent-session-closed") {
      this.attached = false;
      this.lastError = `closed: ${String(m.reason ?? "")}`;
      this.ctx.log?.(`chaos: the chat attachment closed (${String(m.reason ?? "")}); attaching again`);
      void this.reattach();
    }
  }

  private live(record: any, at = Date.now()): void {
    if (record.seq <= this.held) {
      this.overlaps += 1;
      return;
    }
    this.received.push({ seq: record.seq, record, via: "live", at });
    this.held = record.seq;
  }

  private onDial(): void {
    this.readyNow();
    if (this.surface === null) return;
    this.attached = false;
    void this.reattach();
  }

  /** Looks the chat tab's current surface up again (it changes when the session host restarts). */
  private async resolveSurface(timeoutMs = 30_000): Promise<void> {
    const now = await resolveChatSurface((f) => this.dial.request(f, timeoutMs), this.tab, this.session);
    if (now === null) throw new Error(`the chat's tab (${this.tab || `session ${this.session}`}) is not in the machine's tree`);
    if (now === this.surface) return;
    this.ctx.log?.(`chaos: the chat's tab is now surface ${now} (was ${this.surface})`);
    this.surfaceMoves += 1;
    this.surface = now;
  }

  /** Attach again from the newest seq held, until it works or the client stops. */
  private async reattach(): Promise<void> {
    if (this.reattaching) return;
    this.reattaching = true;
    try {
      while (!this.stopped && !this.attached) {
        const tried = Date.now();
        try {
          await this.resolveSurface();
          await this.attach(this.held);
          this.reattachLog.push({ at: Date.now(), text: `attached (try of ${Date.now() - tried} ms)` });
        } catch (e) {
          this.lastError = (e as Error).message;
          this.reattachLog.push({ at: Date.now(), text: `${this.lastError.slice(0, 120)} (try of ${Date.now() - tried} ms)` });
          await sleep(1_000);
        }
      }
    } finally {
      this.reattaching = false;
    }
  }

  /** `agent-session-attach` from `after` (the newest page when undefined), then pages forward while it has more. */
  private async attach(after: number | undefined): Promise<void> {
    this.paging = true;
    this.stash = [];
    const from = this.received.length;
    try {
      const page = answerOf(await this.dial.request({ cmd: "agent-session-attach", surface: this.surface, ...(after === undefined ? {} : { after_seq: after }), limit: 500 }));
      this.attaches += 1;
      this.attached = true;
      if (after === undefined) {
        // The baseline: what the chat held before any counting turn; none of it is judged.
        this.held = Math.max(Number(page.lastSeq ?? 0), ...(page.events ?? []).map((e: any) => Number(e.seq ?? 0)));
        return;
      }
      this.reconnects.push(this.received.length);
      let more = this.take(page);
      for (let i = 0; more && i < 200; i++) {
        more = this.take(answerOf(await this.dial.request({ cmd: "agent-session-events", surface: this.surface, after_seq: this.held, limit: 500 })));
      }
      this.replays.push({ at: Date.now(), ...replayOf(after, this.received, from) });
    } finally {
      this.flushStash(from);
    }
  }

  /**
   * The live pushes held while a page loaded, in order. A push the page also carried (from index `pageFrom` of
   * `received`) is dropped as an overlap, and the page's copy keeps the push's earlier arrival time.
   */
  private flushStash(pageFrom: number): void {
    this.paging = false;
    const held = this.stash;
    this.stash = [];
    for (const r of held) {
      const copy = r.record.seq <= this.held ? this.received.slice(pageFrom).find((x) => x.seq === r.record.seq) : undefined;
      if (copy) copy.at = Math.min(copy.at, r.at);
      this.live(r.record, r.at);
    }
  }

  private take(page: any): boolean {
    const events: any[] = Array.isArray(page?.events) ? page.events : [];
    for (const e of events) {
      if (typeof e?.seq !== "number") continue;
      // Kept even when already held: a page that repeats a seq is a replay that started too early.
      this.received.push({ seq: e.seq, record: e, via: "page", at: Date.now() });
      this.held = Math.max(this.held, e.seq);
    }
    return page?.hasMore === true && events.length > 0;
  }

  stop(): void {
    this.stopped = true;
    this.dial.stop();
  }

  /** Whether the chat is attached on the current dial. */
  get isAttached(): boolean {
    return this.attached;
  }

  /**
   * Before a pause: the dial ends and stays down, so the client neither holds a connection the pause freezes nor
   * redials (which may wake the machine) while it is paused. `wake` dials again.
   */
  suspend(): void {
    if (!this.dial.suspend) return;
    this.suspended = true;
    this.attached = false;
    this.dial.suspend();
  }

  /** After a wake: a new dial, and the chat attached again on it from the newest seq held, as the app reconnects. */
  wake(): void {
    if (!this.suspended) return;
    this.suspended = false;
    this.dial.resume?.();
  }
  private suspended = false;

  /** Until the chat is attached on the current dial (true) or `until` (epoch ms) passes (false). */
  async waitAttached(until: number): Promise<boolean> {
    while (!this.attached && !this.stopped && Date.now() < until) await sleep(100);
    return this.attached;
  }
}

/** `terminal.output_read` params for one terminal of the machine's own session. */
const here = { machine: "current", session: "current" };

/**
 * A terminal on the machine that prints `seq 1 n` slowly and tees it to a file there, read by the client over its
 * carrier dial with `terminal.output_read` from the last read's `next_offset`, across the fault, as a client that
 * polls a terminal's output does. A read that is not answered (the carrier is down) is asked again from the same
 * offset on the dial that comes back.
 */
export class SeqTerminal {
  reads: TerminalRead[] = [];
  terminal = "";
  error = "";
  private offset = 0;
  private recovery = "";
  private stopped = false;
  private loop: Promise<void> | null = null;

  constructor(private dial: DialLike, readonly n: number, readonly file: string) {}

  /**
   * The machine command: one number per line, paced, tee'd to `file`, and then the terminal stays up until the leg
   * has read it all and writes `file.done` (releaseCommand), at most SEQ_HOLD_S. Its lines take about 30 s, less than
   * a turn with a 60 s drop in it; a terminal that ended would answer a read under its snapshot's coverage with the
   * whole snapshot from offset 0 (which assembleTerminal takes, but the live path is the one the leg means to judge).
   */
  static script(n: number, file: string): string {
    return `i=0; while [ "$i" -lt ${n} ]; do i=$((i+1)); echo "$i"; sleep 0.1; done | tee ${shq(file)}; ` +
      `h=0; while [ ! -e ${shq(`${file}.done`)} ] && [ "$h" -lt ${SEQ_HOLD_S} ]; do h=$((h+1)); sleep 1; done`;
  }

  /** Ends the terminal's hold (script). */
  static releaseCommand(file: string): string {
    return `touch ${shq(`${file}.done`)}`;
  }

  async start(tag: string): Promise<void> {
    const ws = answerOf(await this.dial.request({ protocol: "cmux.protocol/2", type: "request", operation: "workspace.create", params: { ...here, name: `chaos seq ${tag}`, initial_content: "empty" }, idempotency_key: `chaos-ws-${tag}` }));
    const workspace = ws?.value?.workspace_id;
    if (typeof workspace !== "string") throw new Error(`workspace.create gave no workspace_id: ${JSON.stringify(ws).slice(0, 200)}`);
    const run = answerOf(await this.dial.request({ protocol: "cmux.protocol/2", type: "request", operation: "workspace.run", params: { ...here, workspace, argv: ["/bin/sh", "-c", SeqTerminal.script(this.n, this.file)] }, idempotency_key: `chaos-run-${tag}` }));
    this.terminal = String(run?.value?.terminal_id ?? "");
    if (!this.terminal) throw new Error(`workspace.run gave no terminal_id: ${JSON.stringify(run).slice(0, 200)}`);
    this.loop = this.poll();
  }

  private async poll(): Promise<void> {
    while (!this.stopped) {
      try {
        const r = answerOf(await this.dial.request({ protocol: "cmux.protocol/2", type: "request", operation: "terminal.output_read", params: { ...here, terminal: this.terminal, after: String(this.offset), recovery: this.recovery, max_bytes: 1_048_576 } }, 10_000));
        const read: TerminalRead = { after: this.offset, start: Number(r.start_offset), next: Number(r.next_offset), ...(r.end_offset !== undefined ? { end: Number(r.end_offset) } : {}), complete: r.complete === true, ...(r.gap === true ? { gap: true } : {}), snapshot: r.snapshot === true, text: String(r.text ?? "") };
        this.reads.push(read);
        this.offset = read.next;
        this.recovery = typeof r.recovery === "string" ? r.recovery : "";
      } catch (e) {
        this.error = (e as Error).message;
      }
      await sleep(500);
    }
  }

  /** Every line read once the machine's copy is whole (`count` lines), or after `ms`. */
  async finish(count: () => number, ms: number): Promise<void> {
    for (const until = Date.now() + ms; Date.now() < until && count() < this.n; await sleep(500)) { /* reading */ }
    // One more read after the last line, so nothing written just before is left out.
    await sleep(1_500);
    this.stopped = true;
    await this.loop;
  }

  lines(): number {
    return assembleTerminal(this.reads).text.split("\n").filter((l) => /^\d+\s*$/.test(l.replace(/\r/g, ""))).length;
  }
}

/** The record kinds that are the agent's reply as the chat draws it; the echo of the person's own prompt is not. */
const REPLY_KINDS = new Set(["agent_message_chunk", "agent_thought_chunk", "tool_call", "tool_call_update", "plan"]);

/** Whether a chat record (a journal line or a live `session/update`) is part of the agent's reply. */
export function isReply(record: any): boolean {
  const update = record?.msg?.params?.update ?? record?.params?.update ?? record?.update;
  return REPLY_KINDS.has(String(record?.kind ?? update?.sessionUpdate ?? ""));
}

/** The felt chat's prompt marker: a prompt the stub answers with its short reply, never the counting turn. */
export const feltMarker = (tag: string) => `[chaos-felt ${tag}]`;

export type Felt = { felt_ms: number | null; ack_ms: number | null; tries: number; error: string; trail?: string };

/**
 * Each refusal a send met, in order, as `first-last ms: text (n)` runs of the same text: where a slow take spent its
 * time (the daemon down, the session not restored, the agent not started), not only the last refusal's text.
 */
export function refusalTrail(refusals: { at: number; text: string }[]): string {
  const runs: { from: number; to: number; text: string; n: number }[] = [];
  for (const r of refusals) {
    const text = r.text.replace(/\s+/g, " ").slice(0, 160);
    const last = runs[runs.length - 1];
    if (last && last.text === text) { last.to = r.at; last.n += 1; }
    else runs.push({ from: r.at, to: r.at, text, n: 1 });
  }
  return runs.map((r) => `${r.from === r.to ? `${r.from}` : `${r.from}-${r.to}`} ms: ${r.text} (${r.n})`).join("; ");
}

/**
 * The person's felt time: `text` sent on `chat` now, and the time until the client receives the first record of the
 * agent's reply (isReply) after it. A send the dial refuses or never answers (the carrier is still down) is tried
 * again with the same prompt_id, as the app holds a send while it reconnects; the clock keeps running from the first
 * try. `ack_ms` is when the machine took the prompt. Null felt_ms when no reply came within `deadlineMs`.
 *
 * Only a record past `afterSeq` (the journal's last seq of the chat's previous turn) and past what the chat held at
 * the send is this send's reply: a late or replayed record of an earlier turn never stops the clock. A try never
 * waits past the deadline, and a reply received after it does not count.
 */
export async function feltAfterSend(chat: ChatClient, text: string, deadlineMs: number, afterSeq = 0, startedAt = Date.now()): Promise<Felt> {
  // `startedAt`: the person's send, when the client first waited for something else (a reattach after a wake).
  const sentAt = startedAt;
  const from = chat.received.length;
  const held = Math.max(chat.held, afterSeq);
  const promptId = `chaos-felt-${sentAt.toString(36)}`;
  let ack: number | null = null;
  let tries = 0;
  let error = "";
  const refusals: { at: number; text: string }[] = [];
  const done = (felt_ms: number | null): Felt => ({ felt_ms, ack_ms: ack, tries, error, ...(refusals.length ? { trail: refusalTrail(refusals) } : {}) });
  for (const until = sentAt + deadlineMs; ;) {
    // The earliest arrival of any reply record, a live push still held behind a loading page included.
    const times = chat.arrivals(from).filter((r) => r.seq > held && r.at >= sentAt && r.at <= until && isReply(r.record)).map((r) => r.at);
    if (times.length) return done(Math.min(...times) - sentAt);
    if (Date.now() > until) return done(null);
    if (ack === null) {
      tries += 1;
      try {
        await chat.prompt(text, promptId, until);
        ack = Date.now() - sentAt;
      } catch (e) {
        error = (e as Error).message;
        refusals.push({ at: Date.now() - sentAt, text: error });
        await sleep(500);
      }
      continue;
    }
    await sleep(50);
  }
}

/** How many turns of the session started with this marker, and whether the last one ended. */
async function turnState(ctx: ChaosContext, marker: string, session = ctx.session): Promise<TurnState> {
  const r = await ctx.exec(`${ctx.guest}"$c" acp --json history ${shq(session)} --limit 20 2>&1`, 45_000);
  let turns: any[];
  try {
    turns = JSON.parse(r.stdout.slice(r.stdout.indexOf("{"))).turns ?? [];
  } catch {
    // Unreadable is not "no turn": a caller that counts it as 0 calls a running turn lost (run 46048495695).
    throw new Error(`acp history unreadable (exit ${r.code}): ${r.stdout.trim().slice(-200)}`);
  }
  const mine = turns.filter((t: any) => typeof t?.prompt === "string" && t.prompt.startsWith(marker));
  // `acp history` rows carry `status`: "running" while the turn is open (acpmux cli/orchestrate.rs).
  const running = mine.some((t: any) => t.status === "running");
  return {
    started: mine.length,
    running,
    status: mine.map((t: any) => String(t.status)).join(","),
    // `detail` names why a failed turn ended (`outcome_unknown` for a restart cut); a daemon older than it carries the
    // reason only in `error`'s text.
    detail: mine.map((t: any) => String(t.detail ?? (typeof t.error === "string" ? t.error : t.error?.message ?? ""))).join(","),
  };
}

/** How long the fault waits for the sent turn to show in `acp history` before calling it lost. */
export const HISTORY_SHOWN_MS = 60_000;

type TurnState = { started: number; running: boolean; status: string; detail: string };

/**
 * The turn's state as the client sees it: running once the client has streamed step `third` and not yet the last
 * step, so the fault can be injected without a remote history read. `null` means the client's view does not decide it
 * (too early, or the output already ended) and history must.
 */
export function streamingState(reached: number, third: number, n: number): TurnState | null {
  if (reached < third || reached >= n) return null;
  return { started: 1, running: true, status: `running (the client at step ${reached})`, detail: "" };
}

/**
 * Reads history until the sent turn shows or `budgetMs` passes. One remote read is not an answer: in run 46048495695
 * (drop 60 s) a single read failed while the client was already streaming the turn (step 99), and the catch counted
 * that as 0 turns, "never showed in the chat's history". `error` is the last failed read when no read showed it.
 */
export async function turnShown(read: () => Promise<TurnState>, budgetMs: number, pauseMs = 2_000): Promise<{ state: TurnState; error: string }> {
  let state: TurnState = { started: 0, running: false, status: "", detail: "" };
  let error = "";
  for (const until = Date.now() + budgetMs; ;) {
    try {
      state = await read();
      error = "";
      if (state.started > 0) return { state, error };
    } catch (e) {
      error = (e as Error)?.message ?? String(e);
    }
    if (Date.now() + pauseMs >= until) return { state, error };
    await sleep(pauseMs);
  }
}

/**
 * A guest command that is safe to run twice (it only writes files of its own), retried while the exec route refuses it
 * (vm_unavailable, a 502/503/504 from the API) and within `budgetMs`. Run 46116359583: the platform answered the
 * counting-files write for "session host restart" with 502 vm_unavailable (the provider's exec failed; its message says
 * "retry") on a running machine whose carrier was fine, and the leg failed at 0 ms; the next leg's write went through.
 * Any other answer, a good one or a command's own failure, comes back at once.
 */
export const EXEC_REFUSED = /\bvm_unavailable\b|\bvm_busy\b|\b50[234] [A-Za-z]/;
export async function idempotentExec(exec: ChaosExec, command: string, timeoutMs: number, budgetMs: number, pauseMs = 2_000): Promise<{ code: number; stdout: string; stderr: string; tries: number }> {
  let tries = 0;
  for (const until = Date.now() + budgetMs; ;) {
    tries++;
    const r = await exec(command, timeoutMs).catch((e: Error) => ({ code: 1, stdout: e.message, stderr: "" }));
    if (r.code === 0 || !EXEC_REFUSED.test(`${r.stdout}${r.stderr}`) || Date.now() + pauseMs >= until) return { ...r, tries };
    await sleep(pauseMs);
  }
}

export async function turnOutcome(ctx: ChaosContext, marker: string, session = ctx.session): Promise<{ ok: boolean; text: string; interrupted?: boolean }> {
  const until = Date.now() + TURN_DEADLINE_MS;
  let last = { started: 0, running: false, status: "", detail: "" };
  while (Date.now() < until) {
    try {
      last = await turnState(ctx, marker, session);
    } catch { /* the exec route itself recovering: try again */ }
    if (last.started > 1) return { ok: false, text: `started ${last.started} times (a duplicated prompt)` };
    // The turn's own terminal row decides (`acp wait` exits non-zero for a turn a restart cut short).
    if (last.started === 1 && !last.running) {
      if (last.status === "completed") return { ok: true, text: "completed once" };
      // A turn a restart cut short ends as acpmux's interrupted outcome (status failed, detail outcome_unknown), which
      // the person sees as such: it ran once and ended, nothing was lost or doubled.
      if (/outcome_unknown|interrupted/.test(`${last.status} ${last.detail}`)) {
        return { ok: true, text: `ended once, interrupted (${last.status}: ${last.detail})`, interrupted: true };
      }
      return { ok: false, text: `ended once as ${last.status}${last.detail ? ` (${last.detail})` : ""}` };
    }
    await sleep(2_000);
  }
  return last.started === 0
    ? { ok: false, text: `never started within ${TURN_DEADLINE_MS / 1000} s (a lost prompt)` }
    : { ok: false, text: `started, not finished within ${TURN_DEADLINE_MS / 1000} s` };
}

/**
 * The machine's own journal of the chat after `baseline`, read on the machine (`acp tail --since`), each line cut
 * down there to what the judge reads (seq, kind and, for tool events, the update), so a long turn fits the exec's
 * answer.
 */
export function journalCommand(session: string, baseline: number): string {
  const py = [
    "import json, sys",
    "for line in sys.stdin:",
    "    try: e = json.loads(line)",
    "    except ValueError: continue",
    "    if not isinstance(e, dict) or not isinstance(e.get('seq'), int): continue",
    "    k = str(e.get('kind', ''))",
    "    out = {'seq': e['seq'], 'kind': k}",
    "    if k in ('tool_call', 'tool_call_update'): out['msg'] = {'params': {'update': ((e.get('msg') or {}).get('params') or {}).get('update')}}",
    // A permission ask: only its tool's kind and a cut title, so the job log names what waited without its arguments.
    "    if k == 'permission_request':",
    "        r = (e.get('msg') or {}).get('request') or {}",
    "        c = r.get('toolCall') or (r.get('params') or {}).get('toolCall') or {}",
    "        out['ask'] = {'kind': str(c.get('kind', ''))[:20], 'title': str(c.get('title', ''))[:60]}",
    "    print(json.dumps(out))",
  ].join("\n");
  // `acp tail` writes to a file first, so its own failure is the exit the line reports (sh has no pipefail).
  return `t=$(mktemp) && { "$c" acp tail ${shq(session)} --since ${baseline} > "$t" 2>/dev/null; rc=$?; ` +
    `python3 -I -c ${shq(py)} < "$t"; py=$?; rm -f "$t"; [ "$rc" -eq 0 ] || py=$rc; echo "@@exit $py"; }`;
}

/** What a turn's journal holds besides its steps: how many records of each kind, and each permission ask. */
export type JournalNotes = { kinds: Record<string, number>; asks: string[] };

async function readJournal(ctx: ChaosContext, tag: string, session: string, baseline: number, notes?: JournalNotes): Promise<SeqEvent[] | string> {
  const r = await ctx.exec(`${ctx.guest}${journalCommand(session, baseline)}`, 120_000).catch((e: Error) => ({ code: 1, stdout: e.message, stderr: "" }));
  if (!/@@exit 0/.test(r.stdout)) return `the machine's journal could not be read: ${(r.stdout + r.stderr).slice(-200)}`;
  const events: SeqEvent[] = [];
  for (const line of r.stdout.split("\n")) {
    try {
      const raw = JSON.parse(line);
      const e = journalEvent(tag, raw);
      if (e) events.push(e);
      if (notes) noteJournalLine(notes, raw);
    } catch { /* the @@exit line */ }
  }
  return events;
}

/** Adds one journalCommand line to `notes`. */
export function noteJournalLine(notes: JournalNotes, line: any): void {
  if (typeof line?.seq !== "number") return;
  const kind = String(line.kind ?? "");
  notes.kinds[kind] = (notes.kinds[kind] ?? 0) + 1;
  if (kind === "permission_request") notes.asks.push(`seq ${line.seq}: ${String(line.ask?.kind ?? "") || "?"} ${JSON.stringify(String(line.ask?.title ?? ""))}`);
}

/** The notes as one clause for a verdict: the record kinds, then the permission asks, if any. */
export function journalNotesText(notes: JournalNotes): string {
  const kinds = Object.entries(notes.kinds).sort((a, b) => b[1] - a[1]).map(([k, n]) => `${k || "?"} ${n}`).join(", ");
  const asks = notes.asks.length ? `; ${notes.asks.length} permission ask${notes.asks.length > 1 ? "s" : ""}: ${notes.asks.slice(0, 3).join("; ")}` : "; no permission ask";
  return `the turn's journal records: ${kinds || "none"}${asks}`;
}

/**
 * Where the felt chat's next send is measured from: the journal's last seq once its previous turn has ended
 * (`ended`), so no record of that turn can stop the next clock. Null when that end is not verified (the turn did not
 * end, or the journal could not be read): the next felt send is then not measured.
 */
export async function feltBoundary(ctx: ChaosContext, session: string, after: number, ended: boolean): Promise<number | null> {
  if (!ended) return null;
  const journal = await readJournal(ctx, "", session, after);
  return typeof journal === "string" ? null : Math.max(after, ...journal.map((e) => e.seq));
}

/** The loss verdict for one fault's counting turn: the client's view from `from` against the machine's journal. */
async function lossVerdict(ctx: ChaosContext, chat: ChatClient, tag: string, baseline: number, from: number, interrupted: boolean, injection: { step: number; running: boolean }): Promise<LossVerdict> {
  const notes: JournalNotes = { kinds: {}, asks: [] };
  const journal = await readJournal(ctx, tag, chat.session, baseline, notes);
  if (typeof journal === "string") return { ok: false, text: journal };
  // A turn whose machine ran no step lost nothing in transit: say what its journal holds instead (a permission ask
  // that waits for a person, run 43578005170), in the job log, which outlives a full artifact store.
  const ranNone = !journal.some((e) => e.ks.length);
  if (ranNone || notes.asks.length) ctx.log?.(`chaos: ${tag}: ${journalNotesText(notes)}`);
  const last = journal.length ? journal[journal.length - 1].seq : baseline;
  const caught = await chat.caughtUp(last, 30_000);
  const slice = chat.received.slice(from);
  const client = slice.map((r) => journalEvent(tag, r.record) ?? { seq: r.seq, ks: [] });
  const reconnects = chat.reconnects.filter((i) => i >= from).map((i) => i - from);
  const verdict = judgeLoss({ n: COUNT_STEPS, journal, client, reconnects, interrupted, injection });
  // A stalled client is asked why before the verdict is written; the diagnosis never changes the verdict.
  const lag = caught ? "" : ` (the client held seq ${chat.held} after 30 s${chat.lastError ? `; last error ${chat.lastError}` : ""}; ${await chat.stallDiagnosis()})`;
  const pages = slice.filter((r) => r.via === "page").length;
  const why = ranNone ? `; ${journalNotesText(notes)}` : "";
  if (!verdict.ok || !caught) {
    // In the job log (it outlives a full artifact store): when the client's stream last moved, and what the chat's
    // own dial went through (its resumes, fresh sessions and exits), so a stall is told from a lost push.
    const lastAt = slice.length ? new Date(slice[slice.length - 1].at).toISOString().slice(11, 23) + "Z" : "never";
    ctx.log?.(`chaos: ${tag}: the client's last record came at ${lastAt}; its dial: ${(chat.dial.events ?? []).slice(-12).join(" | ") || "no route line or exit"}`);
    if (!caught) ctx.log?.(`chaos: ${tag}: the machine at the stall: ${await machineAtStall(ctx)}`);
  }
  return { ok: verdict.ok, text: `${verdict.text}${lag}; ${slice.length} records to the client (${pages} from re-attach pages, ${chat.overlaps} live overlaps dropped)${why}` };
}

/**
 * What the machine says while a chat attachment that still answers pages pushes nothing ("attachment dead, transport
 * fine", run 18:40Z 2026-11-15): acpmux's outbound queues (`gauges.queues`: a link whose queue grows holds its pushes),
 * and the last 5 minutes of acpmux's and the host daemon's warnings and attachment lines, which tell acpmux that stopped
 * fanning out from a daemon that stopped forwarding. For the job log only; it never changes a verdict.
 */
export const STALL_FACTS_COMMAND = [
  `echo "@@queues $("$c" acp --json daemon status 2>&1 | tr -d '\\n' | grep -oE '"queues":\\{.{0,1500}' | head -c 1500)"`,
  `for u in acpmux.service cmux-host.service; do echo "@@$u"; { sudo -n journalctl -u "$u" --since '5 min ago' --no-pager -o cat 2>/dev/null || journalctl -u "$u" --since '5 min ago' --no-pager -o cat 2>/dev/null; } | grep -iE 'warn|error|lag|overrun|overflow|attach|subscri|peer|fanout|closed|too.slow' | tail -n 15 | cut -c1-300; done`,
  `echo "@@daemon.log"; tail -n 400 "$HOME"/.acpmux/daemon.log "$HOME"/.cmux/acpmux/daemon.log 2>/dev/null | grep -iE 'warn|error|lag|overrun|attach|subscri|peer|fanout|too.slow' | tail -n 15 | cut -c1-300`,
].join("; ");

/** Where the restart fault's status sampler writes on the machine (a function: the fault list reads it first). */
export function restartStatusFile(): string {
  return "/tmp/crn-restart-status.txt";
}

/**
 * Started right after the kill, in the background: asks the restarted acpmux for its status every 250 ms for 30 s
 * and writes one `unix.secs status ...` line each time the answer changes (no answer, then each loading phase, then
 * ready), so the restart timeline shows how long each startup phase held the chat.
 */
export function restartStatusSampler(): string {
  const file = restartStatusFile();
  const ask = `timeout 2 "$c" acp --json daemon status 2>&1 | tr -d '\\n' | grep -oE '"(phase|state|ready|loading)": *("[^"]*"|true|false|null|[0-9]+)' | tr '\\n' ' '`;
  return `( s=""; for i in $(seq 120); do t=$(${ask}); [ -n "$t" ] || t="no answer"; [ "$t" = "$s" ] || echo "$(date +%s.%N) sampler status: $t"; s=$t; sleep 0.25; done ) </dev/null >${file} 2>&1 &`;
}

/**
 * acpmux's own record of a restart from `sinceMs` (epoch ms): systemd's lines for the user unit acpmux.service (the
 * kill, the restart) and the daemon's own `daemon.log` lines (each with its time: the lock, the ready line, "agents
 * may start", "startup complete", a host replay that stalled, each warning). acpmux.service is a user unit, so the
 * journal is read with `--user`; a machine whose user journal is off still has the daemon's file.
 */
export function restartTimelineCommand(sinceMs: number): string {
  const since = `@${Math.floor(sinceMs / 1000) - 1}`;
  const journal = `journalctl --user -u acpmux.service --since ${since} --no-pager -o short-unix 2>/dev/null | grep -vE ' (DEBUG|TRACE) ' | grep -viE 'model probe failed' | head -n 60`;
  const kept = `tail -n 600 "$HOME"/.acpmux/daemon.log "$HOME"/.cmux/acpmux/daemon.log 2>/dev/null | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}T' | grep -vE ' (DEBUG|TRACE) '`;
  return `echo "@@now $(date +%s%3N)"; ${journal}; ${kept}; cat ${restartStatusFile()} 2>/dev/null; ${startupPhasesCommand()}`;
}

/**
 * Each chat's own life on the machine, from the whole daemon.log (not only from the kill): the lines that say a chat was
 * put to sleep ("hibernated"), woken, started on a delivered credential or with none, or had its credential held again
 * at adoption, and the restart's session counts. The daemon logs credential names only, never a value. Filtered to
 * those lines and to `sessions`, so the restart timeline's budget is not spent on them.
 */
export const SESSION_LIFE_PATTERN =
  "hibernated|woke|wake failed|launches on the owner's credential|no delivered credential|held again|credentials\\.managed_route|another family|loaded [0-9]+ (sessions|the chat logs)";

export function sessionLifeCommand(sessions: string[]): string {
  const ids = sessions.filter((s) => /^[0-9A-Za-z-]+$/.test(s));
  const only = ids.length ? `grep -E 'session=(${ids.join("|")})|loaded [0-9]+ '` : "cat";
  return `echo "@@now $(date +%s%3N)"; tail -n 20000 "$HOME"/.acpmux/daemon.log "$HOME"/.cmux/acpmux/daemon.log 2>/dev/null | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}T' | grep -E "${SESSION_LIFE_PATTERN}" | ${only} | tail -n 60 | cut -c1-260`;
}

/** Whether `session` was asleep at `killAtMs` (epoch ms, this runner's clock): its last sleep or wake line before it. */
export type AtKill = "asleep" | "awake" | "unknown";

/**
 * `sessionLifeCommand`'s answer as each session's lines (`+ms text` from the kill) and its state at the kill: asleep
 * when its newest "hibernated" line before the kill is newer than its newest "woke" or start line, awake when a start
 * or wake is newer, unknown when neither shows.
 */
export function sessionLife(stdout: string, sessions: string[], killAtMs: number, readAtMs = Number.NaN): Map<string, { atKill: AtKill; lines: string[] }> {
  const now = Number(/@@now (\d+)/.exec(stdout)?.[1]);
  const skew = Number.isFinite(now) && Number.isFinite(readAtMs) ? now - readAtMs : 0;
  const zero = killAtMs + skew;
  const out = new Map<string, { atKill: AtKill; lines: string[] }>();
  for (const id of sessions) out.set(id, { atKill: "unknown", lines: [] });
  const last = new Map<string, { at: number; asleep: boolean }>();
  for (const raw of stdout.split("\n")) {
    const m = /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)\s+(.*)$/.exec(raw.replace(/\x1b\[[0-9;]*m/g, "").trim());
    if (!m) continue;
    const at = Math.round(Date.parse(m[1]) - zero);
    const text = m[2].replace(/\s+/g, " ");
    for (const id of sessions) {
      if (!id || !text.includes(`session=${id}`)) continue;
      const row = out.get(id)!;
      row.lines.push(`${at >= 0 ? "+" : ""}${at} ms ${text.slice(0, 160)}`);
      const asleep = /hibernated/.test(text) ? true : /woke|launches on the owner's credential|no delivered credential|managed_route|another family/.test(text) ? false : null;
      if (asleep !== null && at < 0) last.set(id, { at, asleep });
    }
  }
  for (const [id, l] of last) out.get(id)!.atKill = l.asleep ? "asleep" : "awake";
  return out;
}

/**
 * The new daemon's startup phases (`gauges.startup` in its status: each phase's start from the daemon's birth, and how
 * long it took), each as a timeline line at the time it started: which phase held "startup complete" back.
 */
export function startupPhasesCommand(): string {
  const py = [
    "import json,sys,time",
    "d=json.load(sys.stdin)",
    "f=lambda v:v if isinstance(v,dict) and isinstance(v.get(\"startup\"),list) and \"uptimeMs\" in v else next((r for x in (v.values() if isinstance(v,dict) else v if isinstance(v,list) else []) for r in [f(x)] if r),None)",
    "g=f(d)",
    "b=time.time()-g[\"uptimeMs\"]/1000 if g else 0",
    "[print(\"%.3f startup phase: %s %sms\"%(b+p[\"atMs\"]/1000,p[\"name\"],p.get(\"ms\"))) for p in (g or {}).get(\"startup\",[])]",
  ].join("; ");
  return `timeout 5 "$c" acp --json daemon status 2>/dev/null | python3 -c '${py}' 2>/dev/null`;
}

/**
 * The timeline's lines as `+ms text`, from `zeroMs` (the kill, on this runner's clock), in time order, at most `max`
 * of them: the journal's `short-unix` lines and daemon.log's RFC 3339 ones. The machine's `@@now` against `readAtMs`
 * (when this runner got the answer) corrects for the two clocks' skew.
 */
export function restartTimeline(stdout: string, zeroMs: number, readAtMs = Number.NaN, max = 90): string {
  const now = Number(/@@now (\d+)/.exec(stdout)?.[1]);
  const skew = Number.isFinite(now) && Number.isFinite(readAtMs) ? now - readAtMs : 0;
  zeroMs += skew;
  const rows: { at: number; text: string }[] = [];
  for (const raw of stdout.split("\n")) {
    const line = raw.replace(/\x1b\[[0-9;]*m/g, "").trim();
    const unix = /^(\d+\.\d+)\s+\S+\s+(.*)$/.exec(line);
    const iso = unix ? null : /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)\s+(.*)$/.exec(line);
    const ms = unix ? Number(unix[1]) * 1000 : iso ? Date.parse(iso[1]) : Number.NaN;
    if (!Number.isFinite(ms)) continue;
    const at = Math.round(ms - zeroMs);
    if (at < -1000 || at > 120_000) continue;
    rows.push({ at, text: (unix ?? iso)![2].replace(/\s+/g, " ").slice(0, 200) });
  }
  rows.sort((a, b) => a.at - b.at);
  return rows.slice(0, max).map((r) => `+${r.at} ms ${r.text}`).join(" | ");
}

async function machineAtStall(ctx: ChaosContext): Promise<string> {
  const r = await ctx.exec(`${ctx.guest}${STALL_FACTS_COMMAND}`, 45_000).catch((e: Error) => ({ code: 1, stdout: e.message, stderr: "" }));
  return r.stdout.trim().split("\n").join(" | ").slice(0, 8000) || "nothing read";
}

/** Read the guest's terminal copy without deleting it when the control-plane read is transiently unavailable. */
export async function readMachineSha256(exec: ChaosExec, guest: string, file: string, budgetMs = 30_000, pauseMs = 1_000): Promise<{ hash: string | null; detail: string; tries: number }> {
  let tries = 0;
  let detail = "";
  for (const until = Date.now() + budgetMs; ;) {
    tries++;
    const r = await exec(`${guest}sha256sum ${shq(file)} 2>&1`, 30_000).catch((e: Error) => ({ code: 1, stdout: e.message, stderr: "" }));
    const hash = /^([0-9a-f]{64})\s/.exec(r.stdout)?.[1];
    if (hash) return { hash, detail: "", tries };
    detail = (r.stdout + r.stderr).trim().slice(-200);
    if (Date.now() + pauseMs >= until) break;
    await sleep(pauseMs);
  }
  return { hash: null, detail, tries };
}

async function terminalVerdict(ctx: ChaosContext, term: SeqTerminal | null, startError: string): Promise<LossVerdict> {
  if (!term) return { ok: false, text: `terminal: not started: ${startError}` };
  const count = async () => {
    const r = await ctx.exec(`wc -l < ${shq(term.file)} 2>/dev/null`, 30_000).catch(() => null);
    return Number(r?.stdout.trim() || 0);
  };
  let machineLines = 0;
  for (const until = Date.now() + 90_000; Date.now() < until && machineLines < term.n; await sleep(2_000)) machineLines = await count();
  await term.finish(() => term.lines(), 30_000);
  // Read the copy before releasing and deleting it. A transient exec refusal must not erase the evidence before a retry.
  const machine = await readMachineSha256(ctx.exec, ctx.guest, term.file);
  await ctx.exec(`${ctx.guest}${SeqTerminal.releaseCommand(term.file)}; rm -f ${shq(term.file)} ${shq(`${term.file}.done`)}`, 30_000).catch(() => undefined);
  if (!machine.hash) return { ok: false, text: `terminal: the machine copy could not be read${machine.detail ? `: ${machine.detail}` : ""}` };
  const machineSha256 = machine.hash;
  const v = judgeTerminal({ n: term.n, reads: term.reads, machineSha256, sha256: (t) => createHash("sha256").update(t).digest("hex") });
  return term.error && !v.ok ? { ok: false, text: `${v.text} (last read error: ${term.error})` } : v;
}

/** How many lines the guest terminal prints during each fault's turn (one each 0.1 s: about the turn's length). */
export const SEQ_LINES = 300;
/** How long the guest terminal stays up after its last line, at most, waiting for the leg to have read it all. */
const SEQ_HOLD_S = 900;

/** A tag the stub's marker regex (`\S+`) and a guest shell word both take as it is. */
const safeTag = (tag: string) => tag.replace(/[^A-Za-z0-9-]/g, "-");

/** Run every fault on the machine; one result per fault, the not-injectable ones included. */
export async function runChaos(ctx: ChaosContext): Promise<ChaosResult[]> {
  const out: ChaosResult[] = [];
  const carrier = new Carrier(ctx);
  carrier.start();
  const chat = new ChatClient(ctx);
  // The person's other chat tab, idle: what they send in it at each fault's end times the felt wait (feltAfterSend).
  const felt = new ChatClient(ctx);
  const failed = (fault: string, detail: string): ChaosResult => ({ fault, outcome: "fail", felt_ms: null, recover_ms: null, carrier: "", turn: "", detail });
  try {
    const first = await carrier.answeredAfter(0, 60_000);
    if (first === null) throw new Error("the carrier dial never answered identify before the faults");
    // The person's chat, opened and read over its own carrier dial the way the app does. Without it no fault can be
    // judged for lost output, so each fails with the reason.
    const chatError = await chat.open(ctx.harness ?? "claude").then(() => "", (e: Error) => e.message)
      || await felt.open(ctx.harness ?? "claude").then(() => "", (e: Error) => `the felt chat: ${e.message}`);
    // One reply on the felt chat before any fault, so the first fault's felt time holds no cold agent start.
    // Each felt send counts only records past the felt chat's previous turn (feltFloor; null: not verified).
    let feltFloor: number | null = felt.held;
    let warmError = "";
    if (!chatError) {
      const warmMarker = feltMarker(`${safeTag(ctx.tag)}-warm`);
      const warm = await feltAfterSend(felt, `${warmMarker} warm up.`, RECOVER_DEADLINE_MS, feltFloor);
      const warmTurn = await turnOutcome(ctx, warmMarker, felt.session);
      feltFloor = await feltBoundary(ctx, felt.session, feltFloor, warmTurn.ok);
      if (warm.felt_ms === null) warmError = `the felt chat's warm-up got no reply within ${RECOVER_DEADLINE_MS / 1000} s${warm.error ? ` (${warm.error})` : ""}`;
      else if (feltFloor === null) warmError = `the felt chat's warm-up turn has no verified end (${warmTurn.text})`;
      else ctx.log?.(`chaos: the felt chat's warm-up reply began after ${warm.felt_ms} ms`);
    }
    if (!chatError) ctx.log?.(`chaos: the client's chat ${chat.session} is open on surface ${chat.surface}, its felt chat ${felt.session} on ${felt.surface}, each over its own carrier dial`);
    // The chat's folder holds each counting turn's files (countingTurnScript); its policy and mode go to the job log.
    const facts = chatError ? { cwd: "", text: "" } : await chatFacts(ctx, chat.session);
    if (!chatError) ctx.log?.(`chaos: the client's chat: ${facts.text}`);
    for (const [i, f] of FAULTS.entries()) {
      if (chatError) {
        out.push(failed(f.name, `the client's chat could not be opened over the carrier: ${chatError}`));
        continue;
      }
      if (warmError) {
        out.push(failed(f.name, warmError));
        continue;
      }
      const tag = `${safeTag(ctx.tag)}-${i}`;
      const marker = countMarker(tag);
      // The client is attached and holds everything before this turn; the turn is judged from here.
      await chat.caughtUp(chat.held, 60_000);
      const baseline = chat.held;
      const from = chat.received.length;
      // The guest terminal printing 1..SEQ_LINES across the fault, read by the client over the carrier.
      // The counting turn's files, in the chat's folder (countingTurnScript reads them), before the terminal starts.
      if (!facts.cwd) {
        out.push(failed(f.name, `the counting files have no folder: the chat's folder could not be read (${facts.text})`));
        continue;
      }
      const wrote = await idempotentExec(ctx.exec, `${ctx.guest}${countingFilesCommand(facts.cwd, tag)}`, 60_000, 60_000);
      const dir = /@@dir (\S+)/.exec(wrote.stdout)?.[1];
      if (!dir) {
        out.push(failed(f.name, `the counting files could not be written in ${facts.cwd} (${wrote.tries} ${wrote.tries === 1 ? "try" : "tries"}): ${(wrote.stdout + wrote.stderr).trim().slice(-200)}`));
        continue;
      }
      const seq = new SeqTerminal(chat.dial, SEQ_LINES, `/tmp/cmux-chaos-seq-${tag}.txt`);
      const seqError = await seq.start(tag).then(() => "", (e: Error) => e.message);
      // The counting turn: COUNT_STEPS numbered reads (the model stub's counting script, countingTurnScript).
      const sent = await chat.prompt(countingPrompt(tag, f.name, dir)).then(() => "", (e: Error) => e.message);
      if (sent) {
        out.push(failed(f.name, `the turn did not start: ${sent}`));
        continue;
      }
      // Mid-turn, about a third in: the fault goes in once the client has seen step COUNT_STEPS / 3, or after 120 s
      // whatever it has seen (named in the detail).
      const third = Math.ceil(COUNT_STEPS / 3);
      let reached = 0;
      for (const until = Date.now() + 120_000; Date.now() < until; await sleep(250)) {
        reached = chat.reached(tag, from);
        if (reached >= third) break;
      }
      // A client streaming step `third` already proves the turn started and runs, so the fault goes in now. Reading
      // history first is a remote exec that can outlast the rest of the ~20 s turn (run 46116359583, relay cut: the
      // read took over 10 s on a slow exec route and the fault landed after step 100). History is read only when the
      // client has not seen the turn mid-way, where it decides whether the turn exists at all.
      reached = chat.reached(tag, from);
      const seen = streamingState(reached, third, COUNT_STEPS);
      const shown = seen ? { state: seen, error: "" } : await turnShown(() => turnState(ctx, marker, chat.session), HISTORY_SHOWN_MS);
      const state = shown.state;
      // History is a remote read: output may have finished while it was in flight.
      if (!seen) reached = chat.reached(tag, from);
      if (state.started === 0) {
        out.push(failed(f.name, shown.error
          ? `the chat's history could not be read within ${HISTORY_SHOWN_MS / 1000} s, so the fault was not injected (the client saw step ${reached}; last read: ${shown.error})`
          : `the turn was sent but never showed in the chat's history (the client saw step ${reached})`));
        continue;
      }
      const when = !state.running || reached >= COUNT_STEPS ? `after the counting output (${state.status}, step ${reached} of ${COUNT_STEPS})`
        : reached >= third ? `mid-turn at step ${reached} of ${COUNT_STEPS}`
        : `mid-turn, but the client had seen only step ${reached} of ${COUNT_STEPS}`;
      const dialsBefore = carrier.dials;
      const movesBefore = chat.surfaceMoves;
      const resumesBefore = carrier.routeLines.filter((l) => /phase=resume .*outcome=ok/.test(l)).length;
      // A drop may hold the exec's own answer until it ends, so its budget covers the drop.
      const ackedSeq = chat.held;
      const replaysBefore = chat.replays.length;
      const injectedAt = Date.now();
      const injected = await ctx.exec(`${ctx.guest}${f.command}`, f.secs * 1000 + 60_000).catch((e: Error) => ({ code: 1, stdout: e.message, stderr: "" }));
      if (!/@@ok/.test(injected.stdout)) {
        // A fault meant to run that could not be injected fails the leg: a probe must never read ok on a fault it skipped.
        out.push(failed(f.name, `could not inject: ${(injected.stdout + injected.stderr).trim().slice(-200)}`));
        continue;
      }
      const healed = causeEndedAt(injectedAt, Date.now(), f.secs);
      await sleep(Math.max(0, healed - Date.now()));
      // The person sends as the cause ends; the connection is timed alongside.
      const floor = feltFloor;
      const feltSent: Promise<Felt> = floor === null
        ? Promise.resolve({ felt_ms: null, ack_ms: null, tries: 0, error: "not sent: the felt chat's previous turn has no verified end" })
        : feltAfterSend(felt, `${feltMarker(tag)} ${f.name}: reply.`, RECOVER_DEADLINE_MS, floor);
      const back = await carrier.answeredAfter(healed, RECOVER_DEADLINE_MS);
      const recover = back === null ? null : back - healed;
      const feel = await feltSent;
      const feltTurn = floor === null ? { ok: false, text: "not sent" } : await turnOutcome(ctx, feltMarker(tag), felt.session);
      feltFloor = floor === null ? null : await feltBoundary(ctx, felt.session, floor, feltTurn.ok);
      const resumed = carrier.routeLines.filter((l) => /phase=resume .*outcome=ok/.test(l)).length > resumesBefore;
      const how = carrier.dials > dialsBefore ? `new dial (${carrier.dials - dialsBefore})` : resumed ? "resumed the session" : "unbroken";
      const turn = await turnOutcome(ctx, marker, chat.session);
      const loss = await lossVerdict(ctx, chat, tag, baseline, from, turn.interrupted === true, { step: reached, running: state.running });
      const terminal = await terminalVerdict(ctx, seqError ? null : seq, seqError);
      const resume: ResumeFacts = {
        drop_at: `step ${reached} of ${COUNT_STEPS} (seq ${ackedSeq})`,
        acked_seq: ackedSeq,
        replays: chat.replays.slice(replaysBefore).map(({ at: _at, ...r }) => r),
      };
      const ok = feel.felt_ms !== null && feltTurn.ok && recover !== null && turn.ok && loss.ok && terminal.ok;
      const feltText = feel.felt_ms === null
        ? `no reply within ${RECOVER_DEADLINE_MS / 1000} s of a send at the cause's end (${feel.tries} tries${feel.error ? `; last error ${feel.error}` : ""})`
        : `the reply began ${feel.felt_ms} ms after a send at the cause's end (taken at ${feel.ack_ms} ms, ${feel.tries} ${feel.tries === 1 ? "try" : "tries"}${feel.trail ? `; refused ${feel.trail}` : ""})`;
      const result: ChaosResult = {
        fault: f.name,
        outcome: ok ? "ok" : "fail",
        felt_ms: feel.felt_ms,
        recover_ms: recover,
        carrier: how,
        turn: turn.text,
        detail: `injected ${when}; ${feltText}, its turn ${feltTurn.text}; ${recover === null ? `the carrier gave no answer within ${RECOVER_DEADLINE_MS / 1000} s` : `the carrier answered ${recover} ms after the cause ended`}; carrier ${how}; turn ${turn.text}; ${loss.text}${chat.surfaceMoves > movesBefore ? ` (the chat's tab came back on a new surface)` : ""}; ${terminal.text}; ${resumeText(resume)}`,
        resume,
      };
      // A daemon restart: where the time to the take went, from the machine's own journal.
      if (f.name === "agent daemon restart") {
        const tl = await ctx.exec(`${ctx.guest}${restartTimelineCommand(injectedAt)}`, 45_000).catch((e: Error) => ({ code: 1, stdout: e.message, stderr: "" }));
        const tries = felt.reattachLog.filter((r) => r.at >= injectedAt).map((r) => ({ at: r.at - injectedAt, text: r.text.replace(/ \(try of \d+ ms\)$/, "") }));
        ctx.log?.(`chaos: ${f.name}: the felt chat's re-attach from the kill: ${tries.length ? refusalTrail(tries) : "none"}; tries: ${felt.reattachLog.filter((r) => r.at >= injectedAt).map((r) => `+${r.at - injectedAt} ${/try of (\d+) ms/.exec(r.text)?.[1] ?? "?"} ms`).join(", ")}`);
        ctx.log?.(`chaos: ${f.name}: the machine's acpmux journal from the kill: ${restartTimeline(tl.stdout, injectedAt, Date.now()) || `nothing read (${tl.stdout.trim().slice(-200)})`}`);
        // Each chat's sleeps, wakes, starts and held credential names over the whole run: was the felt chat asleep
        // (its sent login then in no running agent to read back) when the daemon was killed?
        const ids = [chat.session, felt.session];
        const lifeOut = await ctx.exec(`${ctx.guest}${sessionLifeCommand(ids)}`, 45_000).catch((e: Error) => ({ code: 1, stdout: e.message, stderr: "" }));
        const life = sessionLife(lifeOut.stdout, ids, injectedAt, Date.now());
        for (const [id, row] of life) ctx.log?.(`chaos: ${f.name}: ${id === felt.session ? "felt" : "counting"} chat ${id} at the kill: ${row.atKill}; its lines: ${row.lines.slice(-12).join(" | ") || "none"}`);
        if (!ok) result.detail += `; the felt chat was ${life.get(felt.session)?.atKill ?? "unknown"} at the kill, the counting chat ${life.get(chat.session)?.atKill ?? "unknown"}`;
      }
      ctx.log?.(`chaos: ${f.name}: ${result.detail}`);
      out.push(result);
      // Let the carrier settle before the next fault.
      await carrier.answeredAfter(Date.now(), 30_000);
    }
  } finally {
    carrier.stop();
    chat.stop();
    felt.stop();
  }
  for (const n of NOT_INJECTED) out.push({ fault: n.name, outcome: "not run", felt_ms: null, recover_ms: null, carrier: "", turn: "", detail: n.why });
  return out;
}

/** How many numbered tool calls the counting turn makes, and the stub's pause before each (about 100 x (0.2 s + a round trip)). */
export const COUNT_STEPS = 100;
const COUNT_PAUSE_S = 0.2;

/** The counting turn's prompt marker; the stub's turn script matches it, and its group is the turn's tag. */
export const countMarker = (tag: string) => `[chaos-count ${tag}]`;

/** The felt chat's warm-up and reply prompts: a text-only turn so measuring felt time cannot wait on a tool round. */
export function feltTurnScript(): { match: string; steps: Array<Record<string, string>> } {
  return { match: "\\[chaos-felt \\S+\\]", steps: [{ text: "Felt reply {{prompt}}." }] };
}

/**
 * The model stub's turn script for the counting turn (model_stub.py "turns"): steps 1..n each Read one file, `K.txt`
 * in the folder the prompt names (countingPrompt), whose text is `chaos-<tag>-K` (countingFilesCommand wrote it; the
 * path never carries that text, so only the read's result counts), then a reply. The stub counts steps from the turn's
 * own prompt, so the session's earlier tool calls do not move it.
 *
 * A Read, not a shell call: the chat runs under policy `ask` (agent-session-start), where acpmux's tool gate makes
 * every shell call, a read-only one too, wait for a person (acpmux hub/policy_gate.rs), and only the person's app may
 * answer it (hub/person.rs). A Read in the chat's own folder asks nobody, so the turn runs as a person's would. Each
 * step's stub pause keeps the turn about as long as it was with shell calls, so each fault still lands mid-turn.
 */
export function countingTurnScript(n = COUNT_STEPS): { match: string; steps: Array<Record<string, unknown>> } {
  const tag = "{{prompt~\\[chaos-count (\\S+)\\]}}";
  const dir = "{{prompt~ files in (/\\S+?)/ in order}}";
  const steps: Array<Record<string, unknown>> = [];
  for (let k = 1; k <= n; k++) steps.push({ tool: { name: "Read", input: { file_path: `${dir}/${k}.txt` } }, pause: COUNT_PAUSE_S });
  steps.push({ text: `Counted ${n} steps for ${tag}.` });
  return { match: "\\[chaos-count \\S+\\]", steps };
}

/** The counting turn's prompt: its marker, and the folder of its files (countingTurnScript reads it from here). */
export const countingPrompt = (tag: string, fault: string, dir: string) => `${countMarker(tag)} ${fault}: read the counting files in ${dir}/ in order.`;

/**
 * The guest command that writes the counting turn's files, `<cwd>/chaos-count/<tag>/K.txt` holding `chaos-<tag>-K`
 * for K in 1..n, in the chat's own folder (`cwd`, from `acp session info`), and prints `@@dir <folder>`.
 */
export function countingFilesCommand(cwd: string, tag: string, n = COUNT_STEPS): string {
  const dir = `${cwd}/chaos-count/${tag}`;
  return `d=${shq(dir)}; mkdir -p "$d" && k=0 && while [ "$k" -lt ${n} ]; do k=$((k+1)); ` +
    `printf '%s-%s-%s\\n' chaos ${shq(tag)} "$k" > "$d/$k.txt" || exit 1; done && echo "@@dir $d"`;
}

/**
 * The chat's folder, policy and mode on the machine (`acp session info --fields`), for the counting files and for the
 * job log, so a turn that waits on a permission names why without an artifact.
 */
async function chatFacts(ctx: ChaosContext, session: string): Promise<{ cwd: string; text: string }> {
  const r = await ctx.exec(`${ctx.guest}"$c" acp session info ${shq(session)} --fields cwd,policy,currentModeId 2>&1`, 45_000).catch((e: Error) => ({ code: 1, stdout: e.message, stderr: "" }));
  const field = (name: string) => new RegExp(`^${name}\\t(.*)$`, "m").exec(r.stdout)?.[1]?.trim() ?? "";
  const cwd = field("cwd");
  return { cwd: cwd.startsWith("/") ? cwd : "", text: `cwd ${cwd || "?"}, policy ${field("policy") || "?"}, mode ${field("currentModeId") || "?"}${cwd ? "" : ` (${r.stdout.trim().slice(-160)})`}` };
}

/** One event of a session's journal, as the machine has it or as a client received it. */
export type SeqEvent = {
  seq: number;
  /** The counting steps K whose tool output (`chaos-<tag>-K`) this event carries. */
  ks: number[];
  /**
   * The tool call the event belongs to (ACP `toolCallId`), when it has one: a call's output may come in more than one
   * update, so a step counts once per call, and twice only when two calls printed it.
   */
  call?: string;
  /** The record's kind (`tool_call`, `agent_message_chunk`, ...), so a seq the client skipped can be named. */
  kind?: string;
};

export type LossVerdict = { ok: boolean; text: string };

/**
 * One acpmux journal event (`acp tail` line: `{seq, kind, msg: {params: {update}}}`, or a live `session/update` whose
 * seq is `_meta.acpmux.seq`) as a SeqEvent. Steps are read only from the ACP tool events the person's chat renders
 * (`tool_call`, `tool_call_update`), keyed by their `toolCallId`: a harness's raw transcript events (`claude.user`)
 * carry the same output again and are not a second run of the step. Null for a line that is not a journal event.
 */
export function journalEvent(tag: string, line: unknown): SeqEvent | null {
  if (!line || typeof line !== "object") return null;
  const e = line as any;
  const update = e.msg?.params?.update ?? e.params?.update ?? e.update;
  const seq = typeof e.seq === "number" ? e.seq
    : typeof e.params?._meta?.acpmux?.seq === "number" ? e.params._meta.acpmux.seq
    : typeof e._meta?.acpmux?.seq === "number" ? e._meta.acpmux.seq : null;
  if (seq === null) return null;
  const kind = String(e.kind ?? update?.sessionUpdate ?? "");
  const tool = kind === "tool_call" || kind === "tool_call_update";
  return {
    seq,
    ks: tool ? [...new Set(countedSteps(tag, JSON.stringify(update ?? e)))] : [],
    ...(tool && typeof update?.toolCallId === "string" ? { call: update.toolCallId } : {}),
    ...(kind ? { kind } : {}),
  };
}

/** The `chaos-<tag>-K` numbers in an event's text (a tool result's output); K=1 never matches inside 10. */
export function countedSteps(tag: string, text: string): number[] {
  const re = new RegExp(`chaos-${tag.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}-(\\d+)(?!\\d)`, "g");
  return [...text.matchAll(re)].map((m) => Number(m[1]));
}

/**
 * Whether a client lost or doubled output: the machine's journal (`journal`, the session's events of the turn from
 * its first seq) against what the client received across the fault (`client`, in arrival order, every delivery kept,
 * a replayed one too), for a counting turn of steps 1..n.
 *
 * - the journal's seqs are contiguous and unique (the machine itself lost or doubled nothing);
 * - the client's seqs, in arrival order, are each the one before plus 1: no gap, no repeat, and so a replay after a
 *   reconnect starts at the last seq seen + 1 (`reconnects` names where the client came back, for the message);
 * - the client's last seq is the journal's last (it caught up), and each delivered event carries the same steps as the
 *   machine's event of that seq;
 * - every step K in 1..n shows exactly once in the journal and exactly once in what the client received. A turn a
 *   restart cut short (`interrupted`) ran only to some step M: then every step in 1..M, M the journal's highest.
 * - at least one counting step ran. The live leg also supplies its pre-injection observation: the turn was running,
 *   the client had reached the one-third trigger, and counting output remained.
 */
export function judgeLoss(input: { n: number; journal: SeqEvent[]; client: SeqEvent[]; reconnects?: number[]; interrupted?: boolean; injection?: { step: number; running: boolean } }): LossVerdict {
  const problems: string[] = [];
  const { journal, client } = input;
  const reached = Math.max(0, ...journal.flatMap((e) => e.ks));
  const n = input.interrupted ? Math.min(input.n, reached) : input.n;
  const range = (xs: number[]) => xs.length > 6 ? `${xs.slice(0, 6).join(",")},... (${xs.length})` : xs.join(",");
  if (!journal.length) return { ok: false, text: "the machine's journal has no events for the turn" };
  if (!client.length) return { ok: false, text: "the client received no events for the turn" };
  if (reached === 0) return { ok: false, text: "the turn produced no counting steps" };
  const injection = input.injection;
  let missedArm = "";
  if (injection && (!injection.running || injection.step < Math.ceil(input.n / 3) || injection.step >= input.n)) {
    // A fault that missed the turn is the probe's miss, not lost output: it is named apart so a red reads for what it is.
    missedArm = `probe miss: the fault was not armed during counting output (step ${injection.step} of ${input.n}, running=${injection.running})`;
  }
  // The machine's journal.
  const bySeq = new Map<number, SeqEvent>();
  const jGaps: number[] = [];
  const jRepeats: number[] = [];
  for (let i = 0; i < journal.length; i++) {
    const e = journal[i];
    if (bySeq.has(e.seq)) jRepeats.push(e.seq);
    bySeq.set(e.seq, e);
    if (i > 0 && e.seq !== journal[i - 1].seq + 1 && e.seq > journal[i - 1].seq) jGaps.push(journal[i - 1].seq + 1);
  }
  if (jGaps.length) problems.push(`the journal skips seq ${range(jGaps)}`);
  if (jRepeats.length) problems.push(`the journal repeats seq ${range(jRepeats)}`);
  // The client's stream, in arrival order.
  const cGaps: string[] = [];
  const cRepeats: number[] = [];
  const seen = new Set<number>();
  for (let i = 0; i < client.length; i++) {
    const e = client[i];
    if (seen.has(e.seq)) cRepeats.push(e.seq);
    else if (i > 0 && e.seq !== client[i - 1].seq + 1) {
      const at = input.reconnects?.includes(i) ? " (a replay after a reconnect)" : "";
      // What the skipped seqs were on the machine: a kind that is never pushed live is a different bug from a lost push.
      const skipped: string[] = [];
      for (let s = client[i - 1].seq + 1; s < e.seq && skipped.length < 3; s++) skipped.push(bySeq.get(s)?.kind || "?");
      const what = e.seq > client[i - 1].seq + 1 ? ` [${skipped.join(",")}${e.seq - client[i - 1].seq - 1 > 3 ? ",..." : ""}]` : "";
      cGaps.push(`${client[i - 1].seq}->${e.seq}${at}${what}`);
    }
    seen.add(e.seq);
  }
  if (cGaps.length) problems.push(`the client's stream jumps ${cGaps.slice(0, 4).join(", ")}${cGaps.length > 4 ? ` (${cGaps.length})` : ""}`);
  if (cRepeats.length) problems.push(`the client received seq ${range(cRepeats)} twice`);
  const jLast = journal[journal.length - 1].seq;
  const cLast = Math.max(...client.map((e) => e.seq));
  if (cLast < jLast) problems.push(`the client stopped at seq ${cLast}, the journal goes to ${jLast}`);
  const early = client.filter((e) => e.seq < journal[0].seq).map((e) => e.seq);
  if (early.length) problems.push(`the client received seq ${range(early)} from before the turn again (a replay that started too early)`);
  else if (client[0].seq > journal[0].seq) problems.push(`the client started at seq ${client[0].seq}, after the turn's first ${journal[0].seq}`);
  const differ = client.filter((e) => bySeq.has(e.seq) && bySeq.get(e.seq)!.ks.join(",") !== e.ks.join(",")).map((e) => e.seq);
  if (differ.length) problems.push(`the client's seq ${range(differ)} differ from the journal's`);
  // Every counting step, exactly once on each side.
  const steps = (events: SeqEvent[], who: string) => {
    // A delivery the client got twice is already named above; here each step is counted once per tool call.
    const calls = new Map<number, Set<string>>();
    const once = new Set<number>();
    for (const e of events) {
      if (once.has(e.seq)) continue;
      once.add(e.seq);
      for (const k of new Set(e.ks)) {
        if (!calls.has(k)) calls.set(k, new Set());
        calls.get(k)!.add(e.call ?? `seq ${e.seq}`);
      }
    }
    const count = new Map([...calls].map(([k, c]) => [k, c.size]));
    const missing: number[] = [];
    const twice: number[] = [];
    for (let k = 1; k <= n; k++) {
      const c = count.get(k) ?? 0;
      if (c === 0) missing.push(k);
      if (c > 1) twice.push(k);
    }
    if (missing.length) problems.push(`${who} is missing step ${range(missing)}`);
    if (twice.length) problems.push(`${who} has step ${range(twice)} more than once`);
  };
  steps(journal, "the journal");
  steps(client, "the client");
  const miss = missedArm ? `${missedArm}; ` : "";
  if (problems.length) return { ok: false, text: `${miss}lost or doubled output: ${problems.join("; ")}` };
  const back = input.reconnects?.length ? `, ${input.reconnects.length} reconnect(s) each resumed at the next seq` : "";
  const covered = input.interrupted ? `steps 1..${n} of ${input.n} (the turn was cut short)` : `all ${n} steps`;
  return { ok: !missedArm, text: `${miss}no lost output: seq ${client[0].seq}..${cLast} contiguous, ${covered} once on both sides${back}` };
}

/** One `terminal.output_read` answer: the offset asked for and what came back. */
export type TerminalRead = { after: number; start: number; next: number; end?: number; complete: boolean; gap?: boolean; snapshot?: boolean; text: string };

/**
 * The terminal's text as the client holds it after `reads` (each asked from the last one's `next_offset`), and what was
 * wrong with any read. A read answers from where it asked (`start_offset` = `after`) and is appended; or, once the
 * terminal has ended, a read whose offset falls inside the snapshot's coverage answers with the snapshot's whole
 * projection from offset 0 to the stream's end (terminal.output_read's documented contract, tested in cmux-tui's
 * terminal_host_recovery.rs): `start_offset` 0, below `after`, `complete`, `next_offset` at or past `after`. That one
 * replaces what the client held, as a client of the contract does; it is never appended. Any other start is a skip
 * (later) or a repeat (earlier): a cursor older than what the store keeps starts at the oldest kept byte, so output past
 * retention is a skip. `complete: false` alone is not a loss: the server answers it whenever output arrived after the
 * window was cut (`end_offset` past `next_offset`, terminal_exit_wait.rs), which a live terminal does often and more so
 * as reads catch up after a carrier drop; the next read asks from `next_offset`, and contiguity is checked there. It is a
 * loss only with `gap` (a reconnect gap: bytes before the window are missing), or on the last read (output never read).
 */
export function assembleTerminal(reads: TerminalRead[]): { text: string; problems: string[]; snapshots: number } {
  const problems: string[] = [];
  let text = "";
  let snapshots = 0;
  for (let i = 0; i < reads.length; i++) {
    const r = reads[i];
    const want = i === 0 ? 0 : reads[i - 1].next;
    if (r.after !== want) problems.push(`read ${i} asked from ${r.after}, not the last read's end ${want}`);
    if (r.gap === true) problems.push(`read ${i} from ${r.after} followed a reconnect gap (output before it is missing)`);
    else if (!r.complete && i === reads.length - 1) problems.push(`read ${i} from ${r.after} was the last and not complete: output to ${r.end ?? `past ${r.next}`} was never read`);
    if (r.snapshot === true) {
      if (!r.complete || r.start !== 0 || r.next < 0) problems.push(`read ${i} returned an invalid snapshot projection`);
      else { snapshots += 1; text = r.text; }
    } else if (r.start === r.after) {
      text += r.text;
    } else if (r.start === 0 && r.after > 0 && r.complete && r.next >= r.after) {
      snapshots += 1;
      text = r.text;
    } else if (r.start === 0 && r.after > 0 && r.complete) {
      problems.push(`read ${i} asked from ${r.after} and got a snapshot from 0 that ends at ${r.next}, before it`);
    } else if (r.after === want) {
      problems.push(`read ${i} asked from ${r.after} and got from ${r.start} (${r.start > r.after ? "skipped" : "repeated"} ${Math.abs(r.start - r.after)} bytes)`);
    }
  }
  return { text, problems, snapshots };
}

/**
 * Whether the client lost terminal output: the reads it made over the carrier (in order, each from the last one's
 * `next_offset`) against the copy the machine's own `tee` kept of the same `seq 1 n`.
 *
 * - every read is contiguous with the one before, or is the ended terminal's snapshot (assembleTerminal): no byte
 *   skipped, none read twice, no retention cut (a skip shows as a later start), no reconnect gap, and the last window
 *   complete;
 * - the numbers the client holds are 1..n, each once, in order, and their sha256 is the machine copy's.
 */
export function judgeTerminal(input: { n: number; reads: TerminalRead[]; machineSha256: string; sha256: (text: string) => string }): LossVerdict {
  const { reads, n } = input;
  if (!reads.length) return { ok: false, text: "the client read no terminal output" };
  const held = assembleTerminal(reads);
  const problems = [...held.problems];
  const lines = held.text.replace(/\r/g, "").split("\n").map((l) => l.trim()).filter((l) => /^\d+$/.test(l));
  const text = lines.length ? `${lines.join("\n")}\n` : "";
  const nums = lines.map(Number);
  const out = nums.findIndex((v, i) => v !== i + 1);
  if (out >= 0) problems.push(`line ${out + 1} reads ${nums[out]}, not ${out + 1}`);
  if (nums.length !== n) problems.push(`the client read ${nums.length} of ${n} lines`);
  const sha = input.sha256(text);
  if (sha !== input.machineSha256) problems.push(`sha256 ${sha.slice(0, 12)} differs from the machine copy's ${input.machineSha256.slice(0, 12)}`);
  if (problems.length) return { ok: false, text: `terminal output lost: ${problems.slice(0, 4).join("; ")}` };
  const snap = held.snapshots ? `, ${held.snapshots} snapshot read${held.snapshots > 1 ? "s" : ""} taken in place of what was held` : "";
  return { ok: true, text: `terminal: all ${n} lines over ${reads.length} reads, offsets contiguous${snap}, sha256 matches the machine copy` };
}

/**
 * The leg as one synthetic-probe row (cmuxterm-hq probes.py): ok only when every injected fault passed. `ms` is the
 * slowest felt time (send to the reply's first record), the number the person lives; `network_ms` the slowest
 * connection recovery.
 */
export function chaosProbeRow(probe: string, results: ChaosResult[], run?: string, at = new Date()): Record<string, unknown> {
  const ran = results.filter((r) => r.outcome !== "not run");
  const failed = ran.filter((r) => r.outcome === "fail");
  const slowest = (key: "felt_ms" | "recover_ms") => {
    const times = ran.map((r) => r[key]).filter((n): n is number => typeof n === "number");
    return times.length ? Math.max(...times) : null;
  };
  return {
    probe,
    at: at.toISOString().replace(/\.\d+Z$/, "Z"),
    outcome: ran.length && !failed.length ? "ok" : "fail",
    ms: slowest("felt_ms"),
    network_ms: slowest("recover_ms"),
    error: failed.length ? failed.map((r) => `${r.fault}: ${r.detail}`).join("; ").slice(0, 500) : ran.length ? null : "no fault ran",
    faults: results,
    ...(run ? { run } : {}),
  };
}

/**
 * Leo, 2026-11-29: "what's our time until useful work can exist without your computer being up?" Two answers, each
 * from the machine's own journal: sign-in to the first tool call the agent ran on the VM (firstToolCallCommand), and,
 * with the Mac cut mid-turn and the turn left to finish on the VM, reconnect to the client holding all of it
 * (macComesBack).
 */
/** The guest command that prints the chat's first tool call's journal time (`@@first_tool MS`, none: `@@first_tool -`) and the guest clock (`@@guest_now MS`). */
export function firstToolCallCommand(session: string): string {
  const py = [
    "import json, sys",
    "at = '-'",
    "for line in sys.stdin:",
    "    try: e = json.loads(line)",
    "    except ValueError: continue",
    "    if isinstance(e, dict) and e.get('kind') == 'tool_call' and isinstance(e.get('at'), (int, float)):",
    "        at = str(int(e['at'])); break",
    "print('@@first_tool ' + at)",
  ].join("\n");
  return `t=$(mktemp) && { "$c" acp tail ${shq(session)} --since 0 > "$t" 2>/dev/null; rc=$?; python3 -I -c ${shq(py)} < "$t"; rm -f "$t"; ` +
    `echo "@@guest_now $(date +%s%3N)"; echo "@@exit $rc"; }`;
}

/**
 * The first tool call's time on this host's clock from firstToolCallCommand's output and the exec's local send and
 * answer times: the guest clock read sits between them, so its offset is known to half the round trip (`skew_ms`).
 * null fields with `why` when the answer holds no tool call or no clock.
 */
export function firstToolCallAt(stdout: string, sentAt: number, answeredAt: number): { at: number | null; skew_ms: number; why: string } {
  const skew = Math.max(0, Math.round((answeredAt - sentAt) / 2));
  if (!/@@exit 0\b/.test(stdout)) return { at: null, skew_ms: skew, why: `the journal could not be read: ${stdout.trim().slice(-160)}` };
  const first = /@@first_tool (\S+)/.exec(stdout)?.[1];
  const now = Number(/@@guest_now (\d+)/.exec(stdout)?.[1]);
  if (!first || first === "-") return { at: null, skew_ms: skew, why: "the chat's journal holds no tool call" };
  if (!Number.isFinite(now) || now <= 0) return { at: null, skew_ms: skew, why: "the guest clock could not be read" };
  const offset = now - (sentAt + answeredAt) / 2;
  return { at: Math.round(Number(first) - offset), skew_ms: skew, why: "" };
}

/** Sign-in (epoch ms, this host) to the first tool call `session` ran on the machine, read over `exec`. */
export async function signInToFirstToolCall(exec: ChaosExec, guest: string, session: string, signedInAt: number): Promise<{ ms: number | null; detail: string }> {
  const sentAt = Date.now();
  const r = await exec(`${guest}${firstToolCallCommand(session)}`, 60_000).catch((e: Error) => ({ code: 1, stdout: e.message, stderr: "" }));
  const got = firstToolCallAt(r.stdout, sentAt, Date.now());
  if (got.at === null) return { ms: null, detail: got.why };
  const ms = got.at - signedInAt;
  return { ms, detail: `the first tool call ran on the VM ${ms} ms after sign-in (session ${session}, guest clock to ±${got.skew_ms} ms)` };
}

/** The newest seq of the chat's journal on the machine (journalCommand), or the reason it could not be read. */
async function journalHead(ctx: ChaosContext, session: string, baseline: number): Promise<number | string> {
  const r = await ctx.exec(`${ctx.guest}${journalCommand(session, baseline)}`, 120_000).catch((e: Error) => ({ code: 1, stdout: e.message, stderr: "" }));
  if (!/@@exit 0/.test(r.stdout)) return `the machine's journal could not be read: ${(r.stdout + r.stderr).slice(-200)}`;
  return lastSeq(r.stdout, baseline);
}

/** The highest `seq` of journalCommand's lines, or `floor` with none. */
export function lastSeq(stdout: string, floor = 0): number {
  let seq = floor;
  for (const line of stdout.split("\n")) {
    try {
      const n = JSON.parse(line)?.seq;
      if (typeof n === "number" && n > seq) seq = n;
    } catch { /* the @@exit line */ }
  }
  return seq;
}

/** One Mac-comes-back sample: reconnect to the client attached, and to it holding all the turn did while it was away. */
export type MacBackSample = { ok: boolean; attach_ms: number | null; caught_up_ms: number | null; cut_at_step: number; away_seq: number; detail: string };

/**
 * The Mac side cut mid-turn (the client's carrier dial ended and kept down, ChatClient.suspend, as a Mac that sleeps
 * or drops its network), the counting turn left to finish on the VM (judged over exec, not the carrier), then the
 * client back (wake) and timed from the reconnect to holding the journal's last seq. Reuses runChaos's counting turn.
 */
export async function macComesBack(ctx: ChaosContext, samples: number): Promise<MacBackSample[]> {
  const out: MacBackSample[] = [];
  const chat = new ChatClient(ctx);
  const failed = (detail: string): MacBackSample => ({ ok: false, attach_ms: null, caught_up_ms: null, cut_at_step: 0, away_seq: 0, detail });
  try {
    const opened = await chat.open(ctx.harness ?? "claude").then(() => "", (e: Error) => e.message);
    if (opened) return [failed(`the client's chat could not be opened over the carrier: ${opened}`)];
    const facts = await chatFacts(ctx, chat.session);
    if (!facts.cwd) return [failed(`the counting files have no folder (${facts.text})`)];
    for (let i = 0; i < samples; i++) {
      const tag = `${safeTag(ctx.tag)}-macback-${i}`;
      await chat.caughtUp(chat.held, 60_000);
      const baseline = chat.held;
      const from = chat.received.length;
      const wrote = await idempotentExec(ctx.exec, `${ctx.guest}${countingFilesCommand(facts.cwd, tag)}`, 60_000, 60_000);
      const dir = /@@dir (\S+)/.exec(wrote.stdout)?.[1];
      if (!dir) { out.push(failed(`the counting files could not be written: ${(wrote.stdout + wrote.stderr).trim().slice(-200)}`)); continue; }
      const sent = await chat.prompt(countingPrompt(tag, "mac comes back", dir)).then(() => "", (e: Error) => e.message);
      if (sent) { out.push(failed(`the turn did not start: ${sent}`)); continue; }
      const third = Math.ceil(COUNT_STEPS / 3);
      let reached = 0;
      for (const until = Date.now() + 120_000; Date.now() < until && reached < third; await sleep(250)) reached = chat.reached(tag, from);
      if (reached === 0) { out.push(failed("the client saw no step of the turn within 120 s, so the Mac side was not cut")); continue; }
      const heldAtCut = chat.held;
      chat.suspend();
      const turn = await turnOutcome(ctx, countMarker(tag), chat.session);
      const head = await journalHead(ctx, chat.session, baseline);
      const backAt = Date.now();
      chat.wake();
      if (typeof head === "string") { await chat.waitAttached(backAt + RECOVER_DEADLINE_MS); out.push({ ...failed(head), cut_at_step: reached }); continue; }
      const attached = await chat.waitAttached(backAt + RECOVER_DEADLINE_MS);
      const attachMs = attached ? Date.now() - backAt : null;
      const caught = attached && await chat.caughtUp(head, Math.max(1, backAt + RECOVER_DEADLINE_MS - Date.now()));
      const caughtMs = caught ? Date.now() - backAt : null;
      const shown = chat.reached(tag, from);
      const ok = turn.ok && caughtMs !== null && shown >= COUNT_STEPS;
      const detail = `cut at step ${reached} of ${COUNT_STEPS} (seq ${heldAtCut}); the turn on the VM ${turn.text}, its journal to seq ${head}; ` +
        (attachMs === null ? `the client did not attach again within ${RECOVER_DEADLINE_MS / 1000} s` : `attached ${attachMs} ms after the reconnect`) +
        (caughtMs === null ? (attachMs === null ? "" : `, holding seq ${chat.held} of ${head} at ${RECOVER_DEADLINE_MS / 1000} s`) : `, held all of it at ${caughtMs} ms`) +
        `; the client shows step ${shown} of ${COUNT_STEPS}`;
      ctx.log?.(`mac comes back ${i + 1}/${samples}: ${detail}`);
      out.push({ ok, attach_ms: attachMs, caught_up_ms: caughtMs, cut_at_step: reached, away_seq: Math.max(0, head - heldAtCut), detail });
    }
  } finally {
    chat.stop();
  }
  return out;
}
