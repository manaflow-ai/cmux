import { mkdirSync, readFileSync, readdirSync, statSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { folderHomeParts } from "@cloud-ts/protocol/ext/folder";

// Where a chat's folder of the person's computer is made on the machine. At the same path from the machine's home as
// it has from the person's (`FolderManifest.home`, `FolderProjection.home`): `~/manaflow/cmuxterm-hq` there is
// `~/manaflow/cmuxterm-hq` here, so the chat's terminal opens there, its prompt and title say so, and an agent sees the
// project where it is, not a folder of the machine's own. A path another chat's folder took, or that the machine
// already has something at, is not taken: the folder is made at `~/chats/folders/<session>/<name>` as before.

const safe = (s: string) => s.replace(/[^A-Za-z0-9._ -]/g, "-").replace(/^[.\s]+/, "") || "folder";

/** The machine's own folder for one chat's folder: where it goes when its path from home cannot be had. */
export function sessionFolder(chatsDir: string, sessionId: string, name: string): string {
  return join(chatsDir, "folders", safe(sessionId), safe(name));
}

/** Which chat took which path from home (`~/.cloud-ts/home-paths.json`): a path is one chat's for good. */
function claimsFile(home: string): string {
  return join(home, ".cloud-ts", "home-paths.json");
}

function readClaims(home: string): Record<string, string> {
  try {
    const c = JSON.parse(readFileSync(claimsFile(home), "utf8"));
    return c && typeof c === "object" && !Array.isArray(c) ? (c as Record<string, string>) : {};
  } catch {
    return {};
  }
}

/** Nothing is there yet, or an empty directory: a path a folder can be made at without taking anything's place. */
function free(path: string): boolean {
  try {
    const st = statSync(path, { throwIfNoEntry: false });
    return !st || (st.isDirectory() && readdirSync(path).length === 0);
  } catch {
    return false;
  }
}

/**
 * The folder a chat's folder is made at: its path from home (`home`, as the person's computer said it) when that path
 * is this chat's (taken by it before) or free (and is then taken by it), else the chat's own folder under `~/chats`.
 * The directories above it are made; the folder itself is left for the caller to fill or mount.
 */
export function chatFolderPath(o: { home: string; chatsDir: string; sessionId: string; name: string; from?: unknown }): string {
  const own = sessionFolder(o.chatsDir, o.sessionId, o.name);
  const parts = folderHomeParts(o.from);
  if (!parts) return own;
  const at = join(o.home, ...parts);
  const claims = readClaims(o.home);
  const taker = claims[at];
  if (taker !== o.sessionId && (taker !== undefined || !free(at))) return own;
  try {
    mkdirSync(dirname(at), { recursive: true });
    if (taker === undefined) {
      claims[at] = o.sessionId;
      mkdirSync(dirname(claimsFile(o.home)), { recursive: true });
      writeFileSync(claimsFile(o.home), JSON.stringify(claims));
    }
  } catch {
    return own;
  }
  return at;
}
