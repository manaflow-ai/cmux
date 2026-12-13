import { spawn } from "node:child_process";
import { appendFileSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { Ext } from "@cloud-ts/protocol";
import type { FolderManifest, MachineFolderProjectRequest, MachineFolderRestoreRequest, MachineFolderRestoreResponse } from "@cloud-ts/protocol/ext/folder";
import { FOLDER_NS } from "@cloud-ts/protocol/ext/folder";
import { portableGitRemote } from "@cloud-ts/protocol/ext/github";
import type { BlobRef } from "@cloud-ts/protocol/ext/move";
import { type BlobIO, git, sha256 } from "../../../../packages/client/src/move-git.ts";

/** Where a move keeps the state both sides agree on (move-git.ts). */
const MOVE_REF = "refs/cmux/move";
import { controlBlobs } from "./move.ts";
import { chatFolderPath } from "./home-path.ts";
import { projectFolder, projectionChanged, projectionPark, projectionUnpark, startProjectionRemounts, unprojectAll } from "./projection.ts";
import type { StartOpts } from "../agents/types.ts";
import type { MachineApi, MachineExt } from "./types.ts";

// The machine's half of a folder start (protocol/src/ext/folder.ts): fetch the folder's chunks
// from the control plane over HTTP, a few at a time, and stream them into `git index-pack` or
// `tar -xz` as they arrive. The folder is made at its path from home on the person's computer
// (`~/manaflow/site` there is `~/manaflow/site` here) when the machine has that path free, else
// under ~/chats/folders/<session>/<name> (home-path.ts); that path is the session's cwd.

/** Feed a stored file's chunks, in order, to a process's stdin; `parallel` fetches run ahead. */
async function pipeChunks(io: BlobIO, ref: BlobRef, cmd: string[], cwd: string, parallel = 6): Promise<void> {
  const proc = spawn(cmd[0]!, cmd.slice(1), { cwd, stdio: ["pipe", "ignore", "pipe"] });
  let stderr = "";
  proc.stderr.on("data", (d) => (stderr += d));
  const exited = new Promise<number>((res, rej) => {
    proc.on("error", rej);
    proc.on("close", (code) => res(code ?? 1));
  });
  // A process that ends early (bad data) must not leave writes waiting.
  proc.stdin.on("error", () => {});
  const fetchOne = async (sha: string) => {
    const d = await io.get(sha);
    if (sha256(d) !== sha) throw new Error(`chunk ${sha.slice(0, 12)} is damaged`);
    return d;
  };
  try {
    const ahead: Promise<Uint8Array>[] = [];
    let next = 0;
    const fill = () => {
      while (ahead.length < parallel && next < ref.chunks.length) {
        const p = fetchOne(ref.chunks[next++]!);
        p.catch(() => {});
        ahead.push(p);
      }
    };
    fill();
    while (ahead.length) {
      const d = await ahead.shift()!;
      fill();
      if (!proc.stdin.write(d)) await new Promise<void>((res) => proc.stdin.once("drain", res).once("close", res));
    }
    proc.stdin.end();
  } catch (e) {
    proc.kill();
    throw e;
  }
  const code = await exited;
  if (code !== 0) throw new Error(`${cmd.slice(0, 2).join(" ")} failed: ${stderr.trim().split("\n").slice(-3).join(" ") || `exit ${code}`}`);
}

export async function restoreFolder(m: FolderManifest, dest: string, io: BlobIO): Promise<void> {
  rmSync(dest, { recursive: true, force: true });
  mkdirSync(dest, { recursive: true });
  if (m.kind === "files") return pipeChunks(io, m.payload, ["tar", "-xzf", "-", "--no-same-owner"], dest);
  const g = m.git;
  if (!g) throw new Error("the folder's manifest has no git state");
  const hex = /^[0-9a-f]{40,64}$/;
  if (![g.head, g.index, g.worktree, ...g.shallow].every((x) => hex.test(x))) throw new Error("bad commit id in the folder's manifest");
  if (g.branch !== null && (await git(dest, ["check-ref-format", "--branch", g.branch], { ok: true })).code !== 0) throw new Error(`bad branch name ${g.branch}`);
  await git(dest, ["init", "-q", ...(g.branch ? [`--initial-branch=${g.branch}`] : [])]);
  await pipeChunks(io, m.payload, ["git", "index-pack", "--stdin"], dest);
  const dotGit = join(dest, ".git");
  // The parents of these commits did not travel.
  if (g.shallow.length) writeFileSync(join(dotGit, "shallow"), `${g.shallow.join("\n")}\n`);
  // An older client may still name a proxy of the person's computer in front of GitHub: GitHub's own URL is written.
  const remote = g.remote ? portableGitRemote(g.remote) : undefined;
  if (remote && !/[\n"\\]/.test(remote))
    appendFileSync(join(dotGit, "config"), `[remote "origin"]\n\turl = ${remote}\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n`);
  // The same branch (or detached commit), staged index and files on disk as on the person's
  // computer; the refs a later Bring Back builds on (move-git.ts `markSynced`).
  const refs = [g.branch ? `update refs/heads/${g.branch} ${g.head}` : null, `update ${MOVE_REF}/head ${g.head}`, `update ${MOVE_REF}/index ${g.index}`, `update ${MOVE_REF}/worktree ${g.worktree}`];
  await git(dest, ["update-ref", "--stdin"], { input: `${refs.filter(Boolean).join("\n")}\n` });
  if (!g.branch) writeFileSync(join(dotGit, "HEAD"), `${g.head}\n`);
  // Files written by as many workers as there are cores (2-3x faster for a few hundred files).
  await git(dest, ["-c", "checkout.workers=0", "-c", "checkout.thresholdForParallelism=32", "read-tree", "--reset", "-u", g.worktree]);
  await git(dest, ["read-tree", g.index]);
  await git(dest, ["update-index", "-q", "--refresh"], { ok: true });
}

async function restore(b: MachineFolderRestoreRequest, api: MachineApi): Promise<MachineFolderRestoreResponse> {
  const t0 = performance.now();
  // At the folder's path from home, as on the person's computer, when the machine has it free (home-path.ts).
  const dest = chatFolderPath({ home: api.home, chatsDir: api.chatsDir, sessionId: b.sessionId, name: b.manifest.name, from: b.manifest.home });
  await restoreFolder(b.manifest, dest, controlBlobs());
  return { cwd: dest, ms: Math.round(performance.now() - t0) };
}

/** The folders shown from the person's computer being shown again after the agent started anew. */
let again = { ready: (_sessionId: string) => Promise.resolve() };

export const folder: MachineExt = {
  ns: FOLDER_NS,
  init(api) {
    if (process.platform === "linux") again = startProjectionRemounts(api);
  },
  // A session whose folder is one of those starts in it only once its own mount is there again.
  ready: (opts?: StartOpts) => again.ready(opts?.sessionId ?? ""),
  async handle(msg: Ext, api: MachineApi) {
    if (msg.type === "restore") return api.reply(msg, await restore(msg.body as MachineFolderRestoreRequest, api));
    // A folder too big to copy: shown from the person's computer as it is read (projection.ts).
    if (msg.type === "project") return api.reply(msg, await projectFolder(msg.body as MachineFolderProjectRequest, api));
    // Something changed in a projected folder on the person's computer: ask what, now.
    if (msg.type === "changed") return projectionChanged((msg.body as { id?: unknown })?.id);
    if (msg.id) api.reply(msg, { error: `unknown folder request ${msg.type}` });
  },
  park() {
    projectionPark();
  },
  unpark() {
    projectionUnpark();
  },
  shutdown() {
    return unprojectAll();
  },
};
