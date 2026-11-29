import path from "node:path";
const webviews = process.argv[2];
const { createServer } = await import("vite");
const s = await createServer({
  configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
  server: { port: 4199, host: "127.0.0.1", strictPort: true, hmr: false, watch: null },
  optimizeDeps: { entries: ["src/agent-session/acpmux/__hrab.tsx"] },
  logLevel: "error",
});
await s.listen();
console.log("dev up");
