import type { Capabilities } from "@cloud-ts/protocol/ext/capabilities";

// Bridge-side Cloud v3 capability probe and endpoint helpers.
//
// Strictly inert when `GET /v1/capabilities` does not advertise `runtimes.workspace.enabled === true`:
// older backends, 404s, and default-off servers all resolve to `false` with zero side effects.

export const CLOUD_V3_CAP_OFF_MS = 5 * 60_000;

export type CloudV3Caller = {
  call<T>(method: string, path: string, body?: unknown): Promise<T>;
};

export type CloudV3Home = {
  workspaceId: string;
  status: string;
  created?: boolean;
  cwd?: string;
};

export type CloudV3Versions = {
  version: string;
  protocolVersion: string;
  homeReady?: boolean;
  capabilities?: string[];
};

export type CloudV3HomeExecResult = {
  ok: boolean;
  workspaceId: string;
  exitCode: number;
  stdout: string;
  stderr: string;
};

export type CloudV3OAuthRefreshAnswer = {
  ok: boolean;
  provider: string;
  accountKey: string;
  refreshedAt: number;
  expiresAt?: number;
  coalesced: boolean;
  env?: Record<string, string>;
};

export class CloudV3Bridge {
  private offered?: { at: number; on: Promise<boolean> };
  private cachedHome?: Promise<CloudV3Home>;

  constructor(
    private readonly client: CloudV3Caller,
    private readonly log: (line: string) => void = () => {},
    private readonly now: () => number = Date.now,
  ) {}

  /** Whether `GET /v1/capabilities` advertises `runtimes.workspace.enabled === true`. Never throws. */
  workspaceEnabled(): Promise<boolean> {
    const at = this.now();
    if (this.offered && at - this.offered.at < CLOUD_V3_CAP_OFF_MS) return this.offered.on;
    const on = this.client.call<Capabilities>("GET", "/v1/capabilities").then(
      (caps) => caps?.runtimes?.workspace?.enabled === true,
      () => false,
    );
    const kept = { at, on };
    this.offered = kept;
    void on.then((yes) => {
      if (yes && this.offered === kept) kept.at = Number.POSITIVE_INFINITY;
    });
    return on;
  }

  /** Ensures the caller's Cloud Home workspace (`POST /v1/cloud-v3/home`). */
  async ensureHome(body: { workspaceId?: string; cwd?: string; homeKey?: string } = {}): Promise<CloudV3Home> {
    if (!body.workspaceId && !body.cwd && !body.homeKey && this.cachedHome) {
      return this.cachedHome;
    }
    const req = this.client.call<CloudV3Home>("POST", "/v1/cloud-v3/home", body);
    if (!body.workspaceId && !body.cwd && !body.homeKey) {
      this.cachedHome = req;
      req.catch(() => {
        if (this.cachedHome === req) this.cachedHome = undefined;
      });
    }
    const home = await req;
    this.log(`cloud-v3 home ready: ${home.workspaceId}`);
    return home;
  }

  /** Reads `GET /v1/cloud-v3/versions`. */
  versions(): Promise<CloudV3Versions> {
    return this.client.call<CloudV3Versions>("GET", "/v1/cloud-v3/versions");
  }

  /** Runs a command inside Cloud Home (`POST /v1/cloud-v3/home/exec`). */
  execHome(body: { workspaceId?: string; threadId?: string; command: string; cwd?: string }): Promise<CloudV3HomeExecResult> {
    return this.client.call<CloudV3HomeExecResult>("POST", "/v1/cloud-v3/home/exec", body);
  }

  /** Coordinates an expiring OAuth credential refresh (`POST /v1/cloud-v3/oauth/refresh-singleflight`). */
  refreshOAuthSingleflight(body: {
    provider: string;
    accountKey?: string;
    threadId?: string;
    expiresAt?: number;
  }): Promise<CloudV3OAuthRefreshAnswer> {
    return this.client.call<CloudV3OAuthRefreshAnswer>("POST", "/v1/cloud-v3/oauth/refresh-singleflight", body);
  }
}
