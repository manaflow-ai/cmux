import type { Principal } from "@cloud-ts/protocol";

// Which team's object serves a request. Each team is one object with its own SQLite, so the
// Worker has to know the team before any feature code runs. That lookup (token -> team) is
// global state and cannot live in a team's own database; the accounts workstream provides
// it by passing its own `TeamResolver` to `createWorker`. The default is one team.

export type Vars = Record<string, string | undefined>;

export type TeamRoute = {
  team: string;
  /**
   * Who the request acts as, when the resolver already verified it. The Worker hands it to
   * the team object, which trusts it ahead of every feature's `authenticate`. Leave it out to
   * let the object authenticate (features, then the API token).
   */
  principal?: Principal;
};

export interface TeamResolver {
  /** The team for an API or live-socket request; null answers 401. */
  resolve(req: Request, env: Vars): TeamRoute | null | Promise<TeamRoute | null>;
  /**
   * Whether a machine may dial `/v1/machine/<team>`. The machine's own token is checked by
   * the team object afterwards; this only stops a stranger from creating objects for
   * made-up team names.
   */
  allowsMachineTeam(team: string, env: Vars): boolean | Promise<boolean>;
}

export const TEAM_NAME = /^[A-Za-z0-9_.-]{1,64}$/;

/**
 * One team, named by `CLOUD_TS_TEAM` (default "default"). With `CLOUD_TS_DEV_TEAMS=1`
 * (local development and benches only) a `?team=` query or `x-cloud-ts-dev-team` header
 * picks any other team, with no check.
 */
export const singleTeam: TeamResolver = {
  resolve(req, env) {
    const base = env.CLOUD_TS_TEAM ?? "default";
    if (env.CLOUD_TS_DEV_TEAMS !== "1") return { team: base };
    const pick = req.headers.get("x-cloud-ts-dev-team") ?? new URL(req.url).searchParams.get("team");
    return { team: pick && TEAM_NAME.test(pick) ? pick : base };
  },
  allowsMachineTeam(team, env) {
    return env.CLOUD_TS_DEV_TEAMS === "1" || team === (env.CLOUD_TS_TEAM ?? "default");
  },
};
