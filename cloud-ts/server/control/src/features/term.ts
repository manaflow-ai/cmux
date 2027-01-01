import type { Ext, Principal } from "@cloud-ts/protocol";
import { TERM_NS, type TermAttach, type TermAttached, type TermOpen, type TermResize } from "@cloud-ts/protocol/ext/index";
import { visibleTo } from "../control.ts";
import { hubFor, json, machineFor, replyClient } from "../streams.ts";
import type { Feature, FeatureCtx, LiveClient, Routes } from "./types.ts";

// Terminals. The machine owns each terminal and its scrollback (apps/machine/src/ext/term.ts);
// the control plane only checks access and relays. A viewer's bytes cross it as binary frames
// with the channel number rewritten: nothing is parsed, stored or re-encoded per keystroke.
//
// Live socket (ns "term"): attach { machineId, termId, chan, since?, cols?, rows?, create? },
// detach { chan }, open, list, resize, kill, wake (each with machineId), then binary frames on chan. `resize` with
// `wake: false` wakes no machine; `wake` does, for one who types.
// HTTP: GET/POST /v1/machines/:id/terminals, POST …/terminals/:termId/resize, DELETE …/terminals/:termId.

const hubOf = hubFor(TERM_NS);

async function onClient(client: LiveClient, msg: Ext, ctx: FeatureCtx) {
  const hub = hubOf(ctx);
  const b = (msg.body ?? {}) as { machineId?: string; chan?: number } & Record<string, unknown>;
  if (msg.type === "detach") {
    if (typeof b.chan === "number") hub.closeClient(client, b.chan);
    return replyClient(client, msg, { ok: true });
  }
  const { machineId, ...rest } = b;
  if (machineId && msg.type === "resize" && b.wake === false) {
    // A window that changed size is nobody typing: a machine asleep is not woken for it, and has it when it links next.
    const m = ctx.control.getMachine(machineId);
    if (!m || m.state === "deleted" || !visibleTo(client.principal, m.teamId)) throw new Error("no such machine");
    const { termId, cols, rows } = rest as unknown as TermResize;
    // Kept until the machine links, and no machine is there to say that there is no such terminal.
    if (typeof termId !== "string" || termId.length > 128 || !Number.isSafeInteger(cols) || !Number.isSafeInteger(rows)) throw new Error("no such terminal");
    ctx.control.sendAwake(machineId, `${TERM_NS} ${termId}`, (link) => link.send({ op: "ext", ns: TERM_NS, type: "resize", body: { termId, cols, rows } }));
    return replyClient(client, msg, { ok: true });
  }
  if (!machineId || !(await machineFor(ctx, machineId, client.principal))) throw new Error("no such machine");
  switch (msg.type) {
    case "attach": {
      const a = rest as unknown as TermAttach;
      if (typeof a.chan !== "number" || typeof a.termId !== "string") throw new Error("attach needs termId and chan");
      const attached = await hub.openForClient<TermAttached>(client, machineId, a.chan, "attach", a);
      return replyClient(client, msg, { ...attached, wakeOnInput: true });
    }
    case "wake":
      // Somebody typed and heard nothing: `machineFor` woke a machine known to be paused, this one that was paused unasked.
      await ctx.control.wakeForTyping(machineId);
      return replyClient(client, msg, { ok: true });
    case "open":
    case "list":
    case "resize":
    case "kill":
      return replyClient(client, msg, await ctx.requestMachine(machineId, TERM_NS, msg.type, rest, 30_000));
    default:
      throw new Error(`unknown term request ${msg.type}`);
  }
}

export const termFeature: Feature = {
  name: "term",
  binNs: TERM_NS,
  routes(ctx): Routes {
    const call = async (id: string, p: Principal | null, type: string, body?: unknown) => {
      if (!(await machineFor(ctx, id, p))) return json({ error: "not found" }, 404);
      try {
        return json(await ctx.requestMachine(id, TERM_NS, type, body, 30_000));
      } catch (e) {
        return json({ error: (e as Error).message }, 400);
      }
    };
    return {
      "GET /v1/machines/:id/terminals": (req, rc) => call(req.params.id!, rc.principal, "list"),
      "POST /v1/machines/:id/terminals": async (req, rc) =>
        call(req.params.id!, rc.principal, "open", (await req.json().catch(() => ({}))) as TermOpen),
      "POST /v1/machines/:id/terminals/:termId/resize": async (req, rc) => {
        const b = (await req.json().catch(() => ({}))) as { cols?: number; rows?: number };
        return call(req.params.id!, rc.principal, "resize", { termId: req.params.termId, cols: b.cols, rows: b.rows });
      },
      "DELETE /v1/machines/:id/terminals/:termId": (req, rc) => call(req.params.id!, rc.principal, "kill", { termId: req.params.termId }),
    };
  },
  onClientExt(client, msg, ctx) {
    if (msg.ns !== TERM_NS) return;
    void onClient(client, msg, ctx).catch((e) => replyClient(client, msg, { error: (e as Error).message }));
  },
  onClientBin: (client, payload, ctx) => hubOf(ctx).onClientBin(client, payload),
  onMachineBin: (machineId, payload, ctx) => hubOf(ctx).onMachineBin(machineId, payload),
  onMachineExt(machineId, msg, ctx) {
    if (msg.ns === TERM_NS) hubOf(ctx).onMachineExt(machineId, msg);
  },
  onClientClose: (client, ctx) => hubOf(ctx).onClientClose(client),
};
