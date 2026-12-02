import type { ServerWebSocket } from "bun";
import type { CreateThreadRequest, FromControl, FromMachine, MachineSize, ToControl, ToMachine } from "@cloud-ts/protocol";
import { parse } from "@cloud-ts/protocol";
import type { Control, Subscriber } from "./control.ts";
import webIndex from "../../web/index.html";

type WsData =
  | { kind: "machine"; machineId: string; link?: ReturnType<Control["onMachineOpen"]> }
  | { kind: "live"; sub?: Subscriber };

export type ServerOpts = { port: number; hostname?: string; apiToken?: string; development?: boolean };

/** HTTP + WebSocket front of the control plane. Serves the web app too (HMR in development). */
export function serve(control: Control, o: ServerOpts) {
  const authed = (req: Request) => {
    if (!o.apiToken) return true;
    const h = req.headers.get("authorization");
    const q = new URL(req.url).searchParams.get("token");
    return h === `Bearer ${o.apiToken}` || q === o.apiToken;
  };
  const json = (v: unknown, status = 200) => Response.json(v, { status });
  const deny = () => json({ error: "unauthorized" }, 401);

  const server = Bun.serve({
    port: o.port,
    hostname: o.hostname ?? "127.0.0.1",
    development: o.development ? { hmr: true, console: true } : false,
    routes: {
      "/": webIndex,
      "/t/:id": webIndex,
      "/v1/health": () => json({ ok: true }),
      "/v1/machines": {
        GET: (req) => (authed(req) ? json({ machines: control.listMachines() }) : deny()),
        POST: async (req) => {
          if (!authed(req)) return deny();
          const b = (await req.json().catch(() => ({}))) as { size?: MachineSize; name?: string };
          const m = await control.createMachine(b.size ?? "sm", false, b.name);
          return json({ machine: control.machineInfo(m) });
        },
      },
      "/v1/machines/:id/:action": {
        POST: async (req) => {
          if (!authed(req)) return deny();
          const { id, action } = req.params;
          try {
            switch (action) {
              case "pause":
                await control.pauseMachine(id);
                return json({ ok: true });
              case "resume":
                await control.resumeMachine(id);
                return json({ ok: true });
              case "delete":
                await control.deleteMachine(id);
                return json({ ok: true });
              case "snapshot":
                return json(await control.snapshotMachine(id));
              case "exec": {
                const b = (await req.json()) as { cmd: string[]; cwd?: string };
                return json(await control.exec(id, b.cmd, b.cwd));
              }
            }
          } catch (e) {
            return json({ error: (e as Error).message }, 400);
          }
          return json({ error: `unknown action ${action}` }, 404);
        },
      },
      "/v1/threads": {
        GET: (req) => (authed(req) ? json({ threads: control.listThreads() }) : deny()),
        POST: async (req) => {
          if (!authed(req)) return deny();
          const b = (await req.json().catch(() => ({}))) as CreateThreadRequest;
          return json({ thread: control.createThread(b) });
        },
      },
      "/v1/threads/:id": (req) => {
        if (!authed(req)) return deny();
        const t = control.getThread(req.params.id);
        return t ? json({ thread: t }) : json({ error: "not found" }, 404);
      },
      "/v1/threads/:id/prompt": {
        POST: async (req) => {
          if (!authed(req)) return deny();
          const b = (await req.json()) as { text: string };
          try {
            await control.prompt(req.params.id, b.text);
            return json({ ok: true });
          } catch (e) {
            return json({ error: (e as Error).message }, 400);
          }
        },
      },
    },
    fetch(req, srv) {
      const url = new URL(req.url);
      if (url.pathname === "/v1/machine") {
        const machineId = url.searchParams.get("machine") ?? "";
        const tok = control.machineToken(machineId);
        if (!tok || tok !== url.searchParams.get("token")) return new Response("forbidden", { status: 403 });
        if (srv.upgrade(req, { data: { kind: "machine" as const, machineId } })) return undefined;
        return new Response("upgrade failed", { status: 400 });
      }
      if (url.pathname === "/v1/live") {
        if (!authed(req)) return deny();
        if (srv.upgrade(req, { data: { kind: "live" as const } })) return undefined;
        return new Response("upgrade failed", { status: 400 });
      }
      return new Response("not found", { status: 404 });
    },
    websocket: {
      data: {} as WsData,
      perMessageDeflate: false, // latency over bytes: deltas are tiny
      open(ws: ServerWebSocket<WsData>) {
        const d = ws.data;
        if (d.kind === "machine") {
          d.link = control.onMachineOpen(d.machineId, (m: ToMachine) => ws.send(JSON.stringify(m)));
        } else {
          d.sub = { send: (m: FromControl) => ws.send(JSON.stringify(m)) };
        }
      },
      message(ws: ServerWebSocket<WsData>, raw) {
        const d = ws.data;
        if (d.kind === "machine") return control.onMachineMessage(d.machineId, d.link!, parse<FromMachine>(raw));
        const sub = d.sub!;
        const m = parse<ToControl>(raw);
        switch (m.op) {
          case "sub":
            if (m.threadId === "*") return control.subscribeAll(sub);
            return control.subscribe(m.threadId, sub, m.since);
          case "unsub":
            return control.unsubscribe(m.threadId, sub);
          case "prompt":
            return void control.prompt(m.threadId, m.text).catch((e) => sub.send({ op: "error", message: e.message }));
          case "cancel":
            return control.cancel(m.threadId);
          case "permission":
            return control.permission(m.threadId, m.requestId, m.optionId);
          case "term.open":
            return void control.termOpen(m.machineId, m.termId, m.cols, m.rows, sub);
          case "term.input":
            return control.termInput(m.termId, m.data);
          case "term.resize":
            return control.termResize(m.termId, m.cols, m.rows);
          case "term.close":
            return control.termClose(m.termId);
        }
      },
      close(ws: ServerWebSocket<WsData>) {
        const d = ws.data;
        if (d.kind === "machine" && d.link) control.onMachineClose(d.machineId, d.link);
        if (d.kind === "live" && d.sub) control.dropSubscriber(d.sub);
      },
    },
  });
  return server;
}
