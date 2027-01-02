// Uploaded into the disposable machine alongside the build and preview fixtures.
// The shell owns this process, which owns the preview. No test-runner paths or IPC.
export {};
const id = process.env.CLOUD_TS_TERM_ID!;
if (String(process.ppid) !== Bun.argv[2]) throw new Error("expected the terminal shell as parent");
// Bound the fixture even if the viewer fails before sending the challenge.
setTimeout(() => process.exit(124), 25_000).unref();

async function listen(port: number) {
  const ready = Promise.withResolvers<{ port: number; boot: string }>();
  const child = Bun.spawn([process.execPath, id + ".preview.ts", String(port)], {
    ipc: (message) => ready.resolve(message), timeout: 25_000,
  });
  child.exited.then(() => ready.reject(new Error("preview exited before listening")));
  const started = await ready.promise;
  if (port && started.port !== port) {
    child.kill();
    await child.exited;
    throw new Error("preview changed ports");
  }
  return { ...started, child };
}

let server = await listen(0);
try {
  console.log(`preview:${server.port}:${server.child.pid}:${server.boot}`);
  // This module runs on the machine and waits for the release file in its own working directory.
  await import(`./${id}.build.ts`);
  if (Bun.argv[3] === "replace") {
    server.child.kill();
    await server.child.exited;
    server = await listen(server.port);
  }
  // Bun can resolve an import of name.js to name.ts. Run the actual bundle as an entrypoint.
  const bundle = Bun.spawn([process.execPath, id + ".js"], { stdout: "inherit", stderr: "inherit", timeout: 5000 });
  if ((await bundle.exited) !== 0) throw new Error("bundle failed");
  for await (const challenge of console) {
    if (server.child.exitCode !== null) throw new Error("lost preview");
    console.log(`3:${process.pid}:${server.child.pid}:${server.boot}:${challenge}`);
    break;
  }
} finally {
  server.child.kill();
  await server.child.exited;
}
