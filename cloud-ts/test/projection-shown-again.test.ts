import { afterAll, expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { MachineFolderProjectRequest } from "@cloud-ts/protocol/ext/folder";
import { projectionRecords, showAgain } from "../apps/machine/src/ext/projection.ts";
import type { MachineApi } from "../apps/machine/src/ext/types.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A linked folder is a mount served by the machine's agent. When the agent starts anew (a hosted machine's wake
// installs and restarts it) the mount stays with nothing behind it: `ls` in the chat's folder waited 30 s and
// failed, the chat's harness was started there and never answered, and a prompt sent after a pause was shown and
// never replied to. The agent now writes down what it showed and shows it again when it starts.

const home = tempDir("projection-shown-again");
afterAll(() => removeDir(home));
const api = { home, chatsDir: join(home, "chats") } as MachineApi;

function record(id: string, sessionId: string, o: { chat?: boolean; raw?: string } = {}) {
  const b: MachineFolderProjectRequest = { sessionId, id, projection: { v: 1, name: "proj", root: { n: "", t: "d", m: 0o755, s: 0, mt: 0 } } };
  mkdirSync(join(home, ".cloud-ts", "projection", id), { recursive: true });
  writeFileSync(join(home, ".cloud-ts", "projection", id, "request.json"), o.raw ?? JSON.stringify(b));
  if (o.chat !== false) mkdirSync(join(home, "chats", "folders", sessionId), { recursive: true });
  return b;
}

test("every folder the agent showed is shown again; one whose chat is gone, or whose record is unreadable, is left alone", async () => {
  expect(projectionRecords(home)).toEqual([]);
  const a = record("fd_aaaaaaaa0001", "s_a");
  const b = record("fd_bbbbbbbb0002", "s_b");
  record("fd_cccccccc0003", "s_gone", { chat: false });
  record("fd_dddddddd0004", "s_d", { raw: "{not json" });
  // A record that names another folder than the one it lies in is nobody's.
  record("fd_eeeeeeee0005", "s_e", { raw: JSON.stringify({ ...a, id: "fd_other" }) });
  expect(projectionRecords(home).map((r) => r.id).sort()).toEqual([a.id, b.id, "fd_cccccccc0003"].sort());

  const asked: string[] = [];
  const said: string[] = [];
  const shown = await showAgain(
    api,
    async (r) => {
      asked.push(r.id);
      if (r.id === a.id) throw new Error("mount failed");
    },
    (l) => said.push(l),
  );
  // One that fails says so and does not stop the others.
  expect(asked.sort()).toEqual([a.id, b.id].sort());
  expect(shown).toBe(1);
  expect(said).toEqual([`projection ${a.id}: not shown again: mount failed`]);
});
