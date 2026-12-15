// One shared Vite dev server of a run (sharedServers.serve.ts starts it with the config's key as its argument):
// the server a test file would have started with the same options, listening until the broker stops it.
// Prints `LISTENING {address, family, port}` once it listens.
import { createServer } from "vite";
import type { ViteKey } from "./sharedServers";

const key = JSON.parse(process.argv[2] ?? "{}") as ViteKey;
const server = await createServer({
  configFile: key.configFile,
  ...(key.root === undefined ? {} : { root: key.root }),
  ...(key.mode === undefined ? {} : { mode: key.mode }),
  // The options a file's own server takes (agent-pane-send-one-rise.test.ts and the rest): any free port, no
  // watcher (no file changes under a test run), errors only.
  server: {
    port: 0,
    ...(key.host === undefined ? {} : { host: key.host }),
    strictPort: false,
    watch: { ignored: () => true },
  },
  logLevel: "error",
});
await server.listen();
const address = server.httpServer!.address() as { address: string; family: string | number; port: number };
const family = address.family === 6 || address.family === "IPv6" ? "IPv6" : "IPv4";
console.log(`LISTENING ${JSON.stringify({ address: address.address, family, port: address.port })}`);

let closing = false;
const stop = async () => {
  if (closing) return;
  closing = true;
  await Promise.race([server.close(), Bun.sleep(5_000)]);
  process.exit(0);
};
process.on("SIGTERM", stop);
process.on("SIGINT", stop);
// The broker gone ends this server too.
const parent = process.ppid;
setInterval(() => {
  if (process.ppid !== parent) void stop();
}, 2_000).unref();
