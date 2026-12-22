import { mkdir, writeFile } from "node:fs/promises";
import { DEVICE_HUB_API } from "../src/api.ts";

await mkdir(new URL("..", import.meta.url), { recursive: true });
await writeFile(new URL("../api.json", import.meta.url), `${JSON.stringify(DEVICE_HUB_API, null, 2)}\n`);
