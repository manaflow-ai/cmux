import type { ClientOpts } from "@cloud-ts/client";

// How the bridge signs in to the control plane with no token typed by the person.
//
// cmux's agent daemon already reaches Cloud v1 as the signed-in cmux account: it runs
// `cmux --json auth token` and sends the short-lived account JWT that prints. The bridge takes
// the same path: its profile names that command (CMUX_CLOUD_V2_TOKEN_COMMAND, a JSON argv), the
// bridge runs it when it needs a token, and a control plane that trusts cmux's identity provider
// (CLOUD_TS_JWT_*) takes the JWT as the person. A token given outright (CMUX_CLOUD_V2_TOKEN) wins.

/** What a token command printed: a token and, when it said so, the seconds it stays good. */
export type Minted = {
  token: string;
  expiresIn?: number;
  team?: string;
  /** The API the token is for, as `cmux --json auth token` names it (`api_origin`): config.ts `backendEnv` reads it. */
  apiOrigin?: string;
};

/** A person's own team (`team_` and 20 hex digits): the token alone names it, so no team is sent for it. */
const PERSONAL_TEAM = /^team_[0-9a-f]{20}$/;

/** The canonical backend team accepted by `cmux auth token --team`. */
export function isBackendTeam(value: unknown): value is string {
  return typeof value === "string" && PERSONAL_TEAM.test(value);
}

/** The team to name beside an account token: the one the token command printed, unless it is the person's own. */
export function teamToSend(team: string | undefined): string | undefined {
  return team && !PERSONAL_TEAM.test(team) && /^[\w.:-]{1,128}$/.test(team) ? team : undefined;
}

/** Runs a token command and answers what it printed, or undefined when it failed or printed none. */
export type RunTokenCommand = (argv: string[]) => Promise<string | undefined>;

/** A token command's argv from its setting: a JSON array of strings. Anything else is no command. */
export function tokenCommand(text: string | undefined): string[] | undefined {
  if (!text) return undefined;
  try {
    const v: unknown = JSON.parse(text);
    return Array.isArray(v) && v.length > 0 && v.every((x) => typeof x === "string" && x) ? (v as string[]) : undefined;
  } catch {
    return undefined;
  }
}

/**
 * The token in a command's output: `cmux --json auth token` prints `{access_token, expires_in}`;
 * any other command may print the bare token. A signed-out cmux prints an error object: no token.
 */
export function parseMinted(out: string | undefined): Minted | undefined {
  const text = out?.trim();
  if (!text) return undefined;
  if (text.startsWith("{")) {
    try {
      const j = JSON.parse(text) as { access_token?: unknown; token?: unknown; expires_in?: unknown; team?: unknown; api_origin?: unknown };
      const token = typeof j.access_token === "string" ? j.access_token : typeof j.token === "string" ? j.token : "";
      if (!token) return undefined;
      return {
        token,
        ...(typeof j.expires_in === "number" && j.expires_in > 0 ? { expiresIn: j.expires_in } : {}),
        ...(typeof j.team === "string" && j.team ? { team: j.team } : {}),
        ...(typeof j.api_origin === "string" && j.api_origin ? { apiOrigin: j.api_origin } : {}),
      };
    } catch {
      return undefined;
    }
  }
  return /\s/.test(text) ? undefined : { token: text };
}

export const runCommand: RunTokenCommand = async (argv) => {
  try {
    const p = Bun.spawn(argv, { stdin: "ignore", stdout: "pipe", stderr: "ignore" });
    const timer = setTimeout(() => p.kill(), 15_000);
    const out = await new Response(p.stdout).text();
    const code = await p.exited;
    clearTimeout(timer);
    return code === 0 ? out : undefined;
  } catch {
    return undefined;
  }
};

/** A token with no stated life is asked for again after this long. */
const DEFAULT_LIFE_S = 300;
/** A token is replaced this long before it runs out. */
const EARLY_S = 60;

export type AccountAuth = {
  /** Whether the bridge signs in by a command (the cmux account) and not a fixed token. */
  readonly byCommand: boolean;
  /** Whether the last run of the command gave no token (cmux is signed out). */
  readonly signedOut: boolean;
  /**
   * Waits up to `waitMs` for the command to give a token: cmux reopens its chats while it starts, and for its
   * first seconds `cmux auth token` has none to print. Answers whether there is one.
   */
  ready(waitMs: number): Promise<boolean>;
  /** Stops keeping the token fresh. */
  close(): void;
};

/**
 * Makes `opts` sign in by `command`: every call carries a fresh token (`opts.token`, which the
 * live socket reads on each connect), a 401 mints a new one and tries once more, and while the
 * bridge runs the token is replaced before it runs out so a socket reconnect has a good one.
 * With a fixed token or no command, `opts` is left as it is.
 */
export function accountAuth(
  opts: ClientOpts,
  command: string[] | undefined,
  deps: {
    run?: RunTokenCommand;
    now?: () => number;
    log?: (line: string) => void;
    retryMs?: number;
    /** This chat's team, pinned before its first request and verified on every mint. */
    team?: string;
    /** Each fresh account token, as it is minted (the bridge hands it to the model route: included models). */
    onToken?: (token: string) => void;
    /**
     * A token the command printed just before this process started (`cmux move` mints it while it reads the app's
     * daemon, CMUX_CLOUD_V2_TOKEN_SEED): the first call goes out with it, no command run. Renewed and replaced on a
     * 401 as a minted one is.
     */
    seed?: Minted;
  } = {},
): AccountAuth {
  const team = deps.team;
  if (team && (!isBackendTeam(team) || opts.token || !command)) {
    throw new Error("Cloud needs a cmux account token for the selected team.");
  }
  if (opts.token || !command) return { byCommand: false, signedOut: false, ready: async () => true, close() {} };
  const run = deps.run ?? runCommand;
  const argv = team ? [...command, "--team", team] : command;
  const now = deps.now ?? Date.now;
  const inner = opts.fetch ?? fetch;
  let goodUntil = 0;
  let minting: Promise<void> | null = null;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let closed = false;
  const state = { signedOut: false };
  // A team set outright (CMUX_CLOUD_V2_TEAM) stays; else the team is the one the app's token acts in, read again
  // with every token (the person switches teams in the app).
  const fixedTeam = team ?? opts.team;
  opts.team = fixedTeam;

  const mint = (): Promise<void> => {
    minting ??= (async () => take(parseMinted(await run(argv))))().finally(() => {
      minting = null;
    });
    return minting;
  };

  function take(minted: Minted | undefined) {
    if (closed) return;
    if (team && minted?.team !== team) minted = undefined;
    state.signedOut = !minted;
    opts.token = minted?.token;
    if (!fixedTeam) opts.team = teamToSend(minted?.team);
    const life = minted ? (minted.expiresIn ?? DEFAULT_LIFE_S) : 0;
    goodUntil = minted ? now() + Math.max(life - EARLY_S, 5) * 1000 : 0;
    deps.log?.(minted ? `auth: account token for ${life}s` : "auth: the token command gave no token");
    if (minted) deps.onToken?.(minted.token);
    if (timer) clearTimeout(timer);
    timer = undefined;
    if (minted && !closed) {
      timer = setTimeout(() => void mint(), Math.max(goodUntil - now(), 1000));
      (timer as { unref?: () => void }).unref?.();
    }
  }
  if (deps.seed) take(deps.seed);

  const send = (input: Parameters<typeof fetch>[0], init: RequestInit | undefined) => {
    const headers = new Headers(init?.headers);
    if (opts.token) headers.set("authorization", `Bearer ${opts.token}`);
    else headers.delete("authorization");
    return inner(input, { ...init, headers });
  };

  opts.fetch = (async (input: Parameters<typeof fetch>[0], init?: RequestInit) => {
    if (now() >= goodUntil) await mint();
    if (team && !opts.token) {
      return Response.json({ error: "cmux could not sign in to the selected Cloud team." }, { status: 401 });
    }
    const first = await send(input, init);
    if (first.status !== 401) return first;
    // The control plane no longer takes this token (it ran out early, or cmux signed in since).
    const before = opts.token;
    await mint();
    return opts.token && opts.token !== before ? send(input, init) : first;
  }) as typeof fetch;

  return {
    byCommand: true,
    get signedOut() {
      return state.signedOut;
    },
    async ready(waitMs) {
      const until = now() + waitMs;
      for (;;) {
        if (closed) return false;
        if (now() >= goodUntil) await mint();
        if (opts.token || closed) return Boolean(opts.token);
        const left = until - now();
        if (left <= 0) return false;
        await new Promise((r) => setTimeout(r, Math.min(deps.retryMs ?? 1000, left)));
      }
    },
    close() {
      closed = true;
      if (timer) clearTimeout(timer);
    },
  };
}
