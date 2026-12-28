import { isInferenceMode, NEW_INFERENCE_CHAT, type CreateThreadRequest, type MachineSize, type Principal, type PromptPart } from "@cloud-ts/protocol";
import type { Control } from "./control.ts";
import { visibleTo } from "./control.ts";
import { snapshotMachine } from "./features/snapshot-hooks.ts";
import type { FeatureCtx, RouteHandler, RouteRequest, Routes } from "./features/types.ts";
import { Refused, refusalFields } from "./refusal.ts";

// Runtime-neutral HTTP layer: a route table and a dispatcher that take a Request and give a
// Response. Bun.serve (server.ts) and a Worker's fetch both call `dispatch`.

const json = (v: unknown, status = 200) => Response.json(v, { status });
/** An error's answer: a refusal (refusal.ts) keeps its code, details and status; any other error is `status`. */
const failed = (e: unknown, status: number) =>
  e instanceof Refused ? json({ error: e.message, ...refusalFields(e) }, e.status) : json({ error: (e as Error).message }, status);

/** The built-in token auth: CLOUD_TS_API_TOKEN as a bearer or ?token=; none set: local admin. */
export function tokenAuth(req: Request, apiToken: string | undefined): Principal | null {
  const local: Principal = { kind: "user", userId: "local", teamId: "local", role: "admin" };
  if (!apiToken) return local;
  const h = req.headers.get("authorization");
  const q = new URL(req.url).searchParams.get("token");
  return h === `Bearer ${apiToken}` || q === apiToken ? local : null;
}

export async function authenticate(control: Control, req: Request, apiToken: string | undefined): Promise<Principal | null> {
  for (const f of control.features) {
    const p = await f.authenticate?.(req, control.ctx);
    if (p) return p;
  }
  // CLOUD_TS_AUTH_REQUIRED: without an operator token, nobody is the open local admin.
  if (!apiToken && control.ctx.env.CLOUD_TS_AUTH_REQUIRED) return null;
  return tokenAuth(req, apiToken);
}

export function coreRoutes(control: Control): Routes {
  const machineFor = (id: string, p: Principal | null) => {
    const m = control.getMachine(id);
    return m && visibleTo(p, m.teamId) ? m : null;
  };
  // A pinned request uses a path an old control plane cannot dispatch. Both versions keep the
  // same authentication, thread visibility, admission and idempotency checks.
  const create = (pinned: boolean): RouteHandler => async (req, rc) => {
    const b = (await req.json().catch(() => ({}))) as CreateThreadRequest;
    if (pinned && !isInferenceMode(b?.inferenceMode)) return json({ error: "Unknown inference mode" }, 400);
    try {
      return json({ thread: control.createThread(b, rc.principal) });
    } catch (e) {
      return failed(e, 400);
    }
  };
  const prompt = (pinned: boolean): RouteHandler => async (req, rc) => {
    const t = control.getThread(req.params.id!);
    if (!t || !visibleTo(rc.principal, t.teamId)) return json({ error: "not found" }, 404);
    const b = (await req.json()) as { text?: string; content?: PromptPart[]; steer?: boolean; inferenceMode?: unknown; submissionId?: string };
    if (pinned && (!isInferenceMode(b?.inferenceMode) || t.inferenceMode !== b.inferenceMode)) return json({ error: NEW_INFERENCE_CHAT }, 400);
    try {
      let replayFrom: number | undefined;
      const promptId = await control.prompt(t.id, b.text ?? "", {
        content: b.content, steer: b.steer, submissionId: b.submissionId,
        onReplay: (seq) => { replayFrom = seq; },
      });
      return json({ ok: true, promptId, replayFrom });
    } catch (e) {
      return failed(e, 400);
    }
  };
  return {
    "GET /v1/health": { public: true, handler: () => json({ ok: true }) },
    "GET /v1/me": (_r, rc) => json({ principal: rc.principal }),
    "GET /v1/machines": (_r, rc) => json({ machines: control.listMachines(rc.principal) }),
    "POST /v1/machines": async (req, rc) => {
      const b = (await req.json().catch(() => ({}))) as { size?: MachineSize; name?: string };
      const m = await control.createMachine({ size: b.size ?? "sm", name: b.name, teamId: rc.principal?.teamId ?? null, ownerId: rc.principal?.userId ?? null });
      return json({ machine: control.machineInfo(m) });
    },
    "GET /v1/machines/:id": (req, rc) => {
      const m = machineFor(req.params.id!, rc.principal);
      return m ? json({ machine: m }) : json({ error: "not found" }, 404);
    },
    "POST /v1/machines/:id/:action": async (req, rc) => {
      const { id, action } = req.params;
      if (!machineFor(id!, rc.principal)) return json({ error: "not found" }, 404);
      try {
        switch (action) {
          case "pause":
            await control.pauseMachine(id!);
            return json({ ok: true });
          case "resume":
            await control.resumeMachine(id!);
            return json({ ok: true });
          case "delete":
            await control.deleteMachine(id!);
            return json({ ok: true });
          case "snapshot":
            return json(await snapshotMachine(control.ctx, id!));
          case "exec": {
            const b = (await req.json()) as { cmd: string[]; cwd?: string };
            return json(await control.exec(id!, b.cmd, b.cwd));
          }
        }
      } catch (e) {
        return failed(e, 400);
      }
      // Not an action this server has: answer as any unknown route does (plain text), so a client
      // can tell a missing feature from a missing record.
      return new Response("not found", { status: 404 });
    },
    // `?clientRef=` narrows to the thread a client made under its own id.
    "GET /v1/threads": (_r, rc) => {
      const ref = rc.url.searchParams.get("clientRef");
      const all = control.listThreads(rc.principal);
      return json({ threads: ref === null ? all : all.filter((t) => t.clientRef === ref) });
    },
    "POST /v1/threads": create(false),
    "POST /v1/pinned/threads": create(true),
    "GET /v1/threads/:id": (req, rc) => {
      const t = control.getThread(req.params.id!);
      return t && visibleTo(rc.principal, t.teamId) ? json({ thread: t }) : json({ error: "not found" }, 404);
    },
    "GET /v1/threads/:id/events": (req, rc) => {
      const t = control.getThread(req.params.id!);
      if (!t || !visibleTo(rc.principal, t.teamId)) return json({ error: "not found" }, 404);
      const since = Number(new URL(req.url).searchParams.get("since") ?? 0);
      return json({ events: control.events(t.id, since) });
    },
    "POST /v1/threads/:id/prompt": prompt(false),
    "POST /v1/pinned/threads/:id/prompt": prompt(true),
    // The person is writing this chat's next prompt: a sleeping machine is woken now. Answered at once.
    "POST /v1/threads/:id/wake": (req, rc) => {
      const t = control.getThread(req.params.id!);
      if (!t || !visibleTo(rc.principal, t.teamId)) return json({ error: "not found" }, 404);
      return json({ ok: true, ...control.wakeThread(t.id) });
    },
    "POST /v1/threads/:id/cancel": (req, rc) => {
      const t = control.getThread(req.params.id!);
      if (!t || !visibleTo(rc.principal, t.teamId)) return json({ error: "not found" }, 404);
      control.cancel(t.id);
      return json({ ok: true });
    },
    // Removes the chat and its log; its machine stays. A chat that is starting or running is stopped first.
    "DELETE /v1/threads/:id": (req, rc) => {
      const t = control.getThread(req.params.id!);
      if (!t || !visibleTo(rc.principal, t.teamId)) return json({ error: "not found" }, 404);
      if (control.deleteThread(t.id) === "running") return json({ error: "the chat is running; stop it first", code: "chat_running" }, 409);
      return json({ ok: true });
    },
  };
}

type Compiled = { method: string; parts: string[]; handler: RouteHandler; public: boolean };

export function compile(routes: Routes): Compiled[] {
  const out: Compiled[] = [];
  for (const [key, v] of Object.entries(routes)) {
    const [method, path] = key.split(" ") as [string, string];
    const handler = typeof v === "function" ? v : v.handler;
    out.push({ method, parts: path.split("/").filter(Boolean), handler, public: typeof v !== "function" });
  }
  // Static segments before params, so /v1/machines/pool beats /v1/machines/:id.
  const score = (c: Compiled) => c.parts.map((p) => (p.startsWith(":") ? "1" : "0")).join("");
  return out.sort((a, b) => b.parts.length - a.parts.length || score(a).localeCompare(score(b)));
}

function match(c: Compiled, method: string, parts: string[]): Record<string, string> | null {
  if (c.method !== method || c.parts.length !== parts.length) return null;
  const params: Record<string, string> = {};
  for (let i = 0; i < parts.length; i++) {
    const p = c.parts[i]!;
    if (p.startsWith(":")) params[p.slice(1)] = decodeURIComponent(parts[i]!);
    else if (p !== parts[i]) return null;
  }
  return params;
}

/** All routes: core first, then each feature's, compiled once. Duplicate keys throw. */
export function buildRoutes(control: Control, ctx: FeatureCtx): Compiled[] {
  const all: Routes = { ...coreRoutes(control) };
  for (const f of control.features) {
    for (const [k, v] of Object.entries(f.routes?.(ctx) ?? {})) {
      if (k in all) throw new Error(`route ${k} defined twice (feature ${f.name})`);
      all[k] = v;
    }
  }
  return compile(all);
}

export async function dispatch(
  compiled: Compiled[],
  control: Control,
  req: Request,
  apiToken: string | undefined,
  setIdleTimeout?: (req: Request, seconds: number) => void,
): Promise<Response | null> {
  const url = new URL(req.url);
  const parts = url.pathname.split("/").filter(Boolean);
  for (const c of compiled) {
    const params = match(c, req.method, parts);
    if (!params) continue;
    const principal = await authenticate(control, req, apiToken);
    // `not_signed_in`: the code the cmux app's Cloud start card offers Sign in for (protocol ext/plan.ts).
    if (!c.public && !principal) return json({ error: "unauthorized", code: "not_signed_in" }, 401);
    const r = req as RouteRequest;
    Object.defineProperty(r, "params", { value: params, configurable: true });
    try {
      return await c.handler(r, { principal, url, setIdleTimeout: setIdleTimeout && ((s) => setIdleTimeout(req, s)) });
    } catch (e) {
      return failed(e, 500);
    }
  }
  return null;
}
