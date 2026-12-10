# Move to Cloud, Bring Back, AutoCloud and host calls

This page has two parts for each area: what the current cmux Cloud does (read from this repository on
2026-12-01), and how cloud-ts does the same thing. Paths in the first part are relative to the repository
root; paths in the second are relative to `cloud-ts/`.

## Part 1: moving a chat

### What the current Cloud does

There are two mechanisms.

**Manual move** (`cmux cloud move`, `cmux cloud bring-back`, `cmux move SESSION --to cloud|here`; the app's
Move to Cloud and Bring Back Local). Code: `cmux-tui/crates/cmux-tui/src/cli/agent_move_cloud.rs`,
`Packages/macOS/CmuxNext/Sources/CmuxNextApp/Cloud/CloudMove.swift` and `CloudBringBack.swift`.

- The folder travels as one git bundle against a base the other side has, with refs for HEAD, the staged
  index, the working tree (untracked files that are not ignored, minus files that look like secrets, heavy
  folders and big files) and the stash. `--since-last` sends only what changed since the last push. A folder
  that cannot be seeded is copied as a stream.
- The chat itself moves in steps: begin (freeze), receive, write pages, finish, commit.
- Bring Back pulls with a three-way merge against the last push record. On a conflict nothing changes and
  the files are named. The machine is not deleted.
- A move is refused while the chat is busy: a running turn (unless it is interrupted), a compaction, or a
  pending permission.

**AutoCloud** (`cmux chat move [SESSION] --on local|cloud|auto`, in
`cmux-tui/crates/cmux-tui/src/cli/chat_move.rs`). Three states per chat:

| State | Flags | Meaning |
| --- | --- | --- |
| `local` | `auto: false` | Runs on this Mac only. If Cloud holds the chat, it comes home first. |
| `auto` | `auto: true, keepInCloud: false` | Runs on the Mac while it is up and on the machine while it is away. Comes home at a turn end. |
| `cloud` | `auto: true, keepInCloud: true` | Moves now and never comes home by itself. |

- A store in Cloud records which side holds each chat, with a lease. The holder renews every 10 s and the
  lease lasts 45 s. The store decides, not the client.
- When the lease lapses, a chat with work in progress (a running turn, a queued prompt, a background task)
  is taken over by the Cloud machine. An idle chat waits for the next message.
- While a chat is local, its copy goes up continuously: the base commit the other side has, a bundle of
  local commits past it, one patch of uncommitted work, and untracked files (not ones that look like
  secrets). Chunks are content-addressed, at most 1 MiB each and 512 MiB per chat; the manifest goes first so
  only missing chunks are sent.
- On wake the Mac pauses its Auto chats and asks the store. If Cloud took a chat, the Mac stops its copy and
  keeps any leftover local change as a patch that the person applies or discards.
- Without a network answer for 35 s the Mac stops its Auto chats itself, before the 45 s lease runs out.
- On the way home the old commit and uncommitted changes are saved under a backup ref, untracked files in
  the way are set aside, and a patch that does not apply changes nothing.
- One holder runs a chat at a time. An epoch fences every write.

**Transcripts** (`acpmux/src/native.rs`): Claude Code keeps a session at
`~/.claude/projects/<cwd with dashes>/<session id>.jsonl` plus a side folder; Codex at
`~/.codex/sessions/YYYY/MM/DD/rollout-*-<session id>.jsonl`. On restore only the Claude project folder name
is rebuilt from the new cwd. An existing different file is kept as `.before-cloud-copy`. The target restarts
the agent on the same session id (Claude `--resume`, or ACP `session/load`).

### What cloud-ts does

| Piece | File |
| --- | --- |
| Types and limits | `packages/protocol/src/ext/move.ts` |
| Control-plane feature (routes, tables, policy, takeover) | `server/control/src/features/move.ts` |
| Machine extension (restore, export, release) | `apps/machine/src/ext/move.ts` |
| Git, chunk and transcript code shared by both ends | `packages/client/src/move-git.ts` |
| Local half for the composer | `packages/client/src/move.ts` |
| Tests | `test/move.test.ts`, with the harness stand-in `test/fake-acp-session.ts` |

```ts
import { moveToCloud, bringBack } from "cloud-ts/packages/client/src/move.ts";

const { thread } = await moveToCloud(client, { cwd, agent: "claude", agentSessionId });
// ...the chat continues in Cloud, in the same harness session...
const back = await bringBack(client, thread.id); // then resume back.agentSessionId in back.cwd
```

**The copy.** The working tree is captured as three commits without touching the folder, the index or the
branch: the checked-out commit, the staged index, and the files on disk (changes, deletions, and untracked
files that `.gitignore` lets through). A git bundle carries what the other side lacks. Before making it,
each side tells the other which commits it has (the last shared state and HEAD), so a repeat move sends only
new objects, and nothing at all when nothing changed. Snapshot commits use fixed dates, so equal files give
equal commit ids. Untracked files that look like secrets or are over 50 MB stay behind and are reported in
`skipped`. Files travel as content-addressed chunks of at most 1 MiB, at most 512 MiB per copy, and only
missing chunks are uploaded.

**Move to Cloud.** `moveToCloud` snapshots, uploads the bundle and the transcript, and posts the manifest.
The control plane places a thread (or reuses the chat's thread and machine on a repeat), the machine
restores the tree and writes the transcript under the machine's cwd, and the harness resumes the same
session with ACP `session/load`. The replayed history becomes the thread's log. On a repeat move the turns
the log already has are skipped, so each turn appears once. The local folder is not changed.

**Bring Back.** `bringBack` asks the machine for the same kind of copy, applies it locally, writes the
transcript where the local harness reads it, then commits. Only at commit does the machine's session stop.

- If the local folder is not as the chat left it, the apply is refused with `MoveError` code `conflict`,
  naming the files, and nothing changes. With `force` the local work is replaced and kept as a commit under
  `refs/cmux/move/before/<time>`.
- A running turn refuses the move (`busy`) unless `interrupt` is set.
- If a prompt reaches the chat between the copy and the commit, the commit is refused and `bringBack`
  fetches a fresh copy once.
- The machine stays; idle pause takes care of it.

**AutoCloud.** Each chat has a policy, `here`, `auto` or `cloud`, with the meanings of the table above
(`here` is the current `local`), a place, and an epoch that goes up on every change of place. A move asked
for by hand on a `here` chat sets `cloud`; a Bring Back by hand on a `cloud` chat sets `here`; `auto` stays.

| Route | Use |
| --- | --- |
| `POST /v1/move/chats` | Register a local chat (idempotent), optionally with a policy. |
| `GET /v1/move/chats`, `GET /v1/move/chats/:id` | Records; `:id` is a chat id or a thread id. The single read also answers what to do now. |
| `PUT /v1/move/chats/:id/policy` | Set the policy; answers what to do now. |
| `POST /v1/move/presence` | The computer reports `awake` or `sleeping` and its local chats with their work state. Renews a lease (45 s, renew every 10 s) and answers the actions: `move_to_cloud`, `bring_back`, `wait_turn_end`, `stop_local`. |
| `POST /v1/move/chats/:id/to-cloud` | Store a copy; with `activate: false` only store it (a checkpoint). |
| `POST /v1/move/chats/:id/back/begin`, `/back/commit`, `/back/abort` | Bring Back. |
| `POST /v1/move/chats/:id/haves`, `/v1/move/blobs/...` | Incremental base and chunk store. |

- At sleep the client calls `handoff(client, { state: "sleeping", ... })`: it stops each Auto chat locally
  and moves it; a chat with work in progress gets a continuation prompt in Cloud.
- At wake `handoff(..., { state: "awake" })` brings idle Auto chats home. A chat with a running turn answers
  `wait_turn_end`, and a client that called `watchMoves` gets an `action` notice when the turn ends.
- If the computer goes away without a word (lease lapsed) while an Auto chat had work in progress and a
  checkpoint is stored, the control plane takes the chat over from that checkpoint. When the computer
  returns and reports the chat as local, the answer is `stop_local`.

### Differences from the current Cloud, and what is not done

- Takeover needs a checkpoint the client stored (`checkpoint()`); cloud-ts does not upload continuously, and
  the client has no self-stop timer yet. The composer integration must stop the local harness when it gets
  `stop_local`, and should stop Auto chats itself when presence calls keep failing.
- Leftover local changes after a takeover are not turned into a patch for the person to apply. A later Bring
  Back reports them as a conflict.
- Bring Back replaces the local state when it is unchanged and refuses otherwise. There is no three-way
  merge.
- Only git folders with at least one commit move. A folder without a repository is refused. The stash,
  submodule contents and files excluded by `.gitignore` do not travel.
- Only harnesses that support ACP `session/load` can move. Transcript content is not rewritten for the new
  cwd, as in the current Cloud; only the Claude project folder name is.
- A prompt sent between `back/begin` and `back/commit` is detected at commit, not blocked.
- On the local driver a real harness reads the person's own home. Set `CLOUD_TS_HARNESS_HOME` on the machine
  when its harness home differs from the machine home.

## Part 2: host calls

### What the current Cloud does

One narrow path, `agent-session-host-call-v1`, carries calls that act on the chat's own place on the Mac
(the workspace and tab that show the chat). There is no general relay to the Mac's control socket.

- **Caller.** The agent on the machine runs the normal `cmux` CLI or `cmux mcp`
  (`cmux-tui/crates/cmux-tui/src/cli/cloud_host_call.rs`). A call is carried when it comes from an agent
  session, the operation is on a forwarded list, and every id is absent or `current`/`caller`.
- **Transport.** CLI to the machine daemon's unix socket, then a stream event to the Mac app's attachment
  for that session, then a reply event back (`cmux-tui/crates/cmux-tui-core/src/server/agent_session_host_call.rs`).
- **Shape.** One answer per call; no streaming and no cancellation. The daemon waits 15 s
  (`host_call.timeout`). At most 64 calls wait at once. Params are an object of at most 16 KiB. Operation
  names are lowercase letters, `.` and `_`, at most 64 bytes.
- **No app connected** answers `host_call.no_app`, and the CLI then runs the call on the machine instead.
- **Authorization is the Mac's.** `Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/CloudCallerPolicy.swift`
  holds a fixed allowlist (rename the chat's workspace or tab, create a notification, set or clear the
  workspace status and progress, append to the workspace log, read the chat's own workspace or tab).
  Anything else is denied. Ids must be `current` or `caller`. Each operation has its own field allowlist, so
  command-bearing fields never pass. A read-only view, a machine that is not the person's own, and a closed
  tab each refuse.
- **Target.** Among the owner's live, writable attachments for the session, the first in a stable order.
  A reply counts once, and only from the client the call went to.
- The general rules for any relay are in `skills/cmux-socket-policy/references/remote-relay-authorization.md`:
  default deny, an explicit allowlist scoped to the session's objects, command-bearing params denied on
  every method, every id param scoped, and policy tests.

### What cloud-ts does

| Piece | File |
| --- | --- |
| Types, limits, error codes | `packages/protocol/src/ext/host.ts` |
| Control-plane feature (routing, deadline, log) | `server/control/src/features/host.ts` |
| Machine extension (unix socket, MCP entry) | `apps/machine/src/ext/host.ts` |
| MCP server the harness is configured with | `apps/machine/src/ext/host-mcp.ts` |
| Host side for the composer | `packages/client/src/host.ts` |
| Tests | `test/host.test.ts` |

```ts
import { serveHost } from "cloud-ts/packages/client/src/host.ts";

const host = serveHost(client, {
  hostId: "this-mac",
  operations: {
    "notification.create": { params: ["title", "body"], handler: (p, call) => notify(call.threadId, p) },
  },
});
```

**Path.** Every ACP session on a machine is configured with the `cmux-host` MCP server, which has two tools:
`host_operations` and `host_call`. It talks to the machine extension's unix socket (mode 0600, one JSON
object per line; any process of the machine user can use it directly). The extension sends the call to the
control plane on the machine's link. The control plane finds the thread from the session, picks the owner's
most recently registered host, and sends the call on that client's live socket. Chunks and the answer
return the same way.

**Shape.** Each hop has its own call id. A call gets zero or more `chunk` messages, then exactly one
`result` or `error`. The default deadline is 15 s; a caller may ask for up to 10 minutes. The caller can
cancel, a caller that disconnects is cancelled, and a deadline that passes cancels too; in each case the
host's handler sees its `AbortSignal` fire. Limits are those of the current Cloud: 64 waiting calls per
machine, 16 KiB of params, the same operation name pattern.

| Code | When |
| --- | --- |
| `host.offline` | No host of the thread's owner is connected, or it went away mid-call. Answered at once. |
| `host.denied` | The operation is not on the host's allowlist. |
| `host.bad_params` | A field the operation does not list, a command-bearing field, or bad text. |
| `host.other_object` | An id field that is not `current` or `caller`. |
| `host.unknown_session` | The call names no session of the calling machine. |
| `host.bad_request`, `host.limit`, `host.timeout`, `host.cancelled`, `host.failed` | As named. |

Unlike the current Cloud, an offline host is an error: nothing falls back to running on the machine.

**Authorization.** The machine is an untrusted caller, as a relay client is in the relay rules.

1. Default deny. `serveHost` with no `operations` refuses every call. The control plane also carries only
   operations the host listed at registration, so a denied call never reaches the host.
2. An operation takes only the fields in its `params` list. Any other field refuses the call.
3. `command`, `initial_command`, `tmux_start_command` and `pane_start_command` refuse the call on every
   operation, at any depth, whether listed or not.
4. Fields that name an object (`workspace`, `tab`, `pane`, `surface`, `window`, `session`, `thread`,
   `machine`, and anything ending in `_id` or `_ids`) must be `current` or `caller`. The handler receives the
   thread id and resolves the chat's own place itself.
5. The control plane carries a call only for a session of a thread placed on the calling machine, and only
   to a host registered by that thread's creator in the same team. An answer counts once, and only from the
   socket the call went to.
6. Every call and how it ended is logged (`GET /v1/host/calls`).

The packages ship no operation. Whoever adds one must answer the three questions of the relay rules for it:
can it run a command or open content on the computer, can it change or close something the chat does not own,
does it show local state the chat has no business seeing. An operation with a yes is reshaped until every
answer is no. The current Cloud's allowlist above is the reviewed starting set.

The cmux bridge (`apps/cmux-bridge/src/host.ts`) registers the computer as a host while it runs and serves one
operation, `chat.read`. It takes no fields and answers what cmux here knows about the calling thread's chat:
`{ chat, folder, place, policy }`, where `folder` is the last name of the chat's folder, not its path.

1. Run a command or open content here: no. It reads two of the bridge's own files and takes no input.
2. Change or close something the chat does not own: no. It writes nothing, and the chat is found from the
   thread id the control plane attached to the call, never from a field the caller sends.
3. Show local state the chat has no business seeing: no. It answers only for the calling chat, with no path,
   no other chat and no file content. A thread this computer has no chat for gets an error.

Every other operation name is refused by the allowlist (`test/cmux-moves.test.ts`). `CMUX_CLOUD_V2_HOST=off`
keeps the computer from registering.

### What is not done

- No consent prompt and no per-thread allowlist; the allowlist is per host.
- With several hosts of one owner the most recently registered one is asked. There is no binding of a thread
  to the computer that shows it.
- A host re-registers every 10 s, so after a reconnect it can be offline for up to that long.
- If a machine's link drops mid-call, the call ends at its deadline, not at once.
