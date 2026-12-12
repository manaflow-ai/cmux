import { hostname } from "node:os";
import { basename } from "node:path";
import type { CloudClient } from "@cloud-ts/client";
import { type HostHandle, type HostOperation, serveHost } from "../../../packages/client/src/host.ts";
import type { MoveRegistry } from "./moves.ts";
import type { SessionStore } from "./state.ts";

// Host calls: this computer as a host for the chats of the person the bridge is signed in as.
// An agent in one of their Cloud v2 chats can call the operations listed here, and nothing
// else: packages/client/src/host.ts refuses every operation that is not on this list, every
// field an operation does not name, every command-bearing field, and every id that is not
// "current" (skills/cmux-socket-policy/references/remote-relay-authorization.md).
//
// The list has one operation, the example of the path end to end:
//
//   chat.read   no fields. Answers what cmux on this computer knows about the calling chat
//               itself: its chat id here, its folder's name, and where it runs.
//
// The three questions of the relay rules, for `chat.read`:
//   - Can it run a command or open content here? No: it reads two JSON files of the bridge.
//   - Can it change or close something the chat does not own? No: it writes nothing.
//   - Does it show local state the chat has no business seeing? No: it answers only for the
//     thread the control plane says is calling (never an id from the params), and of that chat
//     only its own id, the last part of its folder's path (which the chat's machine already
//     holds as its checkout's name) and its place. No path, no other chat, no file content.
// Add an operation only with the same three answers written down.

export type ChatRead = { chat: string | null; folder: string | null; place: "cloud" | "local"; policy: string | null };

export function hostOperations(store: SessionStore, registry: MoveRegistry): Record<string, HostOperation> {
  return {
    "chat.read": {
      description: "What cmux on the person's computer knows about this chat: its id there, its folder's name, where it runs.",
      params: [],
      handler: (_params, call): ChatRead => {
        const moved = registry.find(call.threadId);
        const found = store.byThread(call.threadId);
        const cwd = moved?.cwd ?? found?.record.cwd;
        return {
          chat: moved?.session ?? found?.id ?? null,
          folder: cwd?.startsWith("/") ? basename(cwd) : null,
          place: moved?.place ?? "cloud",
          policy: moved?.policy ?? null,
        };
      },
    },
  };
}

/** A stable name for this computer as a host of Cloud v2 chats. */
export function hostIdOf(env: Record<string, string | undefined> = process.env): string {
  return env.CMUX_CLOUD_V2_HOST_ID || `cmux-${hostname().replace(/[^A-Za-z0-9._-]/g, "-").slice(0, 48)}`;
}

/** Register this computer and serve the allowlist until `stop()`. */
export function serveChats(client: CloudClient, store: SessionStore, registry: MoveRegistry, o: { hostId: string; log?: (line: string) => void }): HostHandle {
  const handle = serveHost(client, {
    hostId: o.hostId,
    name: hostname(),
    operations: hostOperations(store, registry),
    onCall: (e) => o.log?.(`host call ${e.call.operation} from ${e.call.threadId}: ${e.status}${e.message ? ` (${e.message})` : ""}`),
  });
  handle.ready.catch((e) => o.log?.(`host registration: ${(e as Error).message}`));
  return handle;
}
