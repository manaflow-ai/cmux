import { type Env, stringEnv } from "./cf.ts";
import { MCP_SERVER_NAME, MCP_SERVER_VERSION } from "../../../packages/client/src/mcp.ts";
import { PRINCIPAL_HEADER, ROUTE_TAG, TEAM_HEADER, type TeamConfig, teamControlClass } from "./team.ts";
import { singleTeam, TEAM_NAME, type TeamResolver } from "./teams.ts";

// The deploy entry: a stateless Worker in front of one Durable Object per team.
//
//   static assets (the web app) ── served by the platform, the Worker is not even started
//   /v1/health                  ── answered here, wakes nothing
//   /v1/machine/<team>          ── a machine's outbound socket, to that team's object
//   /v1/*                       ── resolve the team, forward to its object
//
// To change the team lookup, the features or the driver, edit the config below.

export type WorkerConfig = TeamConfig & { teams?: TeamResolver };

/**
 * Requests that carry no sign-in, only something a team's object issued: a machine's own HTTP calls (its link
 * token), a model call from a harness (the machine's route token), GitHub's redirect back (the connect state).
 * The object appended its own name to what it issued (`FeatureCtx.routeTag`), and that is all this reads: the
 * value itself is checked by the object. `undefined`: not such a request. `null`: one without a readable name.
 */
export function taggedTeam(req: Request, url: URL): string | null | undefined {
  const path = url.pathname;
  let issued: string | null;
  if (path.startsWith("/v1/folders/machine/") || path.startsWith("/v1/move/machine/")) issued = url.searchParams.get("token");
  else if (path.startsWith("/v1/model/")) {
    const auth = req.headers.get("authorization");
    issued = auth?.startsWith("Bearer ") ? auth.slice(7) : req.headers.get("x-api-key");
  } else if (path === "/v1/github/callback") issued = url.searchParams.get("state");
  else return undefined;
  const at = issued?.lastIndexOf(ROUTE_TAG) ?? -1;
  const team = at < 0 ? "" : issued!.slice(at + ROUTE_TAG.length);
  return TEAM_NAME.test(team) ? team : null;
}

export function createWorker(cfg: WorkerConfig = {}) {
  const teams = cfg.teams ?? singleTeam;
  return {
    async fetch(req: Request, env: Env): Promise<Response> {
      const url = new URL(req.url);
      const path = url.pathname;
      // /mcp is the one API path outside /v1 (the MCP endpoint, features/mcp.ts).
      if (!path.startsWith("/v1/") && path !== "/mcp") return env.ASSETS ? env.ASSETS.fetch(req) : new Response("not found", { status: 404 });
      if (path === "/v1/health") return Response.json({ ok: true });
      const vars = stringEnv(env);

      let team: string;
      let principal: string | null = null;
      if (path === "/v1/machine" || path.startsWith("/v1/machine/")) {
        team = decodeURIComponent(path.slice("/v1/machine/".length)) || (vars.CLOUD_TS_TEAM ?? "default");
        if (!TEAM_NAME.test(team) || !(await teams.allowsMachineTeam(team, vars))) return new Response("forbidden", { status: 403 });
        url.pathname = "/v1/machine";
      } else if (taggedTeam(req, url) !== undefined) {
        // No sign-in on these: the object checks what it issued. A stranger's made-up name creates no object.
        const tagged = taggedTeam(req, url);
        if (!tagged || !(await teams.allowsMachineTeam(tagged, vars))) return Response.json({ error: "forbidden", code: "forbidden" }, { status: 403 });
        team = tagged;
      } else if (path === "/v1/mcp" && req.method === "GET") {
        // What the MCP endpoint is: the same for every team, so no object is woken for it.
        return Response.json({ name: MCP_SERVER_NAME, version: MCP_SERVER_VERSION, endpoint: "/mcp", transport: "streamable-http" });
      } else {
        const route = await teams.resolve(req, vars);
        if (!route || !TEAM_NAME.test(route.team)) return Response.json({ error: "unauthorized" }, { status: 401 });
        team = route.team;
        if (route.principal) principal = JSON.stringify(route.principal);
      }

      // The two trusted headers are always set or removed here; a caller cannot supply them.
      // The body is read here, not streamed on: an answer that does not read it (an unknown
      // route, a refusal) would otherwise fail the stream after the response, as an uncaught error.
      const body = req.body && !req.headers.has("upgrade") ? await req.arrayBuffer() : undefined;
      const fwd = new Request(url.toString(), { method: req.method, headers: req.headers, body });
      fwd.headers.set(TEAM_HEADER, team);
      if (principal) fwd.headers.set(PRINCIPAL_HEADER, principal);
      else fwd.headers.delete(PRINCIPAL_HEADER);
      return env.TEAM.get(env.TEAM.idFromName(team)).fetch(fwd);
    },
  };
}

const config: WorkerConfig = {};

export class TeamControl extends teamControlClass(config) {}
export default createWorker(config);
