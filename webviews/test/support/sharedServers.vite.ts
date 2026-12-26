// One shared Vite dev server of a run (sharedServers.serve.ts starts it with the config's key as its argument):
// the server a test file would have started with the same options, listening until the broker stops it.
// Prints `LISTENING {address, family, port}` once it listens.
import { createServer, type Plugin, type ViteDevServer } from "vite";
import { SHARED_CONTROL, type ViteKey } from "./sharedServers";

async function readJson(request: NodeJS.ReadableStream): Promise<Record<string, unknown>> {
  const chunks: Buffer[] = [];
  for await (const chunk of request) chunks.push(typeof chunk === "string" ? Buffer.from(chunk) : (chunk as Buffer));
  const text = Buffer.concat(chunks).toString("utf8").trim();
  return text ? (JSON.parse(text) as Record<string, unknown>) : {};
}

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

/**
 * Control plugin mounted on a shared Vite dev server (sharedServers.ts viteStandIn, warmDevServer.ts,
 * galleryFrame.ts): POST /settle waits for requests and the dependency optimizer to go idle; /warm-page
 * and /warm-gallery memoize completed warm-ups invalidated by any full-reload.
 */
export function createSharedViteControlPlugin(): Plugin {
  let reloads = 0;
  const warmedPages = new Map<string, { count: number; limit: number; reloads: number }>();
  const warmedGallery = new Map<string, { requests: number; reloads: number }>();

  return {
    name: "cmux-shared-server-control",
    configureServer(server) {
      const hot = server.environments.client.hot;
      const send = hot.send;
      hot.send = ((...args: Parameters<typeof send>) => {
        if ((args[0] as { type?: string } | undefined)?.type === "full-reload") reloads += 1;
        return (send as (...args: unknown[]) => void).apply(hot, args);
      }) as typeof send;
      server.middlewares.use(SHARED_CONTROL, (request, response) => {
        const reply = (value: unknown) => {
          response.setHeader("content-type", "application/json");
          response.end(JSON.stringify(value));
        };
        const fail = (error: unknown) => {
          response.statusCode = 500;
          response.end(String(error));
        };
        const parsed = new URL(request.url ?? "/", "http://127.0.0.1");
        if (parsed.pathname === "/settle") {
          settle(server).then(() => reply({ reloads }), fail);
          return;
        }
        if (parsed.pathname === "/warm-page") {
          if (request.method === "POST") {
            readJson(request)
              .then(async (body) => {
                await settle(server);
                const page = typeof body.page === "string" ? body.page : "";
                const count = typeof body.count === "number" ? body.count : NaN;
                const limit = typeof body.limit === "number" ? body.limit : NaN;
                const reloadsBefore = typeof body.reloadsBefore === "number" ? body.reloadsBefore : undefined;
                const valid = Boolean(
                  page &&
                  Number.isFinite(count) &&
                  Number.isFinite(limit) &&
                  count >= 0 &&
                  limit >= 0 &&
                  (count > 0 || limit === 0) &&
                  reloadsBefore !== undefined &&
                  reloadsBefore === reloads,
                );
                if (valid) {
                  const prev = warmedPages.get(page);
                  if (
                    !prev ||
                    prev.reloads !== reloads ||
                    limit > prev.limit ||
                    (limit === prev.limit && count > prev.count)
                  ) {
                    warmedPages.set(page, { count, limit, reloads });
                  }
                }
                reply({ recorded: valid && warmedPages.get(page)?.reloads === reloads, reloads });
              })
              .catch(fail);
            return;
          }
          const page = parsed.searchParams.get("page") ?? "";
          const limit = Number(parsed.searchParams.get("limit") ?? "4000");
          const entry = warmedPages.get(page);
          if (
            entry &&
            entry.reloads === reloads &&
            Number.isFinite(limit) &&
            limit >= 0 &&
            (entry.limit >= limit || entry.count < entry.limit)
          ) {
            settle(server).then(() => {
              if (entry.reloads === reloads) reply({ warmed: true, count: Math.min(entry.count, limit), reloads });
              else reply({ warmed: false, reloads });
            }, fail);
            return;
          }
          reply({ warmed: false, reloads });
          return;
        }
        if (parsed.pathname === "/warm-gallery") {
          if (request.method === "POST") {
            readJson(request)
              .then(async (body) => {
                await settle(server);
                const key = typeof body.key === "string" ? body.key : "";
                const requests = typeof body.requests === "number" ? body.requests : NaN;
                const reloadsBefore = typeof body.reloadsBefore === "number" ? body.reloadsBefore : undefined;
                const valid = Boolean(
                  key &&
                  Number.isFinite(requests) &&
                  requests >= 0 &&
                  reloadsBefore !== undefined &&
                  reloadsBefore === reloads,
                );
                if (valid) {
                  warmedGallery.set(key, { requests, reloads });
                }
                reply({ recorded: valid, reloads });
              })
              .catch(fail);
            return;
          }
          const key = parsed.searchParams.get("key") ?? "";
          const entry = warmedGallery.get(key);
          if (entry && entry.reloads === reloads) {
            settle(server).then(() => {
              if (entry.reloads === reloads) reply({ warmed: true, requests: entry.requests, reloads });
              else reply({ warmed: false, reloads });
            }, fail);
            return;
          }
          reply({ warmed: false, reloads });
          return;
        }
        reply({ reloads });
      });
    },
  };
}

if (import.meta.main) {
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
    plugins: [createSharedViteControlPlugin()],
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
}
