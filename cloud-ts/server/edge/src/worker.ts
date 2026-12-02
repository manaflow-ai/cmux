import { type Env, stringEnv } from "./cf.ts";
import { PRINCIPAL_HEADER, TEAM_HEADER, type TeamConfig, teamControlClass } from "./team.ts";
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

export function createWorker(cfg: WorkerConfig = {}) {
  const teams = cfg.teams ?? singleTeam;
  return {
    async fetch(req: Request, env: Env): Promise<Response> {
      const url = new URL(req.url);
      const path = url.pathname;
      if (!path.startsWith("/v1/")) return env.ASSETS ? env.ASSETS.fetch(req) : new Response("not found", { status: 404 });
      if (path === "/v1/health") return Response.json({ ok: true });
      const vars = stringEnv(env);

      let team: string;
      let principal: string | null = null;
      if (path === "/v1/machine" || path.startsWith("/v1/machine/")) {
        team = decodeURIComponent(path.slice("/v1/machine/".length)) || (vars.CLOUD_TS_TEAM ?? "default");
        if (!TEAM_NAME.test(team) || !(await teams.allowsMachineTeam(team, vars))) return new Response("forbidden", { status: 403 });
        url.pathname = "/v1/machine";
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
