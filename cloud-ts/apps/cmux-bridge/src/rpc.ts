// JSON-RPC 2.0 over newline-delimited JSON, the framing ACP uses on stdio. One peer serves
// requests from the other side and sends its own (the bridge asks cmux for permission answers).

export type Json = Record<string, unknown>;
export type RpcHandler = (method: string, params: Json) => Promise<unknown> | unknown;

export class RpcError extends Error {
  constructor(
    readonly code: number,
    message: string,
    readonly data?: unknown,
  ) {
    super(message);
  }
}

export class RpcPeer {
  private nextId = 1;
  private pending = new Map<number | string, { resolve: (v: unknown) => void; reject: (e: Error) => void }>();
  private buf = "";
  onRequest: RpcHandler = () => {
    throw new RpcError(-32601, "method not found");
  };
  onNotify: (method: string, params: Json) => void = () => {};
  onClose: () => void = () => {};

  constructor(private readonly write: (line: string) => void) {}

  /** Feed bytes read from the other side. */
  feed(chunk: string) {
    this.buf += chunk;
    let nl: number;
    while ((nl = this.buf.indexOf("\n")) >= 0) {
      const line = this.buf.slice(0, nl).trim();
      this.buf = this.buf.slice(nl + 1);
      if (line) this.dispatch(line);
    }
  }

  /** The other side went away: every request still waiting fails. */
  closed() {
    for (const p of this.pending.values()) p.reject(new Error("peer closed"));
    this.pending.clear();
    this.onClose();
  }

  private send(o: Json) {
    this.write(`${JSON.stringify(o)}\n`);
  }

  private dispatch(line: string) {
    let m: Json;
    try {
      m = JSON.parse(line) as Json;
    } catch {
      return;
    }
    if (typeof m.method === "string") {
      const method = m.method;
      const params = (m.params ?? {}) as Json;
      if (m.id === undefined || m.id === null) return void this.onNotify(method, params);
      const id = m.id;
      Promise.resolve()
        .then(() => this.onRequest(method, params))
        .then(
          (result) => this.send({ jsonrpc: "2.0", id, result: result ?? {} }),
          (e: unknown) => {
            const err = e instanceof RpcError ? e : new RpcError(-32603, e instanceof Error ? e.message : String(e));
            this.send({
              jsonrpc: "2.0",
              id,
              error: { code: err.code, message: err.message, ...(err.data === undefined ? {} : { data: err.data }) },
            });
          },
        );
      return;
    }
    const p = this.pending.get(m.id as number);
    if (!p) return;
    this.pending.delete(m.id as number);
    const error = m.error as Json | undefined;
    if (error) p.reject(new RpcError(Number(error.code ?? -32603), String(error.message ?? "error"), error.data));
    else p.resolve(m.result);
  }

  request<T = Json>(method: string, params: Json): Promise<T> {
    const id = this.nextId++;
    return new Promise<T>((resolve, reject) => {
      this.pending.set(id, { resolve: resolve as (v: unknown) => void, reject });
      this.send({ jsonrpc: "2.0", id, method, params });
    });
  }

  notify(method: string, params: Json) {
    this.send({ jsonrpc: "2.0", method, params });
  }
}
