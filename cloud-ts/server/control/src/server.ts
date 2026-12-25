import type { ServerWebSocket } from "bun";
import type { FromControl, FromMachine, ToControl, ToMachine } from "@cloud-ts/protocol";
import { parse } from "@cloud-ts/protocol";
import { BROKE_OFF, type Control, type Subscriber, visibleTo } from "./control.ts";
import { binFrame } from "@cloud-ts/protocol/ext/bin";
import { authenticate, buildRoutes, dispatch } from "./http.ts";
import { handleLive } from "./live.ts";
import { serveWeb, webBuild } from "./web.ts";
import webIndex from "../../../apps/web/index.html";

type WsData =
  | { kind: "machine"; machineId: string; link?: ReturnType<Control["onMachineOpen"]> }
  | { kind: "live"; principal: Awaited<ReturnType<typeof authenticate>>; sub?: Subscriber };

export { handleLive };

export type ServerOpts = { port: number; hostname?: string; apiToken?: string; development?: boolean };

/**
 * HTTP + WebSocket front of the control plane on Bun. Serves the web app too: Bun's HTML import
 * with hot reload in development, the code-split minified build otherwise (web.ts).
 */
export function serve(control: Control, o: ServerOpts) {
  const compiled = buildRoutes(control, control.ctx);
  // Build the web app now, so the first page request does not wait for it. A failure shows on that request.
  if (!o.development) void webBuild().catch(() => {});

  const server = Bun.serve({
    port: o.port,
    hostname: o.hostname ?? "127.0.0.1",
    development: o.development ? { hmr: true, console: true } : false,
    // A held request may be quiet for a while (exec of a slow command). 255 s is Bun's ceiling;
    // /mcp, whose waits run longer, keeps its response alive itself (features/mcp.ts).
    idleTimeout: 255,
    ...(o.development ? { routes: { "/": webIndex, "/t/:id": webIndex, "/app/*": webIndex } } : {}),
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
      if (!o.development) {
        const page = await serveWeb(req, url.pathname);
        if (page) return page;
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
            () => ws.close(),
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
      close(ws: ServerWebSocket<WsData>, code: number) {
        const d = ws.data;
        if (d.kind === "machine" && d.link) control.onMachineClose(d.machineId, d.link);
        if (d.kind === "live" && d.sub) control.dropSubscriber(d.sub, code === BROKE_OFF);
      },
    },
  });
  return server;
}
