import path from "node:path";
const { build } = await import(path.resolve("node_modules/vite/dist/node/index.js")).catch(() => import("vite"));
await build({ configFile: path.resolve("vite.config.acpmux-pane.mjs"), build: { outDir: process.argv[2], emptyOutDir: true, minify: process.argv[3] === "1" }, logLevel: "error" });
