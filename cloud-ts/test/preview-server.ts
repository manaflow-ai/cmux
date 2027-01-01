// A disposable loopback origin. The page stays identical even when a new process takes the port.
const boot = crypto.randomUUID();
let visits = 0;
const server = Bun.serve({
  hostname: "127.0.0.1",
  port: Number(Bun.argv[2]),
  fetch: () => new Response("same page", {
    headers: { "x-boot": boot, "x-visits": String(++visits), "cache-control": "no-store" },
  }),
});

process.on("disconnect", () => server.stop(true));
process.send!({ port: server.port, boot });
