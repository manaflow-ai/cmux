import path from "node:path";
const webviews = process.argv[2];
const { build } = await import("vite");
await build({
  configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
  build: { outDir: "/tmp/hrab/out", emptyOutDir: true, sourcemap: false, reportCompressedSize: false },
  logLevel: "error",
});
console.log("built");
