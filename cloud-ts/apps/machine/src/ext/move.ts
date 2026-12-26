import { accessSync, constants, existsSync, mkdirSync, readFileSync, rmSync, statSync } from "node:fs";
import { controlHttpBase, controlIdentity } from "../identity.ts";
import { isAbsolute, join } from "node:path";
import { newId } from "@cloud-ts/protocol";
import type { AgentKind, Ext } from "@cloud-ts/protocol";
import type {
  MachineExportRequest,
  MachineExportResponse,
  MachineReadyRequest,
  MachineReadyResponse,
  MachineHavesRequest,
  MachineHavesResponse,
  MachineReleaseRequest,
  MachineRestoreRequest,
  MachineRestoreResponse,
} from "@cloud-ts/protocol/ext/move";
import { MOVE_NS } from "@cloud-ts/protocol/ext/move";
import type { BlobIO } from "../../../../packages/client/src/move-git.ts";
import {
  applySnapshot,
  downloadFile,
  findTranscript,
  haves,
  makeBundle,
  markSynced,
  restoreTranscript,
  scratchDir,
  snapshot,
  uploadFile,
  uploadTranscript,
  writeJson,
} from "../../../../packages/client/src/move-git.ts";
import { LoadReport } from "./move-load.ts";
import type { MachineApi, MachineExt } from "./types.ts";

// The machine's half of Move to Cloud / Bring Back. `restore` puts a chat's working tree and
// transcript on this machine and arranges for the next session.start of that session to load
// it; `export` makes the same kind of copy of the machine's state for the way back.

type ChatState = { root: string; cwd: string; agent: AgentKind; agentSessionId: string };

/** Chunks travel over HTTP to the control plane this machine is linked to, with its link token. */
export function controlBlobs(): BlobIO {
  // From the boot file on an image's machine, where CLOUD_TS_CONTROL and the rest are not set.
  const me = controlIdentity();
  const base = `${controlHttpBase(me.controlUrl)}/v1/move/machine`;
  const q = `machine=${encodeURIComponent(me.machineId)}&token=${encodeURIComponent(me.token)}`;
  const check = async (r: Response) => {
    if (!r.ok) throw new Error(`chunk store answered ${r.status}`);
    return r;
  };
  return {
    missing: async (shas) =>
      ((await (await check(await fetch(`${base}/missing?${q}`, { method: "POST", body: JSON.stringify({ shas }) }))).json()) as { missing: string[] }).missing,
    put: async (sha, data) => void (await check(await fetch(`${base}/blobs/${sha}?${q}`, { method: "PUT", body: data as unknown as BodyInit }))),
    get: async (sha) => new Uint8Array(await (await check(await fetch(`${base}/blobs/${sha}?${q}`))).arrayBuffer()),
  };
}

const safe = (s: string) => s.replace(/[^A-Za-z0-9._-]/g, "-").replace(/^\.+/, "") || "repo";

const pendingLoads = new Map<string, { cwd: string; agentSessionId: string; skipUserTurns: number; watch?: LoadReport }>();
/** The loads somebody waits for now, each told about until it ends (move-load.ts). */
const reports = new Map<string, LoadReport>();

/** Says where this load is at the moments its asker named; none, and nothing is said. */
export function reportLoad(sessionId: string, reportAt: unknown, api: Pick<MachineApi, "sendNow">): LoadReport | undefined {
  reports.get(sessionId)?.end();
  if (!Array.isArray(reportAt)) return undefined;
  const r: LoadReport = new LoadReport(
    sessionId,
    reportAt.filter((n) => typeof n === "number"),
    (body) => api.sendNow({ op: "ext", ns: MOVE_NS, type: "load", body }),
    () => {
      if (reports.get(sessionId) === r) reports.delete(sessionId);
    },
  );
  if (!r.ended) reports.set(sessionId, r);
  return r;
}

/** Where the harness keeps its files. On a machine that is the machine user's home. */
const harnessHome = (api: MachineApi) => process.env.CLOUD_TS_HARNESS_HOME ?? api.home;
const statePath = (api: MachineApi, chatId: string) => join(api.home, ".cloud-ts", "move", `${safe(chatId)}.json`);

function readState(api: MachineApi, chatId: string): ChatState | null {
  const p = statePath(api, chatId);
  return existsSync(p) ? (JSON.parse(readFileSync(p, "utf8")) as ChatState) : null;
}

async function restore(b: MachineRestoreRequest, api: MachineApi): Promise<MachineRestoreResponse> {
  const m = b.manifest;
  const root = join(api.chatsDir, "moved", safe(b.chatId), safe(m.repoName));
  const cwd = m.subdir ? join(root, ...m.subdir.split("/").filter((p) => p && p !== "..")) : root;
  api.endSession(b.sessionId); // a copy still running here would write over the restore
  const watch = reportLoad(b.sessionId, b.reportAt, api);
  const io = controlBlobs();
  const tmp = scratchDir();
  try {
    let bundle: string | null = null;
    if (m.git.bundle) await downloadFile(io, m.git.bundle, (bundle = join(tmp, "in.bundle")));
    // This copy follows the person's: whatever is here gives way (and is kept under a backup ref).
    const r = await applySnapshot(root, m.git, bundle, { force: true });
    mkdirSync(cwd, { recursive: true });
    await restoreTranscript(io, m.agent, harnessHome(api), cwd, m.transcript);
    writeJson(statePath(api, b.chatId), { root, cwd, agent: m.agent, agentSessionId: m.agentSessionId } satisfies ChatState);
    pendingLoads.set(b.sessionId, { cwd, agentSessionId: m.agentSessionId, skipUserTurns: b.skipUserTurns, watch });
    watch?.step("files_unpacked");
    return { cwd, backupRef: r.backupRef };
  } catch (e) {
    watch?.end();
    throw e;
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}

async function ready(b: MachineReadyRequest, api: MachineApi): Promise<MachineReadyResponse> {
  if (b.agent === "antigravity") return { ok: false, code: "unsupported_harness", message: "the antigravity harness is not supported for Cloud move readiness" };
  if (b.agent !== "claude" && b.agent !== "codex") return { ok: false, code: "unsupported_harness", message: `the ${b.agent} harness is not supported for Cloud move readiness` };
  const host = api.acpHosts.get(b.agent);
  if (!host?.info()?.available) return { ok: false, code: "harness_unavailable", message: `the ${b.agent} harness is not installed on this machine` };
  const cwd = b.cwd ?? join(api.chatsDir, ".move-ready", newId("probe"));
  const temporary = !b.cwd;
  try {
    if (!isAbsolute(cwd)) return { ok: false, code: "invalid_cwd", message: "the readiness cwd must be absolute" };
    if (temporary) mkdirSync(cwd, { recursive: true });
    if (!existsSync(cwd) || !statSync(cwd).isDirectory()) return { ok: false, code: "invalid_cwd", message: "the readiness cwd must be an existing directory" };
    try {
      accessSync(cwd, constants.W_OK);
    } catch {
      return { ok: false, code: "cwd_not_writable", message: "the readiness cwd is not writable" };
    }
    const acp = await host.spawnInitialized(cwd);
    try {
      const live = await host.newSession(acp, cwd);
      host.discard(acp, live.acpSessionId, cwd);
      return { ok: true, agent: b.agent, cwd };
    } finally {
      acp.kill();
    }
  } catch (e) {
    return { ok: false, code: "acp_unready", message: (e as Error).message };
  } finally {
    if (temporary) rmSync(cwd, { recursive: true, force: true });
  }
}

async function exportChat(b: MachineExportRequest, api: MachineApi): Promise<MachineExportResponse> {
  const st = readState(api, b.chatId);
  if (!st) throw new Error("this machine holds no copy of the chat");
  const agentSessionId = api.sessions.get(b.sessionId)?.agentSessionId ?? st.agentSessionId;
  const io = controlBlobs();
  const tmp = scratchDir();
  try {
    const s = await snapshot(st.cwd);
    const bundlePath = await makeBundle(s, b.haves, join(tmp, "out.bundle"));
    const bundle = bundlePath ? await uploadFile(io, bundlePath) : null;
    const transcript = await uploadTranscript(io, findTranscript(st.agent, harnessHome(api), st.cwd, agentSessionId));
    await markSynced(s.root, s);
    const { root: _r, subdir, ...g } = s;
    return { manifest: { v: 1, agent: st.agent, agentSessionId, repoName: safe(s.root.split("/").pop() ?? "repo"), subdir, git: { ...g, bundle }, transcript } };
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}

export const move: MachineExt = {
  ns: MOVE_NS,
  async handle(msg: Ext, api: MachineApi) {
    switch (msg.type) {
      case "ready":
        return api.reply(msg, await ready(msg.body as MachineReadyRequest, api));
      case "haves": {
        const st = readState(api, (msg.body as MachineHavesRequest).chatId);
        return api.reply(msg, { haves: st && existsSync(st.root) ? await haves(st.root) : [] } satisfies MachineHavesResponse);
      }
      case "restore":
        return api.reply(msg, await restore(msg.body as MachineRestoreRequest, api));
      case "export":
        return api.reply(msg, await exportChat(msg.body as MachineExportRequest, api));
      case "release":
        api.endSession((msg.body as MachineReleaseRequest).sessionId);
        return api.reply(msg, { ok: true });
      default:
        if (msg.id) api.reply(msg, { error: `unknown move request ${msg.type}` });
    }
  },
  beforeSessionStart(opts) {
    const p = pendingLoads.get(opts.sessionId);
    if (!p) return;
    pendingLoads.delete(opts.sessionId);
    return { cwd: p.cwd, load: { agentSessionId: p.agentSessionId, skipUserTurns: p.skipUserTurns, watch: p.watch } };
  },
  /** The machine is about to pause: not one more word about any load, also not after it wakes. */
  park() {
    for (const r of [...reports.values()]) r.end();
  },
};
