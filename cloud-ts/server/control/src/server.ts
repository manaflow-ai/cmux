import type { ServerWebSocket } from "bun";
import type { FromControl, FromMachine, ToControl, ToMachine } from "@cloud-ts/protocol";
import { parse } from "@cloud-ts/protocol";
import { type Control, type Subscriber, visibleTo } from "./control.ts";
import { binFrame } from "../../../packages/protocol/src/ext/bin.ts";
import { authenticate, buildRoutes, dispatch } from "./http.ts";
import webIndex from "../../../apps/web/index.html";

type WsData =
  | { kind: "machine"; machineId: string; link?: ReturnType<Control["onMachineOpen"]> }
  | { kind: "live"; principal: Awaited<ReturnType<typeof authenticate>>; sub?: Subscriber };

export type ServerOpts = { port: number; hostname?: string; apiToken?: string; development?: boolean };

/** Handle one client socket message. Shared by Bun (here) and the Worker socket layer. */
export function handleLive(control: Control, sub: Subscriber, m: ToControl) {
  // Every thread op is scoped to the principal's team, and a terminal to the socket that opened it.
  const mine = (threadId: string) => {
    const t = control.getThread(threadId);
    if (t && visibleTo(sub.principal, t.teamId)) return true;
    sub.send({ op: "error", message: `no thread ${threadId}` });
    return false;
  };
  const myTerm = (termId: string) => control.termOwner(termId) === sub;
  switch (m.op) {
    case "sub":
      if (m.threadId === "*") return control.subscribeAll(sub);
      return control.subscribe(m.threadId, sub, m.since);
    case "unsub":
      return control.unsubscribe(m.threadId, sub);
    case "prompt":
      if (!mine(m.threadId)) return;
      return void control.prompt(m.threadId, m.text).catch((e) => sub.send({ op: "error", message: e.message }));
    case "cancel":
      if (!mine(m.threadId)) return;
      return control.cancel(m.threadId);
    case "permission":
      if (!mine(m.threadId)) return;
      return control.permission(m.threadId, m.requestId, m.optionId);
    case "term.open": {
      const mach = control.getMachine(m.machineId);
      if (!mach || !visibleTo(sub.principal, mach.teamId)) return sub.send({ op: "error", message: "no machine" });
      if (control.termOwner(m.termId) && !myTerm(m.termId)) return sub.send({ op: "error", message: "terminal id taken" });
      return void control.termOpen(m.machineId, m.termId, m.cols, m.rows, sub);
    }
    case "term.input":
      if (!myTerm(m.termId)) return;
      return control.termInput(m.termId, m.data);
    case "term.resize":
      if (!myTerm(m.termId)) return;
      return control.termResize(m.termId, m.cols, m.rows);
    case "term.close":
      if (!myTerm(m.termId)) return;
      return control.termClose(m.termId);
    case "ext":
      return control.onClientExt(sub, m);
  }
}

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
        // A client that offers subprotocols (team.<id>, ticket.<t>) needs one echoed, or a browser drops the socket.
        const offered = req.headers.get("sec-websocket-protocol")?.split(",")[0]?.trim();
        const headers = offered ? { "sec-websocket-protocol": offered } : undefined;
        if (srv.upgrade(req, { data: { kind: "live" as const, principal }, headers })) return undefined;
        return new Response("upgrade failed", { status: 400 });
      }
      return (await dispatch(compiled, control, req, o.apiToken, (r, s) => srv.timeout(r, s))) ?? new Response("not found", { status: 404 });
    },
    websocket: {
      data: {} as WsData,
      perMessageDeflate: false, // latency over bytes: deltas are tiny
      open(ws: ServerWebSocket<WsData>) {
        const d = ws.data;
        if (d.kind === "machine")
          d.link = control.onMachineOpen(
            d.machineId,
            (m: ToMachine) => ws.send(JSON.stringify(m)),
            (frame) => void ws.sendBinary(frame),
          );
        else
          d.sub = {
            send: (m: FromControl) => ws.send(JSON.stringify(m)),
            sendBin: (ns, payload) => void ws.sendBinary(binFrame(ns, payload)),
            principal: d.principal,
          };
      },
      message(ws: ServerWebSocket<WsData>, raw) {
        const d = ws.data;
        // Binary frames carry extension byte streams (terminals, files, tunnels): no JSON on that path.
        if (typeof raw !== "string") return d.kind === "machine" ? control.onMachineBin(d.machineId, raw) : control.onClientBin(d.sub!, raw);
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
