import { Signer } from "@aws-sdk/rds-signer";
import { awsCredentialsProvider } from "@vercel/oidc-aws-credentials-provider";
import { attachDatabasePool } from "@vercel/functions";
import { drizzle as drizzleNodePg } from "drizzle-orm/node-postgres";
import { drizzle } from "drizzle-orm/postgres-js";
import { Client, Pool, Query as PgQuery } from "pg";
import postgres, { type Sql } from "postgres";
import { cloudDbConfig, cloudDbConfigKey, type CloudDbAwsRdsIamConfig } from "./config";
import { currentCloudDbQuerySignal } from "./queryScope";
import { tagCloudDbQuery } from "./queryTags";
import { observePostgresJsQueryTiming, onPostgresJsQuerySent } from "./queryTiming";
import * as schema from "./schema";

function createPostgresJsDb(sql: Sql) {
  installPostgresJsQueryCancellation(sql);
  return drizzle({ client: sql, schema });
}

type CloudDb = ReturnType<typeof createPostgresJsDb>;
type CloudDbState = {
  db: CloudDb;
  close: () => Promise<void>;
  /** Closes the client without waiting on its queries; see discardCloudDb. */
  abandon: () => Promise<void>;
  /** Opens one pooled connection ahead of the first query; see preconnectCloudDb. */
  warm: () => Promise<void>;
  key: string;
};

const globalForDb = globalThis as typeof globalThis & {
  __cmuxCloudDb?: CloudDbState;
};

/**
 * How long an RDS pool request waits for a connection: a new connect (IAM
 * token fetch, TCP and TLS, auth) or a free pooled client. Without it a connect
 * that never finished, and every request queued behind the full pool, waited
 * until Vercel killed the function at maxDuration (960 s on the VM routes).
 * Past it the query fails and the route answers its retryable database error.
 * Kept inside the VM list's 20 s database budget.
 */
export const CLOUD_DB_CONNECT_TIMEOUT_MS = 10_000;

export function createAwsRdsIamPool(
  config: CloudDbAwsRdsIamConfig,
  overrides: Partial<ConstructorParameters<typeof Pool>[0] & object> = {},
): Pool {
  return new Pool({
    ...awsRdsConnectionOptions(config),
    max: config.poolMax,
    connectionTimeoutMillis: CLOUD_DB_CONNECT_TIMEOUT_MS,
    ...overrides,
    Client: overrides.Client ?? CancellableRdsClient,
  });
}

type CancellablePostgresQuery = {
  cancel(): unknown;
  /** postgres.js's own cancel for this query; `cancel()` clears it after one use. */
  canceller?: ((query: unknown) => unknown) | null;
  then: Promise<unknown>["then"];
};

/**
 * PostgreSQL drops a cancel request that reaches the backend while it is
 * still reading the query off the socket (it only cancels a running
 * statement), and the cancel travels on its own new connection, so it can
 * overtake the query it is meant to stop. Until the query settles, the
 * cancel is sent again at this interval.
 */
export const POSTGRES_JS_CANCEL_RESEND_MS = 100;
/** Resends after the first cancel, ~3 s in all; past that the query runs. */
export const POSTGRES_JS_CANCEL_RESENDS = 30;

function installPostgresJsQueryCancellation(sql: Sql): void {
  const originalUnsafe = sql.unsafe;
  let currentUnsafe = originalUnsafe;
  const wrappedUnsafe = (...args: Parameters<typeof originalUnsafe>) => {
    // Every statement carries the SQLCommenter tags for its request or job,
    // so Insights attributes load to a route instead of to `postgres.js`.
    const [statement, ...rest] = args;
    const tagged = [tagCloudDbQuery(statement), ...rest] as Parameters<typeof originalUnsafe>;
    const query = currentUnsafe(...tagged) as unknown as CancellablePostgresQuery;
    observePostgresJsQueryTiming(query);
    const signal = currentCloudDbQuerySignal();
    if (signal) watchPostgresJsQuery(query, signal);
    return query;
  };
  // postgres.js recreates the scoped SQL methods when it enters a transaction.
  // An accessor keeps the cancellation wrapper around the latest method.
  Object.defineProperty(sql, "unsafe", {
    configurable: true,
    enumerable: true,
    get: () => wrappedUnsafe,
    set: (next: typeof originalUnsafe) => {
      currentUnsafe = next;
    },
  });
}

/**
 * Cancels a query when its signal aborts. postgres.js wedges the pooled
 * connection when a query is cancelled before it is sent (every later query
 * on that connection hangs), so an abort that arrives first is held until
 * postgres.js sends the query, and only then cancels it. The cancel is sent
 * again until the query settles (see POSTGRES_JS_CANCEL_RESEND_MS).
 * Exported for tests.
 */
export function watchPostgresJsQuery(
  query: CancellablePostgresQuery,
  signal: AbortSignal,
): void {
  let settled = false;
  let sent = false;
  let abortPending = false;
  let resends = 0;
  let resendTimer: ReturnType<typeof setTimeout> | undefined;
  // Captured now: `query.cancel()` clears it, and a resend needs it again.
  const canceller = typeof query.canceller === "function" ? query.canceller : undefined;
  const cleanup = () => {
    if (settled) return;
    settled = true;
    if (resendTimer) clearTimeout(resendTimer);
    signal.removeEventListener("abort", abort);
  };
  const cancel = () => {
    resendTimer = undefined;
    if (settled) return;
    try {
      const sentCancel = canceller ? canceller(query) : query.cancel();
      void Promise.resolve(sentCancel).catch(() => undefined);
    } catch {
      // The query may settle between the abort and cancellation call.
    }
    // A cancel that reached the backend before the statement started is
    // dropped by PostgreSQL: send it again until the query settles.
    if (!canceller || resends >= POSTGRES_JS_CANCEL_RESENDS) return;
    resends += 1;
    resendTimer = setTimeout(cancel, POSTGRES_JS_CANCEL_RESEND_MS);
    (resendTimer as { unref?: () => void }).unref?.();
  };
  const abort = () => {
    if (settled) return;
    if (!sent) {
      abortPending = true;
      return;
    }
    cancel();
  };
  const observable = onPostgresJsQuerySent(query, () => {
    sent = true;
    // Cancelled from inside the send it would still be unsent: cancel on
    // the next turn, once postgres.js has written it.
    if (abortPending) setImmediate(cancel);
  });
  // Without a send signal there is no safe moment to cancel: the query runs.
  if (!observable) return;
  signal.addEventListener("abort", abort, { once: true });
  // `then` hands the query to postgres.js, which sends it.
  void query.then(cleanup, cleanup);
  if (signal.aborted) abort();
}

class CancellableRdsClient extends Client {}

type RawPgQueryMethod = (
  config: unknown,
  values?: unknown,
  callback?: unknown,
) => unknown;

type PgClientInternals = {
  _activeQuery: unknown;
  _queryQueue: unknown[];
};

type PgQueryInternals = PgQuery & {
  callback?: (...args: unknown[]) => unknown;
};

const rawPgQuery = Client.prototype.query as unknown as RawPgQueryMethod;
CancellableRdsClient.prototype.query = function(
  this: CancellableRdsClient,
  config: unknown,
  values?: unknown,
  callback?: unknown,
): unknown {
  const signal = currentCloudDbQuerySignal();
  if (!signal) return rawPgQuery.call(this, config, values, callback);
  // Drizzle submits strings and query configs. Preserve other pg submittables
  // such as QueryStream and COPY objects without trying to reconstruct them.
  if (
    typeof config === "object" &&
    config !== null &&
    "submit" in config &&
    typeof (config as { submit?: unknown }).submit === "function" &&
    !(config instanceof PgQuery)
  ) {
    return rawPgQuery.call(this, config, values, callback);
  }
  const internals = this as unknown as PgClientInternals;
  const activeBefore = internals._activeQuery;
  const queuedBefore = new Set(internals._queryQueue);
  const result = rawPgQuery.call(this, config, values, callback);
  const query = findSubmittedPgQuery(internals, activeBefore, queuedBefore, config);
  if (query) watchRdsQuery(this, query, signal);
  return result;
} as unknown as Client["query"];

function findSubmittedPgQuery(
  client: PgClientInternals,
  activeBefore: unknown,
  queuedBefore: ReadonlySet<unknown>,
  config: unknown,
): PgQuery | undefined {
  if (config instanceof PgQuery) return config;
  if (client._activeQuery !== activeBefore && client._activeQuery instanceof PgQuery) {
    return client._activeQuery;
  }
  for (let index = client._queryQueue.length - 1; index >= 0; index -= 1) {
    const query = client._queryQueue[index];
    if (!queuedBefore.has(query) && query instanceof PgQuery) return query;
  }
  return undefined;
}

function watchRdsQuery(
  client: CancellableRdsClient,
  query: PgQuery,
  signal: AbortSignal,
): () => void {
  let settled = false;
  const cleanup = () => {
    if (settled) return;
    settled = true;
    signal.removeEventListener("abort", abort);
  };
  const callback = (query as PgQueryInternals).callback;
  if (typeof callback === "function") {
    (query as PgQueryInternals).callback = (...args) => {
      cleanup();
      return callback(...args);
    };
  }
  const abort = () => {
    if (settled) return;
    try {
      // A pool client owns no other application work. Closing it after sending
      // the cancel packet guarantees a stalled socket cannot be reused.
      (client as CancellableRdsClient & {
        cancel(client: CancellableRdsClient, query: PgQuery): void;
      }).cancel(client, query);
    } catch {
      // Fall through to end(), which also interrupts a query that never sent.
    }
    try {
      void client.end().catch(() => undefined);
    } catch {
      // A custom client can throw while closing; cancellation already ran.
    }
  };
  query.once("end", cleanup);
  query.once("error", cleanup);
  signal.addEventListener("abort", abort, { once: true });
  if (signal.aborted) abort();
  return cleanup;
}

/** Creates an independently closable RDS client for bounded probes. */
export function createAwsRdsIamClient(
  config: CloudDbAwsRdsIamConfig,
  overrides: Partial<ConstructorParameters<typeof Client>[0] & object> = {},
): Client {
  return new Client({
    ...awsRdsConnectionOptions(config),
    ...overrides,
  });
}

function awsRdsConnectionOptions(config: CloudDbAwsRdsIamConfig) {
  const signer = new Signer({
    hostname: config.host,
    port: config.port,
    username: config.user,
    region: config.awsRegion,
    credentials: awsCredentialsProvider({
      roleArn: config.awsRoleArn,
      clientConfig: { region: config.awsRegion },
    }),
  });

  return {
    host: config.host,
    port: config.port,
    user: config.user,
    database: config.database,
    password: () => signer.getAuthToken(),
    ssl: {
      rejectUnauthorized: config.sslRejectUnauthorized,
      ...(config.sslCaPem ? { ca: config.sslCaPem } : {}),
    },
  };
}

export function cloudDb(): CloudDb {
  const config = cloudDbConfig();
  const key = cloudDbConfigKey(config);

  if (globalForDb.__cmuxCloudDb?.key === key) {
    return globalForDb.__cmuxCloudDb.db;
  }

  if (config.driver === "aws-rds-iam") {
    const pool = createAwsRdsIamPool(config);
    attachDatabasePool(pool);
    const db = drizzleNodePg({ client: pool, schema }) as unknown as CloudDb;
    globalForDb.__cmuxCloudDb = {
      db,
      close: () => pool.end(),
      // node-postgres has no forced end: idle clients close now, and a
      // checked-out client closes when its query settles.
      abandon: () => pool.end(),
      warm: coalesceWarm(async () => {
        const client = await pool.connect();
        client.release();
      }),
      key,
    };
    return db;
  }

  const sql = postgres(config.url, {
    max: config.poolMax,
    prepare: false,
  });
  const db = createPostgresJsDb(sql);
  globalForDb.__cmuxCloudDb = {
    db,
    close: () => sql.end(),
    abandon: () => sql.end({ timeout: CLOUD_DB_DISCARD_GRACE_SECONDS }),
    warm: coalesceWarm(async () => {
      await sql`select 1`;
    }),
    key,
  };
  return db;
}

/**
 * This process's database client, opened if needed, or undefined when no
 * database is configured. For callers that only need a handle to compare
 * against later (see discardCloudDb), where a missing database is the read's
 * own error to report, not theirs.
 */
export function cloudDbIfConfigured(): CloudDb | undefined {
  try {
    return cloudDb();
  } catch {
    return undefined;
  }
}

/** How long a discarded postgres.js client lets its in-flight queries finish before it drops their sockets. */
const CLOUD_DB_DISCARD_GRACE_SECONDS = 5;

/**
 * How long a discarded client keeps serving the requests already using it
 * before it is closed. Other requests' queries and transactions on the old
 * pool get this long to finish; only connections still stuck past it are cut.
 */
const CLOUD_DB_DISCARD_CLOSE_AFTER_MS = 60_000;

/**
 * Drops `db`, the client a timed-out read was using, so the next query opens a
 * new one. Does nothing if `db` is no longer this process's client: a later
 * timeout from a read that queued on the same dead pool must not drop the
 * fresh pool another request has opened since.
 *
 * For a pool that stopped answering: a query queued behind wedged
 * connections is never sent, so no abort or deadline reaches it, and every
 * later query on the same pool queues behind it too. New queries go to a new
 * client at once; the old one is closed in the background after a grace
 * (postgres.js then allows a few more seconds for in-flight queries).
 */
export function discardCloudDb(
  db: CloudDb | undefined,
  { closeAfterMs = CLOUD_DB_DISCARD_CLOSE_AFTER_MS }: { readonly closeAfterMs?: number } = {},
): void {
  const state = globalForDb.__cmuxCloudDb;
  if (!db || !state || state.db !== db) return;
  globalForDb.__cmuxCloudDb = undefined;
  const timer = setTimeout(() => {
    void state.abandon().catch(() => undefined);
  }, closeAfterMs);
  (timer as { unref?: () => void }).unref?.();
}

/**
 * Runs the warm-up once per process: every caller shares the first attempt's
 * promise, and a failed attempt is forgotten so the next call can retry. A
 * burst of requests, authenticated or not, therefore costs one connection,
 * and a warm process never re-runs the probe query.
 */
function coalesceWarm(run: () => Promise<void>): () => Promise<void> {
  let inFlight: Promise<void> | null = null;
  return () => {
    inFlight ??= run().catch((error: unknown) => {
      inFlight = null;
      throw error;
    });
    return inFlight;
  };
}

/**
 * Open a database connection before a route needs one. A cold invocation
 * paid ~95 ms of TCP+TLS plus an STS round trip for the RDS IAM token inside
 * the first query (`pg-pool.connect` on the create span); a route fires this
 * while it is still verifying the caller so that cost overlaps auth instead
 * of following it. Best effort, never awaited for correctness, and after the
 * first success a no-op for the life of the process, so calling it ahead of
 * auth cannot amplify an unauthenticated burst beyond one pooled connection.
 */
export function preconnectCloudDb(): Promise<void> {
  try {
    cloudDb();
    return globalForDb.__cmuxCloudDb?.warm().catch(() => undefined) ?? Promise.resolve();
  } catch {
    // No database configured (tests, offline builds): the first query reports it.
    return Promise.resolve();
  }
}

/**
 * Runs the small database probe used by the coderouter health endpoint.
 *
 * The normal Drizzle client deliberately has no per-query deadline because
 * application queries have different budgets. This probe uses the underlying
 * driver instead: postgres.js exposes cancellation on its pending query, and
 * node-postgres gets a per-query read timeout. The caller's abort signal is
 * checked before and after the driver operation so the health wrapper can
 * stop waiting without retaining an unbounded probe.
 */
export async function pingCloudDb(
  signal: AbortSignal,
  timeoutMs: number,
): Promise<void> {
  const config = cloudDbConfig();
  if (config.driver === "url") {
    const sql = postgres(config.url, {
      max: 1,
      prepare: false,
      connect_timeout: Math.max(1, Math.ceil(timeoutMs / 1_000)),
      idle_timeout: 1,
    });
    // The deadline is set with `set local` inside an explicit transaction
    // rather than as a startup parameter: PgBouncer in transaction pooling
    // mode (the production pooled URL) rejects `statement_timeout` in the
    // startup options with "unsupported startup parameter", and a plain
    // session-level `set` would leak onto the shared server connection.
    // One simple-protocol query keeps `query.cancel()` available for aborts.
    const statementTimeoutMs = Math.max(1, Math.floor(timeoutMs));
    const query = sql.unsafe(
      `begin; set local statement_timeout = ${statementTimeoutMs}; select 1; commit`,
    );
    const cancel = () => {
      try {
        query.cancel();
      } catch {
        // The query may have settled between the abort and cancellation call.
      }
    };
    if (signal.aborted) cancel();
    signal.addEventListener("abort", cancel, { once: true });
    try {
      await query;
      if (signal.aborted) throw abortedDatabaseProbe();
    } finally {
      signal.removeEventListener("abort", cancel);
      await sql.end({ timeout: Math.max(1, Math.ceil(timeoutMs / 1_000)) }).catch(() => undefined);
    }
    return;
  }

  const client = createAwsRdsIamClient(config, {
    connectionTimeoutMillis: Math.max(1, Math.floor(timeoutMs)),
    query_timeout: Math.max(1, Math.floor(timeoutMs)),
    statement_timeout: Math.max(1, Math.floor(timeoutMs)),
  });
  let closePromise: Promise<void> | undefined;
  const close = () => {
    closePromise ??= client.end().catch(() => undefined);
    return closePromise;
  };
  const abort = () => {
    // This client belongs only to this probe, so closing its socket is a safe
    // and immediate cancellation for both connection and query phases.
    void close();
  };
  signal.addEventListener("abort", abort, { once: true });
  try {
    if (signal.aborted) throw abortedDatabaseProbe();
    await client.connect();
    if (signal.aborted) throw abortedDatabaseProbe();
    await client.query({ text: "select 1" });
    if (signal.aborted) throw abortedDatabaseProbe();
  } finally {
    signal.removeEventListener("abort", abort);
    await close();
  }
}

function abortedDatabaseProbe(): DOMException {
  return new DOMException("database probe aborted", "AbortError");
}

export async function closeCloudDbForTests(): Promise<void> {
  const state = globalForDb.__cmuxCloudDb;
  globalForDb.__cmuxCloudDb = undefined;
  await state?.close();
}
