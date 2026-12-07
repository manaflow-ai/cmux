import type { MachineSize } from "../index.ts";
import type { RepoSpec } from "./repo.ts";

// Environments: a named repo + setup script (+ env vars), built once on a machine and
// snapshotted. A thread that names an environment (`environmentId` in `POST /v1/threads`, an id
// or a name) boots from that snapshot, so the repo and its dependencies are already there.
//
// Control plane feature: `environments`. Machine side: the `repo` extension (see ./repo.ts).

export const ENV_NS = "env";

export type EnvironmentBuildStatus = "queued" | "booting" | "cloning" | "setup" | "snapshotting" | "ready" | "failed";
/** Why a build ran. spec: the definition changed. age: too old. lost: the snapshot would not boot. auto: automatic background snapshot on first repo use. */
export type EnvironmentBuildReason = "create" | "rebuild" | "spec" | "age" | "lost" | "first-use" | "auto";

export type EnvironmentBuild = {
  id: string;
  environmentId: string;
  status: EnvironmentBuildStatus;
  reason: EnvironmentBuildReason;
  startedAt: number;
  finishedAt: number | null;
  error: string | null;
  head: string | null; // the commit the snapshot holds
  logBytes: number;
};

/**
 * none: never built. building: no usable snapshot yet and a build is running. ready: the
 * snapshot matches the definition. stale: a snapshot exists but the definition changed or it is
 * too old (threads still boot from it and fetch the repo; a rebuild runs in the background).
 * failed: the last build failed and there is no snapshot.
 */
export type EnvironmentStatus = "none" | "building" | "ready" | "stale" | "failed";

export type EnvironmentInfo = {
  id: string;
  name: string;
  teamId: string | null;
  createdBy: string | null;
  repo: RepoSpec & { url: string };
  setup: string;
  /** Names only; values are never returned. */
  envKeys: string[];
  hasGitToken: boolean;
  size: MachineSize;
  /** Machines kept booted from the snapshot, so a new thread claims one with no boot. */
  spares: number;
  /** Rebuild when the snapshot is older than this; 0: never. null: the server default. */
  maxAgeMs: number | null;
  /** Fetch the repo on every thread start, not only when the snapshot is stale. */
  fetchOnStart: boolean;
  /** True when created automatically in the background to snapshot a repository on first use. */
  auto?: boolean;
  status: EnvironmentStatus;
  staleReason: "spec" | "age" | null;
  snapshot: { builtAt: number; head: string | null; buildId: string } | null;
  /** The newest build (running or finished). */
  build: EnvironmentBuild | null;
  createdAt: number;
  updatedAt: number;
};

// ---- HTTP ----
// GET    /v1/environments                      -> { environments: EnvironmentInfo[] }
// POST   /v1/environments                      EnvironmentCreateRequest -> { environment }
// GET    /v1/environments/:id                  -> { environment }
// PATCH  /v1/environments/:id                  EnvironmentUpdateRequest -> { environment }
// DELETE /v1/environments/:id                  -> { ok: true }
// POST   /v1/environments/:id/build            -> { build }  (rebuild; answers the running build if there is one)
// GET    /v1/environments/:id/builds           -> { builds: EnvironmentBuild[] }
// GET    /v1/environments/:id/builds/:buildId  ?since=<log offset> -> EnvironmentBuildResponse

export type EnvironmentCreateRequest = {
  name: string;
  /** Optional: omit or pass null for an environment with variables/setup only (no repo snapshot). */
  repo?: RepoSpec | null;
  setup?: string;
  env?: Record<string, string>;
  /** Git credential used for builds and for threads of this environment. Stored; never returned. */
  gitToken?: string;
  size?: MachineSize;
  spares?: number;
  maxAgeMs?: number | null;
  fetchOnStart?: boolean;
  /** Start a build now when there is no current snapshot (default true). */
  build?: boolean;
};
export type EnvironmentUpdateRequest = Partial<Omit<EnvironmentCreateRequest, "gitToken">> & {
  gitToken?: string | null;
  /** Merge these variables into the stored env map without replacing untouched write-only keys. */
  setEnv?: Record<string, string>;
  /** Remove these variable names from the stored env map. */
  removeEnv?: string[];
};
/** `log` starts at `?since` (default 0); pass `logOffset` back as `since` to tail a running build. */
export type EnvironmentBuildResponse = { build: EnvironmentBuild; log: string; logOffset: number };

/** Ext to live clients subscribed to "*", type `build`: a build changed status. Ids only. */
export type EnvironmentBuildNotice = { environmentId: string; buildId: string; status: EnvironmentBuildStatus };
