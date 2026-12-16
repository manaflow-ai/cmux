/** Write api.json from the route table used by the device-hub contract. */
import { readFileSync, writeFileSync } from "node:fs";
import { API_DOCUMENT } from "../src/api.ts";

const target = new URL("../api.json", import.meta.url);
const text = `${JSON.stringify(API_DOCUMENT, null, 2)}\n`;

if (process.argv.includes("--check")) {
  let current = "";
  try {
    current = readFileSync(target, "utf8");
  } catch {
    // A missing generated file is stale.
  }
  if (current !== text) {
    console.error("api.json is stale; run `bun run api` in workers/device-hub");
    process.exit(1);
  }
  console.log("api.json is current");
} else {
  writeFileSync(target, text);
  console.log(`wrote ${target.pathname}`);
}
