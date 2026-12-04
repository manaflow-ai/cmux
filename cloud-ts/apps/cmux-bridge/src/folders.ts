import type { CloudClient } from "@cloud-ts/client";
import { newId } from "@cloud-ts/protocol";
import type { FolderStart } from "@cloud-ts/protocol/ext/folder";
import { isProjectFolder, prepareFolder, sendFolder } from "../../../packages/client/src/folder.ts";

// The chat's folder on this computer, brought to the machine as the thread's working folder
// (packages/client/src/folder.ts). What goes is decided before the thread is asked for, so a
// folder over the cap fails the prompt with nothing started; the pack streams up while the
// control plane places the machine.

/** Whether chats started in `cwd` bring it along. `CMUX_CLOUD_V2_FOLDERS=off` names the GitHub remote to clone instead. */
export function bringsFolder(cwd: string | undefined, env: Record<string, string | undefined>): cwd is string {
  return env.CMUX_CLOUD_V2_FOLDERS !== "off" && isProjectFolder(cwd);
}

/** Prepare `cwd`; the field for the start, and `send` to call once the thread exists. */
export async function folderStart(client: CloudClient, cwd: string, log: (line: string) => void): Promise<{ field: FolderStart; send(): void }> {
  const t0 = performance.now();
  const prepared = await prepareFolder(cwd);
  const prepMs = Math.round(performance.now() - t0);
  const field: FolderStart = { id: newId("fd"), name: prepared.name };
  // A start that never asked for its thread (the request failed) leaves no scratch behind.
  const unused = setTimeout(() => prepared.discard?.(), 5 * 60_000);
  (unused as { unref?: () => void }).unref?.();
  return {
    field,
    send() {
      clearTimeout(unused);
      void sendFolder(client, field.id, prepared).then(
        (r) =>
          log(
            `folder ${prepared.name}: ${prepared.kind}, ${prepared.files} files, ${r.manifest.payload.size} bytes packed; ` +
              `prepared in ${prepMs} ms, packed and sent in ${r.packMs} ms${prepared.skipped.length ? `; left here: ${prepared.skipped.join(", ")}` : ""}`,
          ),
        (e) => log(`folder ${prepared.name}: ${(e as Error).message}`),
      );
    },
  };
}
