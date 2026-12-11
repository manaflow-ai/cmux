// Folder start bench: a chat started in a folder of this computer, through the bridge, against
// an in-process control plane on the local driver (the machine fetches the chunks over HTTP, as
// a VM does). Prints the time of each part: what goes is decided (prepare), packing and the
// streamed upload, the machine's "folder" stage (wait for the upload, fetch, unpack), and the
// first reply.
//
//   bun bench/folder-start.ts                 # this cloud-ts folder
//   bun bench/folder-start.ts --dir ~/src/app -n 3

import { rmSync } from "node:fs";
import { resolve } from "node:path";
import { parseArgs } from "node:util";
import { Bridge } from "../apps/cmux-bridge/src/bridge.ts";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { prepareFolder } from "../packages/client/src/folder.ts";
import { start } from "../server/control/src/main.ts";

const { values: a } = parseArgs({ options: { dir: { type: "string", default: resolve(import.meta.dir, "..") }, n: { type: "string", short: "n", default: "3" } } });
const folder = resolve(a.dir!);
const dataDir = `/tmp/cv2-folders-bench-${process.pid}`;
process.env.ECHO_TOKEN_MS ??= "1";
const app = await start({ port: 0, dataDir, pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "tok-bench" });

const p0 = performance.now();
const p = await prepareFolder(folder);
console.log(`${folder}: ${p.kind}${p.git?.subdir ? ` (below its repository's top: ${p.git.subdir})` : ""}${p.full ? ", with history" : ""}; ${p.files} files, ${(p.bytes / 1e6).toFixed(1)} MB on disk; prepare ${Math.round(performance.now() - p0)} ms`);

const rows: Record<string, number>[] = [];
for (let i = 0; i < Number(a.n); i++) {
  const logs: string[] = [];
  let cmux!: RpcPeer;
  const peer = new RpcPeer((line) => queueMicrotask(() => cmux.feed(line)));
  cmux = new RpcPeer((line) => queueMicrotask(() => peer.feed(line)));
  const b = new Bridge(peer, {
    baseUrl: app.url,
    token: "tok-bench",
    agent: "echo",
    size: "sm",
    statePath: `${dataDir}/bridge-${i}.json`,
    log: (l) => logs.push(l),
    env: { CMUX_CLOUD_V2_AUTO: "off", CMUX_CLOUD_V2_GITHUB_LOGIN: "off", CMUX_CLOUD_V2_HOST: "off" },
  });
  await cmux.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const { sessionId } = await cmux.request<{ sessionId: string }>("session/new", { cwd: folder, mcpServers: [] });
  const t0 = performance.now();
  const r = await cmux.request<{ _meta: Json }>("session/prompt", { sessionId, prompt: [{ type: "text", text: "Reply with exactly: ok" }] });
  const total = performance.now() - t0;
  const t = app.control.getThread((r._meta["cmux.cloud"] as { threadId: string }).threadId)!;
  const evs = app.control.events(t.id);
  const at = (stage: string) => evs.find((e) => e.ev.t === "status" && e.ev.detail === stage)?.ts ?? 0;
  for (let k = 0; k < 200 && !logs.some((l) => l.startsWith("folder ")); k++) await Bun.sleep(10);
  const sent = Number(/packed and sent in (\d+) ms/.exec(logs.find((l) => l.startsWith("folder ")) ?? "")?.[1] ?? NaN);
  const bytes = Number(/(\d+) bytes packed/.exec(logs.find((l) => l.startsWith("folder ")) ?? "")?.[1] ?? NaN);
  rows.push({ total: Math.round(total), packAndUpload: sent, folderStage: at("harness") - at("folder"), packedKB: Math.round(bytes / 1024) });
  console.log(`run ${i + 1}: first reply ${Math.round(total)} ms; pack+upload ${sent} ms (${Math.round(bytes / 1024)} KB); "folder" stage ${at("harness") - at("folder")} ms; cwd ${t.cwd}`);
  b.close();
}
const med = (k: string) => rows.map((r) => r[k]!).sort((x, y) => x - y)[Math.floor(rows.length / 2)];
console.log(`median: first reply ${med("total")} ms, pack+upload ${med("packAndUpload")} ms, folder stage ${med("folderStage")} ms, ${med("packedKB")} KB packed`);
app.stop();
rmSync(dataDir, { recursive: true, force: true });
process.exit(0);
