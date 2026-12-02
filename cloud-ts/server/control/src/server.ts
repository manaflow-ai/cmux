import type { ServerWebSocket } from "bun";
import type { FromControl, FromMachine, ToControl, ToMachine } from "@cloud-ts/protocol";
import { parse } from "@cloud-ts/protocol";
import type { Control, Subscriber } from "./control.ts";
import { authenticate, buildRoutes, dispatch } from "./http.ts";
import { handleLive } from "./live.ts";
import webIndex from "../../../apps/web/index.html";

type WsData =
  | { kind: "machine"; machineId: string; link?: ReturnType<Control["onMachineOpen"]> }
  | { kind: "live"; principal: Awaited<ReturnType<typeof authenticate>>; sub?: Subscriber };

export { handleLive };

export type ServerOpts = { port: number; hostname?: string; apiToken?: string; development?: boolean };

/** HTTP + WebSocket front of the control plane on Bun. Serves the web app too (HMR in development). */
export function serve(control: Control, o: ServerOpts) {
  const compiled = buildRoutes(control, control.ctx);

  const server = Bun.serve({
    port: o.port,
    hostname: o.hostname ?? "127.0.0.1",
    development: o.development ? { hmr: true, console: true } : false,
    routes: { "/": webIndex, "/t/:id": webIndex, "/app/*": webIndex },
    async fetch(req, srv) {
      const url = new URL(req.url);
      if (url.pathname === "/v1/machine") {
        const machineId = url.searchParams.get("machine") ?? "";
        const tok = control.machineToken(machineId);
        if (!tok || tok !== url.searchParams.get("token")) return new Response("forbidden", { status: 403 });
        if (srv.upgrade(req, { data: { kind: "machine" as const, machineId } })) return undefined;
        return new Response("upgrade failed", { status: 400 });
      }
      if (url.pathname === "/v1/live") {
        const principal = await authenticate(control, req, o.apiToken);
        if (!principal) return Response.json({ error: "unauthorized" }, { status: 401 });
        if (srv.upgrade(req, { data: { kind: "live" as const, principal } })) return undefined;
        return new Response("upgrade failed", { status: 400 });
      }
      return (await dispatch(compiled, control, req, o.apiToken)) ?? new Response("not found", { status: 404 });
    },
    websocket: {
      data: {} as WsData,
      perMessageDeflate: false, // latency over bytes: deltas are tiny
      open(ws: ServerWebSocket<WsData>) {
        const d = ws.data;
        if (d.kind === "machine") d.link = control.onMachineOpen(d.machineId, (m: ToMachine) => ws.send(JSON.stringify(m)));
        else d.sub = { send: (m: FromControl) => ws.send(JSON.stringify(m)), principal: d.principal };
      },
      message(ws: ServerWebSocket<WsData>, raw) {
        const d = ws.data;
        if (d.kind === "machine") return control.onMachineMessage(d.machineId, d.link!, parse<FromMachine>(raw));
        handleLive(control, d.sub!, parse<ToControl>(raw));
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
