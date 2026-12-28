// Stream channels through the control plane, shared by the features that move bytes
// (terminals, files, tunnels). A machine-side channel ends either at a live client (the hub
// relays binary frames both ways and only rewrites the channel number) or in the control
// plane itself (an HTTP route reads or writes it through a StreamEnd).

import { TYPED_MS, type Ext, type MachineInfo, type Principal } from "@cloud-ts/protocol";
import { ACK, DATA, STREAM_WINDOW, TERM_NS, type TermAttached, StreamEnd, getChan, randomChan, setChan, streamParse } from "@cloud-ts/protocol/ext/index";
import { visibleTo } from "./control.ts";
import type { FeatureCtx, LiveClient } from "./features/types.ts";

type WaitingKeys = { through?: number; since: number; frames: Uint8Array[]; bytes: number; expiry?: ReturnType<typeof setTimeout> };
type ClientPeer = { keys?: WaitingKeys; nextInput?: number; kind: "client"; machineId: string; mchan: number; client: LiveClient; cchan: number };
type LocalPeer = { kind: "local"; machineId: string; mchan: number; end: StreamEnd; done: (body: Record<string, unknown>) => void };
type Peer = ClientPeer | LocalPeer;

export type LocalStream = {
  chan: number;
  end: StreamEnd;
  /** The machine's `close` body for this channel, or `{ local: true }` after `close()`. */
  closed: Promise<Record<string, unknown>>;
  close(): void;
};

/** The machine a principal may use, resumed when it is paused. Null: no such machine for them. */
export async function machineFor(ctx: FeatureCtx, id: string, p: Principal | null): Promise<MachineInfo | null> {
  const m = ctx.control.getMachine(id);
  if (!m || m.state === "deleted" || !visibleTo(p, m.teamId)) return null;
  if (m.state === "paused") await ctx.control.resumeMachine(id);
  touch(ctx, id);
  return m;
}

/** Count as activity, so idle pause leaves a machine with a live terminal or transfer alone. */
export function touch(ctx: FeatureCtx, machineId: string) {
  const m = ctx.control.machines.get(machineId);
  if (m) m.lastActiveAt = Date.now();
}

/**
 * A client's channel is kept in memory, and also in SQL when its socket has a name (`LiveClient.id`): on a
 * runtime that drops memory while sockets stay connected (edge), a terminal left quiet for a while is found
 * again by the first frame on either side. A numbered terminal stores the offset attempted at the machine
 * socket. After a restart only input beyond it can wake the machine. No input bytes go to SQL. A local channel is not
 * stored either: its request keeps the control plane in memory for as long as it lasts.
 */
type StoredPeer = { next_input: number | null; machine_id: string; mchan: number; client_id: string; cchan: number };

export class StreamHub {
  private byMachine = new Map<string, Map<number, Peer>>();
  private byClient = new Map<LiveClient, Map<number, ClientPeer>>();
  private stored = false;

  constructor(
    readonly ns: string,
    private readonly ctx: FeatureCtx,
  ) {}

  /** The table, made on first use where sockets have names (never on a long-lived process). */
  private table() {
    if (this.stored) return;
    this.stored = true;
    this.ctx.sql.exec(
      "CREATE TABLE IF NOT EXISTS stream_peers (ns TEXT NOT NULL, machine_id TEXT NOT NULL, mchan INTEGER NOT NULL, client_id TEXT NOT NULL, cchan INTEGER NOT NULL, next_input INTEGER, PRIMARY KEY (ns, machine_id, mchan)) WITHOUT ROWID",
    );
    // Existing named channels predate numbered input. Their offset stays null until a numbered attach.
    try {
      this.ctx.sql.get("SELECT next_input FROM stream_peers LIMIT 0");
    } catch {
      this.ctx.sql.exec("ALTER TABLE stream_peers ADD COLUMN next_input INTEGER");
    }
    this.ctx.sql.exec("CREATE INDEX IF NOT EXISTS stream_peers_client ON stream_peers (ns, client_id)");
  }

  /** Whether stored channels can exist at all: only where sockets have names. */
  private get durable() {
    return !!this.ctx.clientById;
  }

  private revive(r: StoredPeer | undefined): ClientPeer | undefined {
    if (!r) return undefined;
    const client = this.ctx.clientById?.(r.client_id);
    if (!client) {
      // Its socket is gone: the channel went with it.
      this.ctx.sql.run("DELETE FROM stream_peers WHERE ns = ? AND machine_id = ? AND mchan = ?", this.ns, r.machine_id, r.mchan);
      return undefined;
    }
    const known = this.byClient.get(client)?.get(r.cchan);
    if (known) return known;
    const peer: ClientPeer = { kind: "client", machineId: r.machine_id, mchan: r.mchan, client, cchan: r.cchan, nextInput: r.next_input ?? undefined };
    this.add(peer, false);
    return peer;
  }

  private machinePeer(machineId: string, mchan: number): Peer | undefined {
    const p = this.byMachine.get(machineId)?.get(mchan);
    if (p || !this.durable) return p;
    this.table();
    return this.revive(this.ctx.sql.get<StoredPeer>("SELECT machine_id, mchan, client_id, cchan, next_input FROM stream_peers WHERE ns = ? AND machine_id = ? AND mchan = ?", this.ns, machineId, mchan));
  }

  private clientPeer(client: LiveClient, cchan: number): ClientPeer | undefined {
    const p = this.byClient.get(client)?.get(cchan);
    if (p || !client.id) return p;
    this.table();
    return this.revive(this.ctx.sql.get<StoredPeer>("SELECT machine_id, mchan, client_id, cchan, next_input FROM stream_peers WHERE ns = ? AND client_id = ? AND cchan = ?", this.ns, client.id, cchan));
  }

  private add(p: Peer, store = true) {
    if (store && p.kind === "client" && p.client.id) {
      this.table();
      this.ctx.sql.run("INSERT OR REPLACE INTO stream_peers (ns, machine_id, mchan, client_id, cchan) VALUES (?, ?, ?, ?, ?)", this.ns, p.machineId, p.mchan, p.client.id, p.cchan);
    }
    let m = this.byMachine.get(p.machineId);
    if (!m) this.byMachine.set(p.machineId, (m = new Map()));
    m.set(p.mchan, p);
    if (p.kind === "client") {
      let c = this.byClient.get(p.client);
      if (!c) this.byClient.set(p.client, (c = new Map()));
      c.set(p.cchan, p);
    }
  }

  private inputOffset(peer: ClientPeer, next: number | undefined) {
    if (next === peer.nextInput) return;
    if (peer.client.id) {
      this.ctx.sql.run("UPDATE stream_peers SET next_input = ? WHERE ns = ? AND machine_id = ? AND mchan = ?", next ?? null, this.ns, peer.machineId, peer.mchan);
    }
    peer.nextInput = next;
  }

  private drop(p: Peer) {
    if (p.kind === "client" && p.keys) {
      clearTimeout(p.keys.expiry);
      p.keys.frames.length = 0;
      p.keys = undefined;
    }
    if (p.kind === "client" && p.client.id && this.stored) this.ctx.sql.run("DELETE FROM stream_peers WHERE ns = ? AND machine_id = ? AND mchan = ?", this.ns, p.machineId, p.mchan);
    const m = this.byMachine.get(p.machineId);
    m?.delete(p.mchan);
    if (m && !m.size) this.byMachine.delete(p.machineId);
    if (p.kind === "client") {
      const c = this.byClient.get(p.client);
      if (c?.get(p.cchan) === p) c.delete(p.cchan);
      if (c && !c.size) this.byClient.delete(p.client);
    }
  }

  private newChan(machineId: string): number {
    const used = this.byMachine.get(machineId);
    for (;;) {
      const c = randomChan();
      if (used?.has(c)) continue;
      // A stored channel of this machine that memory has not met again yet.
      if (this.durable && this.stored && this.ctx.sql.get("SELECT 1 AS x FROM stream_peers WHERE ns = ? AND machine_id = ? AND mchan = ?", this.ns, machineId, c)) continue;
      return c;
    }
  }

  /**
   * A client's stream: ask the machine to open it (`type` with the body plus the machine-side
   * `chan`), then relay frames. Asking again on the same client channel reuses the mapping
   * (a terminal viewer re-attaching after a gap).
   */
  async openForClient<T>(client: LiveClient, machineId: string, cchan: number, type: string, body: object): Promise<T> {
    let peer = this.clientPeer(client, cchan);
    if (peer && (peer.machineId !== machineId || peer.keys)) {
      this.closeClient(client, cchan);
      peer = undefined;
    }
    const fresh = !peer;
    if (!peer) {
      peer = { kind: "client", machineId, mchan: this.newChan(machineId), client, cchan };
      this.add(peer); // before the request: the machine's first frames may follow its answer at once
    }
    try {
      const result = await this.ctx.requestMachine<T>(machineId, this.ns, type, { ...body, chan: peer.mchan });
      if (this.ns === TERM_NS) this.inputOffset(peer, (result as TermAttached).typed?.at ?? undefined);
      return result;
    } catch (e) {
      if (fresh) this.drop(peer);
      throw e;
    }
  }

  /** A stream that ends in the control plane. Wire `end.onData` before asking the machine to open it. */
  openLocal(machineId: string): LocalStream {
    const mchan = this.newChan(machineId);
    let done!: (b: Record<string, unknown>) => void;
    const closed = new Promise<Record<string, unknown>>((res) => (done = res));
    const end = new StreamEnd(mchan, (payload) => this.ctx.sendBinToMachine(machineId, this.ns, payload));
    const peer: LocalPeer = { kind: "local", machineId, mchan, end, done };
    this.add(peer);
    return {
      chan: mchan,
      end,
      closed,
      close: () => {
        if (this.byMachine.get(machineId)?.get(mchan) !== peer) return;
        this.drop(peer);
        end.close();
        this.ctx.sendToMachine(machineId, { op: "ext", ns: this.ns, type: "close", body: { chan: mchan } });
        done({ local: true });
      },
    };
  }

  onMachineBin(machineId: string, payload: Uint8Array) {
    const peer = this.machinePeer(machineId, getChan(payload));
    if (!peer) return;
    if (peer.kind === "client") {
      // The machine's ACK can outlive a relay interrupted between send and SQL update.
      if (peer.nextInput !== undefined && payload[0] === ACK) {
        const ack = streamParse(payload);
        if (ack && ack.offset > peer.nextInput) this.inputOffset(peer, ack.offset);
      }
      setChan(payload, peer.cchan);
      peer.client.sendBin?.(this.ns, payload);
    } else {
      const f = streamParse(payload);
      if (f) peer.end.feed(f);
    }
  }

  onClientBin(client: LiveClient, payload: Uint8Array) {
    const peer = this.clientPeer(client, getChan(payload));
    if (!peer) return;
    setChan(payload, peer.mchan);
    let through: number | undefined;
    if (this.ns === TERM_NS) {
      // Render acknowledgements are passive, even if they arrive long after the last output.
      if (payload[0] === ACK) {
        this.ctx.sendBinToMachine(peer.machineId, this.ns, payload);
        return;
      }
      const frame = streamParse(payload);
      if (frame?.kind !== DATA || !frame.data.length) return;
      if (peer.nextInput !== undefined) {
        // Numbered retries can repair a gap on a running machine, but are not new activity.
        through = frame.offset + frame.data.length;
        if (through <= (peer.keys?.through ?? peer.nextInput)) {
          if (!peer.keys) this.ctx.sendBinToMachine(peer.machineId, this.ns, payload);
          return;
        }
      }
      if (peer.keys) return this.waitForTyping(peer, payload, through);
    }
    const sent = this.dispatch(peer, payload, through);
    if (!sent && this.ns === TERM_NS) return this.waitForTyping(peer, payload, through);
    touch(this.ctx, peer.machineId);
  }

  /** Queued input exists only in this relay. Until the handoff, a retry after a restart
   * must still be able to wake the machine. Only the machine can confirm delivery. */
  private dispatch(peer: ClientPeer, payload: Uint8Array, through?: number) {
    return this.ctx.sendBinToMachine(peer.machineId, this.ns, payload, through === undefined ? undefined : () => this.inputOffset(peer, through));
  }

  /** A paused link can buffer keys until an unrelated later open. Keep them here instead, in order,
   * only while the original viewer is attached. The machine confirms the numbered bytes it took. */
  private waitForTyping(peer: ClientPeer, payload: Uint8Array, through: number | undefined) {
    const { machineId, client, cchan } = peer;
    const waiting = !!peer.keys;
    const keys: WaitingKeys = (peer.keys ??= { since: Date.now(), frames: [], bytes: 0 });
    const fail = (error: string) => {
      if (peer.keys !== keys) return;
      this.closeClient(client, cchan);
      client.send({ op: "ext", ns: this.ns, type: "close", body: { chan: cchan, error } });
    };
    keys.bytes += payload.length;
    if (keys.bytes > STREAM_WINDOW) return fail("Too much input while waiting for the terminal.");
    keys.frames.push(new Uint8Array(payload));
    keys.through = through;
    if (waiting) return;
    const machine = this.ctx.control.getMachine(machineId);
    if (!machine || machine.state === "deleted" || !visibleTo(client.principal, machine.teamId)) return fail("no such machine");
    const expired = () => fail("Terminal input expired while waking.");
    const wanted = () => peer.keys === keys && Date.now() - keys.since <= TYPED_MS;
    keys.expiry = setTimeout(expired, TYPED_MS);
    void this.ctx.control.wakeForTyping(machineId, wanted).then(() => {
      clearTimeout(keys.expiry);
      if (!wanted()) return expired();
      for (const frame of keys.frames) {
        const input = peer.nextInput === undefined ? null : streamParse(frame);
        if (!this.dispatch(peer, frame, input ? input.offset + input.data.length : undefined)) return fail("The terminal disconnected while waking.");
      }
      peer.keys = undefined;
    }).catch((e) => fail(e instanceof Error ? e.message : "The terminal did not wake."));
  }

  /** Handles the machine's `close` for a channel. True when the message was one. */
  onMachineExt(machineId: string, msg: Ext): boolean {
    if (msg.type !== "close") return false;
    const body = (msg.body ?? {}) as Record<string, unknown> & { chan: number };
    const peer = this.machinePeer(machineId, body.chan);
    if (!peer) return true;
    this.drop(peer);
    if (peer.kind === "client") peer.client.send({ op: "ext", ns: this.ns, type: "close", body: { ...body, chan: peer.cchan } });
    else {
      peer.end.close();
      peer.done(body);
    }
    return true;
  }

  /** The client closed its channel: tell the machine. */
  closeClient(client: LiveClient, cchan: number) {
    const peer = this.clientPeer(client, cchan);
    if (!peer) return;
    this.drop(peer);
    this.ctx.sendToMachine(peer.machineId, { op: "ext", ns: this.ns, type: "close", body: { chan: peer.mchan } });
  }

  onClientClose(client: LiveClient) {
    // Channels this socket opened before a memory drop are closed with it too.
    if (client.id && this.durable) {
      this.table();
      for (const r of this.ctx.sql.all<StoredPeer>("SELECT machine_id, mchan, client_id, cchan, next_input FROM stream_peers WHERE ns = ? AND client_id = ?", this.ns, client.id)) this.revive(r);
    }
    for (const cchan of [...(this.byClient.get(client)?.keys() ?? [])]) this.closeClient(client, cchan);
  }
}

/** One hub per control plane (several run in one process under test). */
export function hubFor(ns: string): (ctx: FeatureCtx) => StreamHub {
  const hubs = new WeakMap<FeatureCtx, StreamHub>();
  return (ctx) => {
    let h = hubs.get(ctx);
    if (!h) hubs.set(ctx, (h = new StreamHub(ns, ctx)));
    return h;
  };
}

/** Answer a client's Ext request. */
export function replyClient(client: LiveClient, msg: Ext, body: unknown) {
  if (msg.id) client.send({ op: "ext", ns: msg.ns, type: `${msg.type}.result`, id: msg.id, body });
}

export const json = (v: unknown, status = 200) => Response.json(v, { status });
