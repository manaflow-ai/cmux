import { spawn } from "node:child_process";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { Ext } from "@cloud-ts/protocol";
import type { FolderManifest, MachineFolderRestoreRequest, MachineFolderRestoreResponse } from "@cloud-ts/protocol/ext/folder";
import { FOLDER_NS } from "@cloud-ts/protocol/ext/folder";
import type { BlobRef } from "@cloud-ts/protocol/ext/move";
import { type BlobIO, applySnapshot, git, sha256 } from "../../../../packages/client/src/move-git.ts";
import { controlBlobs } from "./move.ts";
import type { MachineApi, MachineExt } from "./types.ts";

// The machine's half of a folder start (protocol/src/ext/folder.ts): fetch the folder's chunks
// from the control plane over HTTP, a few at a time, and stream them into `git index-pack` or
// `tar -xz` as they arrive. The folder is made under ~/chats/folders/<session>/<name>, and that
// path is the session's cwd.

const safe = (s: string) => s.replace(/[^A-Za-z0-9._ -]/g, "-").replace(/^[.\s]+/, "") || "folder";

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
  await git(dest, ["init", "-q"]);
  await pipeChunks(io, m.payload, ["git", "index-pack", "--stdin", "-q"], dest);
  // The parents of these commits did not travel.
  if (g.shallow.length) writeFileSync(join(dest, ".git", "shallow"), `${g.shallow.join("\n")}\n`);
  if (g.remote) await git(dest, ["remote", "add", "origin", g.remote]);
  // The same branch, staged index and files on disk as on the person's computer.
  await applySnapshot(dest, { branch: g.branch, head: g.head, index: g.index, worktree: g.worktree, tree: g.tree, bundle: null, skipped: [] }, null, { force: true });
}

async function restore(b: MachineFolderRestoreRequest, api: MachineApi): Promise<MachineFolderRestoreResponse> {
  const t0 = performance.now();
  const name = safe(b.manifest.name);
  const dest = join(api.chatsDir, "folders", safe(b.sessionId), name);
  await restoreFolder(b.manifest, dest, controlBlobs());
  return { cwd: dest, ms: Math.round(performance.now() - t0) };
}

export const folder: MachineExt = {
  ns: FOLDER_NS,
  async handle(msg: Ext, api: MachineApi) {
    if (msg.type === "restore") return api.reply(msg, await restore(msg.body as MachineFolderRestoreRequest, api));
    if (msg.id) api.reply(msg, { error: `unknown folder request ${msg.type}` });
  },
};
