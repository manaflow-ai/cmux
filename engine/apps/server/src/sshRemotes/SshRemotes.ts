// @effect-diagnostics nodeBuiltinImport:off - the launcher-id resolver the SSH manager takes has no
// Effect context, and the bundle directory beside the running node is found synchronously.
/**
 * SSH remotes run by this engine (cmux has no desktop shell that could do it, see
 * docs/ssh-remotes.md). The engine on the Mac:
 *
 * 1. probes the host and copies its engine bundle for that OS and CPU (`@cmux-engine/ssh/bundle`),
 * 2. starts `<bundle>/node <bundle>/server/bin.mjs serve` there and forwards a local port to it
 *    (`@cmux-engine/ssh/tunnel`, the upstream launcher with the bundle runner),
 * 3. pairs over SSH and keeps the remote bearer token here, never in a client,
 * 4. serves the remote under `/api/cmux/ssh/remotes/<key>/` (http.ts), so the page, the phone
 *    and Chief reach it with their usual credentials for this engine.
 *
 * SSH uses the user's own config, keys and agent. There is no password prompt: a host that needs
 * one gets a clear error that says to add a key.
 */
import * as NodeCrypto from "node:crypto";
import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

import {
  AuthAccessTokenType,
  AuthEnvironmentBootstrapTokenType,
  AuthStandardClientScopes,
  AuthTokenExchangeGrantType,
  type DesktopDiscoveredSshHost,
  type DesktopSshEnvironmentTarget,
} from "@cmux-engine/contracts";
import * as NetService from "@cmux-engine/shared/Net";
import * as SshAuth from "@cmux-engine/ssh/auth";
import {
  REMOTE_BUNDLES_DIR_ENV,
  detectOwnBundle,
  makeBundleRunnerPreparer,
} from "@cmux-engine/ssh/bundle";
import { remoteStateKey, resolveSshTarget } from "@cmux-engine/ssh/command";
import { discoverSshHosts } from "@cmux-engine/ssh/config";
import { SshPasswordPromptError, type SshHostDiscoveryError } from "@cmux-engine/ssh/errors";
import * as SshTunnel from "@cmux-engine/ssh/tunnel";
import * as Clock from "effect/Clock";
import * as Context from "effect/Context";
import type * as Digest from "effect/crypto/Digest";
import type * as SecureRandom from "effect/crypto/SecureRandom";
import * as Effect from "effect/Effect";
import type * as FileSystem from "effect/FileSystem";
import * as Layer from "effect/Layer";
import type * as Path from "effect/Path";
import * as Schema from "effect/Schema";
import * as HttpClient from "effect/http/HttpClient";
import * as HttpClientRequest from "effect/http/HttpClientRequest";
import type * as ChildProcessSpawner from "effect/process/ChildProcessSpawner";

import * as ServerConfig from "../config.ts";

/** Route prefix for the management API and the per-remote proxy. */
export const SSH_REMOTES_ROUTE_PREFIX = "/api/cmux/ssh";

export const sshRemoteProxyPath = (key: string) => `${SSH_REMOTES_ROUTE_PREFIX}/remotes/${key}/`;

/** Any failure adding, reaching or removing a remote, with a message meant for a person. */
export class SshRemoteError extends Schema.TaggedError<SshRemoteError>()("SshRemoteError", {
  reason: Schema.Literals(["ssh", "pairing", "not-found", "internal"]),
  message: Schema.String,
  cause: Schema.optional(Schema.Defect()),
}) {}

export interface SshRemoteEnsured {
  readonly key: string;
  readonly target: DesktopSshEnvironmentTarget;
  /** Path on this engine that serves the remote engine (http.ts). */
  readonly proxyPath: string;
  readonly remotePort: number | null;
  readonly remoteServerKind: "external" | "managed" | null;
  readonly paired: boolean;
}

export interface SshRemoteUpstream {
  readonly key: string;
  readonly httpBaseUrl: string;
  readonly bearerToken: string;
}

export interface SshRemoteSummary {
  readonly key: string;
  readonly target: DesktopSshEnvironmentTarget;
  readonly connected: boolean;
  readonly proxyPath: string;
}

export class SshRemotes extends Context.Service<
  SshRemotes,
  {
    readonly discoverHosts: Effect.Effect<
      ReadonlyArray<DesktopDiscoveredSshHost>,
      SshHostDiscoveryError
    >;
    readonly resolveHost: (alias: string) => Effect.Effect<DesktopSshEnvironmentTarget>;
    readonly ensure: (
      target: DesktopSshEnvironmentTarget,
      options?: { readonly pair?: boolean },
    ) => Effect.Effect<SshRemoteEnsured, SshRemoteError>;
    readonly disconnect: (
      target: DesktopSshEnvironmentTarget,
    ) => Effect.Effect<void, SshRemoteError>;
    readonly list: Effect.Effect<ReadonlyArray<SshRemoteSummary>>;
    /** The live upstream for a proxy key; reconnects a saved remote after a restart. */
    readonly upstream: (key: string) => Effect.Effect<SshRemoteUpstream, SshRemoteError>;
    /** Drops a cached upstream after it stopped answering, so the next request reconnects. */
    readonly forget: (key: string) => Effect.Effect<void>;
  }
>()("cmux-engine/sshRemotes/SshRemotes") {}

type RuntimeServices =
  | ChildProcessSpawner.ChildProcessSpawner
  | Digest.Digest
  | SecureRandom.SecureRandom
  | FileSystem.FileSystem
  | Path.Path
  | HttpClient.HttpClient
  | NetService.NetService;

// The engine has no window to ask for a password, so authentication is the user's keys and
// agent only. Claiming a prompt keeps ssh in BatchMode, which never hangs on a TTY question.
const noPasswordPrompt = SshAuth.SshPasswordPrompt.of({
  isAvailable: true,
  request: Effect.fn("SshAuth.SshPasswordPrompt.request")(function* (request) {
    return yield* new SshPasswordPromptError({
      message: `SSH login to ${request.destination} needs a password or a key passphrase. cmux signs in with your SSH keys and agent only: add a key for this host to ssh-agent (ssh-add) or to your SSH config, check that \`ssh ${request.destination} true\` works in a terminal without a prompt, then try again.`,
    });
  }),
});

const Credential = Schema.Struct({
  target: Schema.Struct({
    alias: Schema.String,
    hostname: Schema.String,
    username: Schema.NullOr(Schema.String),
    port: Schema.NullOr(Schema.Number),
  }),
  bearerToken: Schema.String,
  expiresAtEpochMs: Schema.NullOr(Schema.Number),
});
type Credential = typeof Credential.Type;
const CredentialFile = Schema.Record(Schema.String, Credential);
const decodeCredentialFile = Schema.decodeUnknownOption(Schema.fromJsonString(CredentialFile));
const encodeCredentialFile = Schema.encodeSync(Schema.fromJsonString(CredentialFile));

// Renew a pairing-derived bearer this long before it expires.
const BEARER_RENEW_SKEW_MS = 10 * 60_000;
const REMOTE_HTTP_TIMEOUT_MS = 15_000;

const messageOf = (cause: unknown) =>
  cause instanceof Error || (typeof cause === "object" && cause !== null && "message" in cause)
    ? String((cause as { message: unknown }).message)
    : String(cause);

const sshFailure = (cause: unknown) =>
  new SshRemoteError({ reason: "ssh", message: messageOf(cause), cause });

export const make = Effect.gen(function* () {
  const manager = yield* SshTunnel.SshEnvironmentManager;
  const config = yield* ServerConfig.ServerConfig;
  const runtime = yield* Effect.context<RuntimeServices>();
  const httpClient = yield* HttpClient.HttpClient;

  // Status and JSON body (null when empty or not JSON) of one request to a remote engine.
  const fetchJson = Effect.fn("SshRemotes.fetchJson")(
    function* (request: HttpClientRequest.HttpClientRequest) {
      const response = yield* httpClient.execute(request);
      const body = yield* response.json.pipe(Effect.orElseSucceed((): unknown => null));
      return { status: response.status, body: body as unknown };
    },
    Effect.timeout(REMOTE_HTTP_TIMEOUT_MS),
    Effect.mapError(
      (cause) =>
        new SshRemoteError({
          reason: "pairing",
          message: `The remote cmux engine did not answer: ${messageOf(cause)}`,
          cause,
        }),
    ),
  );
  const storeDir = NodePath.join(config.stateDir, "ssh-remotes");
  const credentialsPath = NodePath.join(storeDir, "credentials.json");

  const readCredentials = (): Record<string, Credential> => {
    try {
      const parsed = decodeCredentialFile(NodeFS.readFileSync(credentialsPath, "utf8"));
      return parsed._tag === "Some" ? { ...parsed.value } : {};
    } catch {
      return {};
    }
  };
  const credentials = readCredentials();
  const writeCredentials = Effect.try({
    try: () => {
      NodeFS.mkdirSync(storeDir, { recursive: true, mode: 0o700 });
      const temporary = `${credentialsPath}.${process.pid}.tmp`;
      NodeFS.writeFileSync(temporary, encodeCredentialFile(credentials), { mode: 0o600 });
      NodeFS.renameSync(temporary, credentialsPath);
    },
    catch: (cause) =>
      new SshRemoteError({
        reason: "internal",
        message: `Could not save the remote machine's credential: ${messageOf(cause)}`,
        cause,
      }),
  });

  // Live tunnels by proxy key: the forwarded local URL of the remote engine.
  const tunnels = new Map<string, string>();

  const withRuntime = <A, E>(
    effect: Effect.Effect<A, E, RuntimeServices | SshAuth.SshPasswordPrompt>,
  ): Effect.Effect<A, E> =>
    effect.pipe(
      Effect.provideService(SshAuth.SshPasswordPrompt, noPasswordPrompt),
      Effect.provide(runtime),
    );

  const sessionIsValid = (httpBaseUrl: string, bearerToken: string) =>
    fetchJson(
      HttpClientRequest.get(new URL("api/auth/session", httpBaseUrl)).pipe(
        HttpClientRequest.bearerToken(bearerToken),
      ),
    ).pipe(
      Effect.map(({ status, body }) => {
        if (status !== 200 || typeof body !== "object" || body === null) return false;
        const session = body as {
          authenticated?: unknown;
          scopes?: unknown;
          permissions?: unknown;
        };
        const granted = Array.isArray(session.permissions)
          ? session.permissions
          : Array.isArray(session.scopes)
            ? session.scopes
            : [];
        return (
          session.authenticated === true &&
          AuthStandardClientScopes.every((scope) => granted.includes(scope))
        );
      }),
      Effect.orElseSucceed(() => false),
    );

  const exchangePairingCredential = Effect.fn("SshRemotes.exchangePairingCredential")(function* (
    httpBaseUrl: string,
    credential: string,
  ) {
    const { status, body } = yield* fetchJson(
      HttpClientRequest.post(new URL("oauth/token", httpBaseUrl)).pipe(
        HttpClientRequest.bodyUrlParams({
          grant_type: AuthTokenExchangeGrantType,
          subject_token: credential,
          subject_token_type: AuthEnvironmentBootstrapTokenType,
          requested_token_type: AuthAccessTokenType,
          scope: AuthStandardClientScopes.join(" "),
          client_name: "cmux engine (SSH remote)",
        }),
      ),
    );
    const token = body as { access_token?: unknown; expires_in?: unknown } | null;
    if (status !== 200 || typeof token?.access_token !== "string") {
      return yield* new SshRemoteError({
        reason: "pairing",
        message: `The remote cmux engine refused this Mac's pairing (HTTP ${status}).`,
      });
    }
    const expiresIn = typeof token.expires_in === "number" ? token.expires_in : null;
    return {
      bearerToken: token.access_token,
      expiresAtEpochMs:
        expiresIn === null ? null : (yield* Clock.currentTimeMillis) + expiresIn * 1000,
    };
  });

  const ensure = Effect.fn("SshRemotes.ensure")(function* (
    target: DesktopSshEnvironmentTarget,
    options?: { readonly pair?: boolean },
  ) {
    const key = yield* withRuntime(remoteStateKey(target));
    const bootstrap = yield* withRuntime(
      manager.ensureEnvironment(target, { issuePairingToken: false }),
    ).pipe(Effect.mapError(sshFailure));
    const stored = credentials[key];
    const now = yield* Clock.currentTimeMillis;
    const fresh =
      stored !== undefined &&
      (stored.expiresAtEpochMs === null || stored.expiresAtEpochMs - now > BEARER_RENEW_SKEW_MS) &&
      (yield* sessionIsValid(bootstrap.httpBaseUrl, stored.bearerToken));
    let paired = false;
    if (!fresh || options?.pair === true) {
      const pairing = yield* withRuntime(
        manager.ensureEnvironment(target, { issuePairingToken: true }),
      ).pipe(Effect.mapError(sshFailure));
      if (pairing.pairingToken === null) {
        return yield* new SshRemoteError({
          reason: "pairing",
          message: "The remote cmux engine did not issue a pairing credential.",
        });
      }
      const access = yield* exchangePairingCredential(pairing.httpBaseUrl, pairing.pairingToken);
      credentials[key] = { target, ...access };
      yield* writeCredentials;
      paired = true;
    }
    tunnels.set(key, bootstrap.httpBaseUrl);
    yield* Effect.logInfo("ssh.remote.ready", {
      key,
      alias: target.alias,
      hostname: target.hostname,
      remotePort: bootstrap.remotePort ?? null,
      remoteServerKind: bootstrap.remoteServerKind ?? null,
      paired,
    });
    return {
      key,
      target: bootstrap.target,
      proxyPath: sshRemoteProxyPath(key),
      remotePort: bootstrap.remotePort ?? null,
      remoteServerKind: bootstrap.remoteServerKind ?? null,
      paired,
    } satisfies SshRemoteEnsured;
  });

  const disconnect = Effect.fn("SshRemotes.disconnect")(function* (
    target: DesktopSshEnvironmentTarget,
  ) {
    const key = yield* withRuntime(remoteStateKey(target));
    tunnels.delete(key);
    // Forget the remote before the stop: a failed stop must not leave a listed remote whose
    // proxy requests wait for readiness on a dying server.
    if (credentials[key] !== undefined) {
      delete credentials[key];
      yield* writeCredentials;
    }
    yield* withRuntime(manager.disconnectEnvironment(target)).pipe(Effect.mapError(sshFailure));
  });

  const upstream = Effect.fn("SshRemotes.upstream")(function* (key: string) {
    const stored = credentials[key];
    if (stored === undefined) {
      return yield* new SshRemoteError({
        reason: "not-found",
        message: "This engine has no remote machine with that key. Add the machine again.",
      });
    }
    let httpBaseUrl = tunnels.get(key);
    const now = yield* Clock.currentTimeMillis;
    const expiring =
      stored.expiresAtEpochMs !== null && stored.expiresAtEpochMs - now < BEARER_RENEW_SKEW_MS;
    if (httpBaseUrl === undefined || expiring) {
      yield* ensure(stored.target, { pair: expiring });
      httpBaseUrl = tunnels.get(key);
    }
    const current = credentials[key];
    if (httpBaseUrl === undefined || current === undefined) {
      return yield* new SshRemoteError({
        reason: "internal",
        message: "The remote machine connected but has no forwarded port.",
      });
    }
    return { key, httpBaseUrl, bearerToken: current.bearerToken } satisfies SshRemoteUpstream;
  });

  return SshRemotes.of({
    discoverHosts: withRuntime(discoverSshHosts({})),
    resolveHost: Effect.fn("SshRemotes.resolveHost")(function* (alias) {
      return yield* withRuntime(resolveSshTarget(alias)).pipe(
        Effect.orElseSucceed(() => ({ alias, hostname: alias, username: null, port: null })),
      );
    }),
    ensure,
    disconnect,
    list: Effect.sync(() =>
      Object.entries(credentials).map(([key, credential]) => ({
        key,
        target: credential.target,
        connected: tunnels.has(key),
        proxyPath: sshRemoteProxyPath(key),
      })),
    ),
    upstream,
    forget: Effect.fn("SshRemotes.forget")((key) => Effect.sync(() => void tunnels.delete(key))),
  });
});

// Remote servers record this id as their owner, so it outlives restarts and edits of a host.
const readOrCreateLauncherId = (filePath: string) =>
  Effect.sync((): string | null => {
    try {
      const stored = NodeFS.readFileSync(filePath, "utf8").trim();
      if (/^[0-9a-f]{32}$/u.test(stored)) return stored;
    } catch {
      // Created below.
    }
    const launcherId = NodeCrypto.randomUUID().replace(/-/g, "");
    try {
      NodeFS.mkdirSync(NodePath.dirname(filePath), { recursive: true, mode: 0o700 });
      NodeFS.writeFileSync(filePath, `${launcherId}\n`, { mode: 0o600 });
    } catch {
      return null;
    }
    return launcherId;
  });

/** `CMUX_ENGINE_REMOTE_BUNDLES_DIR`, else `engine-remotes` beside the app's `engine` bundle. */
export function resolveRemoteBundlesDir(env: NodeJS.ProcessEnv = process.env): string | null {
  const configured = env[REMOTE_BUNDLES_DIR_ENV]?.trim();
  if (configured) return configured;
  const own = detectOwnBundle();
  if (own === null) return null;
  const beside = NodePath.join(NodePath.dirname(own.dir), "engine-remotes");
  return NodeFS.existsSync(beside) ? beside : null;
}

export const layer = Layer.unwrap(
  Effect.gen(function* () {
    const config = yield* ServerConfig.ServerConfig;
    const storeDir = NodePath.join(config.stateDir, "ssh-remotes");
    const launcherIdPath = NodePath.join(storeDir, "launcher-id");
    const bundleOptions = {
      bundlesDir: resolveRemoteBundlesDir(),
      ownBundle: detectOwnBundle(),
      cacheDir: NodePath.join(storeDir, "bundle-archives"),
    };
    yield* Effect.logInfo("ssh.remotes.bundles", {
      bundlesDir: bundleOptions.bundlesDir,
      ownBundle: bundleOptions.ownBundle,
    });
    return Layer.effect(SshRemotes, make).pipe(
      Layer.provide(
        SshTunnel.SshEnvironmentManager.layer({
          prepareRemoteRunner: makeBundleRunnerPreparer(bundleOptions),
          resolveLauncherId: readOrCreateLauncherId(launcherIdPath),
        }),
      ),
    );
  }),
).pipe(Layer.provide(NetService.layer));
