// Stream channels through the control plane, shared by the features that move bytes
// (terminals, files, tunnels). A machine-side channel ends either at a live client (the hub
// relays binary frames both ways and only rewrites the channel number) or in the control
// plane itself (an HTTP route reads or writes it through a StreamEnd).

import type { Ext, MachineInfo, Principal } from "@cloud-ts/protocol";
import { StreamEnd, getChan, randomChan, setChan, streamParse } from "../../../packages/protocol/src/ext/index.ts";
import { visibleTo } from "./control.ts";
import type { FeatureCtx, LiveClient } from "./features/types.ts";

type ClientPeer = { kind: "client"; machineId: string; mchan: number; client: LiveClient; cchan: number };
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

export class StreamHub {
  private byMachine = new Map<string, Map<number, Peer>>();
  private byClient = new Map<LiveClient, Map<number, ClientPeer>>();

  constructor(
    readonly ns: string,
    private readonly ctx: FeatureCtx,
  ) {}

  private add(p: Peer) {
    let m = this.byMachine.get(p.machineId);
    if (!m) this.byMachine.set(p.machineId, (m = new Map()));
    m.set(p.mchan, p);
    if (p.kind === "client") {
      let c = this.byClient.get(p.client);
      if (!c) this.byClient.set(p.client, (c = new Map()));
      c.set(p.cchan, p);
    }
  }

  private drop(p: Peer) {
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
      if (!used?.has(c)) return c;
    }
  }

  /**
   * A client's stream: ask the machine to open it (`type` with the body plus the machine-side
   * `chan`), then relay frames. Asking again on the same client channel reuses the mapping
   * (a terminal viewer re-attaching after a gap).
   */
  async openForClient<T>(client: LiveClient, machineId: string, cchan: number, type: string, body: object): Promise<T> {
    let peer = this.byClient.get(client)?.get(cchan);
    if (peer && peer.machineId !== machineId) {
      this.closeClient(client, cchan);
      peer = undefined;
    }
    const fresh = !peer;
    if (!peer) {
      peer = { kind: "client", machineId, mchan: this.newChan(machineId), client, cchan };
      this.add(peer); // before the request: the machine's first frames may follow its answer at once
    }
    try {
      return await this.ctx.requestMachine<T>(machineId, this.ns, type, { ...body, chan: peer.mchan });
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
    const peer = this.byMachine.get(machineId)?.get(getChan(payload));
    if (!peer) return;
    if (peer.kind === "client") {
      setChan(payload, peer.cchan);
      peer.client.sendBin?.(this.ns, payload);
    } else {
      const f = streamParse(payload);
      if (f) peer.end.feed(f);
    }
  }

  onClientBin(client: LiveClient, payload: Uint8Array) {
    const peer = this.byClient.get(client)?.get(getChan(payload));
    if (!peer) return;
    setChan(payload, peer.mchan);
    this.ctx.sendBinToMachine(peer.machineId, this.ns, payload);
    touch(this.ctx, peer.machineId);
  }

  /** Handles the machine's `close` for a channel. True when the message was one. */
  onMachineExt(machineId: string, msg: Ext): boolean {
    if (msg.type !== "close") return false;
    const body = (msg.body ?? {}) as Record<string, unknown> & { chan: number };
    const peer = this.byMachine.get(machineId)?.get(body.chan);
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
    const peer = this.byClient.get(client)?.get(cchan);
    if (!peer) return;
    this.drop(peer);
    this.ctx.sendToMachine(peer.machineId, { op: "ext", ns: this.ns, type: "close", body: { chan: peer.mchan } });
  }

  onClientClose(client: LiveClient) {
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
