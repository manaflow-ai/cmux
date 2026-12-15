// One shared Vite dev server of a run (sharedServers.serve.ts starts it with the config's key as its argument):
// the server a test file would have started with the same options, listening until the broker stops it.
// Prints `LISTENING {address, family, port}` once it listens.
import { createServer, type Plugin, type ViteDevServer } from "vite";
import { SHARED_CONTROL, type ViteKey } from "./sharedServers";

// What a file's warm-up read off its own server (galleryFrame.ts), answered for the stand-in it now gets
// (sharedServers.ts viteStandIn): POST settle waits for this server's requests and dependency optimizer to go
// idle; both routes answer how many full-page reloads it has sent.
let reloads = 0;
async function settle(server: ViteDevServer) {
  const client = server.environments.client;
  for (;;) {
    await client.waitForRequestsIdle();
    const pending = Object.values(client.depsOptimizer?.metadata.discovered ?? {})
      .map((dep) => dep.processing)
      .filter((processing): processing is Promise<void> => processing !== undefined);
    if (pending.length === 0) break;
    await Promise.all(pending);
  }
  // A reload the optimizer sends for what it just bundled goes out a few microtasks later.
  await new Promise((resolve) => setImmediate(resolve));
}
const control: Plugin = {
  name: "cmux-shared-server-control",
  configureServer(server) {
    const hot = server.environments.client.hot;
    const send = hot.send;
    hot.send = ((...args: Parameters<typeof send>) => {
      if ((args[0] as { type?: string } | undefined)?.type === "full-reload") reloads += 1;
      return (send as (...args: unknown[]) => void).apply(hot, args);
    }) as typeof send;
    server.middlewares.use(SHARED_CONTROL, (request, response) => {
      const done = () => {
        response.setHeader("content-type", "application/json");
        response.end(JSON.stringify({ reloads }));
      };
      if (request.url?.startsWith("/settle")) {
        settle(server).then(done, (error: unknown) => {
          response.statusCode = 500;
          response.end(String(error));
        });
      } else done();
    });
  },
};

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
  plugins: [control],
});
await server.listen();
const address = server.httpServer!.address() as { address: string; family: string | number; port: number };
const family = address.family === 6 || address.family === "IPv6" ? "IPv6" : "IPv4";
console.log(`LISTENING ${JSON.stringify({ address: address.address, family, port: address.port })}`);

let closing = false;
const stop = async () => {
  if (closing) return;
  closing = true;
  // fixed-wait: a deadline for a server that does not close, not a wait; a closed one ends it at once.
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
