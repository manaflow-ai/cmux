import { handleMcp } from "../../../packages/client/src/mcp.ts";
import type { Ops } from "../../../packages/client/src/ops.ts";

/**
 * MCP over stdio: one JSON-RPC message per line in, one per line out. Calls run concurrently,
 * so a waiting chat_start does not hold up a chat_interrupt. Returns when stdin ends and every
 * call has answered.
 */
export async function serveStdio(ops: Ops): Promise<void> {
  const pending = new Set<Promise<void>>();
  const write = (v: unknown) => void process.stdout.write(`${JSON.stringify(v)}\n`);
  const one = (line: string) => {
    let msg: unknown;
    try {
      msg = JSON.parse(line);
    } catch {
      return write({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "parse error" } });
    }
    const p: Promise<void> = handleMcp(ops, msg)
      .then((r) => {
        if (r) write(r);
      })
      .catch((e) => write({ jsonrpc: "2.0", id: (msg as { id?: string | number })?.id ?? null, error: { code: -32603, message: String((e as Error).message) } }))
      .finally(() => pending.delete(p));
    pending.add(p);
  };
  const dec = new TextDecoder();
  let buf = "";
  const reader = Bun.stdin.stream().getReader();
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    buf += dec.decode(value, { stream: true });
    for (let nl = buf.indexOf("\n"); nl >= 0; nl = buf.indexOf("\n")) {
      const line = buf.slice(0, nl).trim();
      buf = buf.slice(nl + 1);
      if (line) one(line);
    }
  }
  if (buf.trim()) one(buf.trim());
  await Promise.all(pending);
}
