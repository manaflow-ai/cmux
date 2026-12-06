import { expect, test } from "bun:test";
import { CloudClient } from "../packages/client/src/index.ts";
import { OpError, Ops } from "../packages/client/src/ops.ts";

// `cloud chats delete th_…` against a backend older than the command (its copy of the control plane had no
// DELETE /v1/threads/:id yet) answered {"error": "chat th_…: not found", "code": "not_found"} for a chat that
// `cloud chats` listed and `cloud status` answered. The chat was there; the route was not.

function opsOver(answer: (method: string, path: string) => Response) {
  const fetch = (async (url: string | URL | Request, init?: RequestInit) => answer(init?.method ?? "GET", new URL(String(url)).pathname)) as typeof globalThis.fetch;
  return new Ops(new CloudClient({ baseUrl: "http://backend.invalid", fetch }));
}

const thread = { id: "th_0123456789abcdef0123", sessionId: "s_1", status: "error", marks: {}, lastSeq: 0 };

test("a backend without the route says it cannot remove chats, not that the chat is gone", async () => {
  const ops = opsOver((method) => (method === "DELETE" ? new Response("not found", { status: 404 }) : Response.json({ thread })));
  const e = await ops.chatDelete({ thread: thread.id }).then(
    () => null,
    (x) => x as OpError,
  );
  expect(e).toBeInstanceOf(OpError);
  expect(e!.code).toBe("server.unavailable");
  expect(e!.message).toContain("cannot remove chats yet");
});

test("a chat the backend no longer has is still not found, and one it removes is removed", async () => {
  const gone = opsOver((method) => (method === "DELETE" ? Response.json({ error: "not found" }, { status: 404 }) : Response.json({ thread })));
  const e = await gone.chatDelete({ thread: thread.id }).then(
    () => null,
    (x) => x as OpError,
  );
  expect(e!.code).not.toBe("server.unavailable");
  const ok = opsOver((method) => (method === "DELETE" ? Response.json({ ok: true }) : Response.json({ thread })));
  expect(await ok.chatDelete({ thread: thread.id })).toEqual({ deleted: [thread.id], failed: [] });
});
