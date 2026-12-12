// The slice of the Workers / Durable Objects API this package uses, as structural types.
// Declared here instead of pulling in the platform's global type package, whose globals
// (Request, Response, WebSocket) collide with the Bun and DOM types the rest of cloud-ts is
// checked against.

export type SqlBinding = string | number | null | ArrayBuffer;

export interface SqlCursor<T> {
  toArray(): T[];
  readonly rowsRead: number;
  readonly rowsWritten: number;
}

export interface SqlStorage {
  exec<T = Record<string, unknown>>(query: string, ...bindings: SqlBinding[]): SqlCursor<T>;
  readonly databaseSize: number;
}

export interface DurableObjectStorage {
  readonly sql: SqlStorage;
  transactionSync<T>(fn: () => T): T;
  getAlarm(): Promise<number | null>;
  setAlarm(at: number): Promise<void>;
  deleteAlarm(): Promise<void>;
}

/** A server-side socket accepted with `acceptWebSocket`: it outlives the object's memory. */
export interface HibernatableSocket {
  send(data: string | ArrayBuffer): void;
  close(code?: number, reason?: string): void;
  serializeAttachment(value: unknown): void;
  deserializeAttachment(): unknown;
  readonly readyState: number;
}

export interface DurableObjectState {
  readonly id: { toString(): string; readonly name?: string };
  readonly storage: DurableObjectStorage;
  blockConcurrencyWhile<T>(fn: () => Promise<T>): Promise<T>;
  acceptWebSocket(ws: HibernatableSocket, tags?: string[]): void;
  getWebSockets(tag?: string): HibernatableSocket[];
  waitUntil(p: Promise<unknown>): void;
}

export interface DurableObjectStub {
  fetch(req: Request): Promise<Response>;
}

export interface DurableObjectNamespace {
  idFromName(name: string): unknown;
  get(id: unknown): DurableObjectStub;
}

export interface AssetsBinding {
  fetch(req: Request): Promise<Response>;
}

/** Bindings and vars from the deploy config. Vars and secrets are the string values. */
export type Env = {
  TEAM: DurableObjectNamespace;
  ASSETS?: AssetsBinding;
} & Record<string, unknown>;

export interface ExecutionContext {
  waitUntil(p: Promise<unknown>): void;
}

declare global {
  // Provided by the edge runtime only.
  // eslint-disable-next-line no-var
  var WebSocketPair: (new () => { 0: HibernatableSocket; 1: HibernatableSocket }) | undefined;
}

/** A 101 answer that hands `client` to the caller; the runtime keeps `server`. */
export function upgradeResponse(headers?: Record<string, string>): { server: HibernatableSocket; response: Response } {
  const Pair = globalThis.WebSocketPair;
  if (!Pair) throw new Error("WebSocketPair is only available on the edge runtime");
  const pair = new Pair();
  const response = new Response(null, { status: 101, webSocket: pair[0], ...(headers ? { headers } : {}) } as ResponseInit);
  return { server: pair[1], response };
}

/** The string-valued bindings (vars and secrets), as the env the features see. */
export function stringEnv(env: Record<string, unknown>): Record<string, string | undefined> {
  const out: Record<string, string | undefined> = {};
  for (const [k, v] of Object.entries(env)) if (typeof v === "string") out[k] = v;
  return out;
}
