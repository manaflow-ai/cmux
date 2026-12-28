import { isInferenceMode, NEW_INFERENCE_CHAT, type AgentKind, type PromptPart } from "@cloud-ts/protocol";
import type { ThreadConfig } from "../control.ts";
import { visibleTo } from "../control.ts";
import { Refused, refusalFields } from "../refusal.ts";
import type { Feature, RequestCtx, RouteRequest } from "./types.ts";

// HTTP for harnesses and pickers. The live socket has the same calls as ops (`config`,
// `answer`, `unqueue`, `prompt` with `steer`); these routes serve the CLI and anything
// without a socket.
//
//   GET  /v1/harnesses[?machineId=]      every harness: installed, models, efforts, modes, commands
//   POST /v1/harnesses/:id/probe         start it once on a machine so its pickers are known
//   POST /v1/threads/:id/config          { model?, effort?, mode?, config? }   change pickers mid-thread
//   POST /v1/threads/:id/steer           { text, content? }                    prompt into the running turn
//   POST /v1/threads/:id/unqueue         { promptId }                          drop a queued prompt
//   POST /v1/threads/:id/permission      { requestId, optionId }               answer a permission card
//   POST /v1/threads/:id/answer          { requestId, action, content? }       answer an ask-user question

const json = (v: unknown, status = 200) => Response.json(v, { status });

export const harnesses: Feature = {
  name: "harnesses",
  routes(ctx) {
    const { control } = ctx;
    const thread = (req: RouteRequest, rc: RequestCtx) => {
      const t = control.getThread(req.params.id!);
      return t && visibleTo(rc.principal, t.teamId) ? t : null;
    };
    const onThread =
      <B>(f: (threadId: string, body: B, rc: RequestCtx) => unknown) =>
      async (req: RouteRequest, rc: RequestCtx) => {
        const t = thread(req, rc);
        if (!t) return json({ error: "not found" }, 404);
        try {
          const r = await f(t.id, (await req.json().catch(() => ({}))) as B, rc);
          return json({ ok: true, ...(r && typeof r === "object" ? r : {}) });
        } catch (e) {
          // A refusal (the chat's machine is gone) keeps its code and status.
          return e instanceof Refused ? json({ error: e.message, ...refusalFields(e) }, e.status) : json({ error: (e as Error).message }, 400);
        }
      };
    const configure = (pinned: boolean) => onThread<ThreadConfig>((id, b, rc) => {
      if (pinned && !isInferenceMode(b?.inferenceMode)) throw new Error("Unknown inference mode");
      // For effort and other non-model changes the pin is a precondition, never a request to change the route.
      if (pinned && b.model === undefined && control.getThread(id)?.inferenceMode !== b.inferenceMode) throw new Error(NEW_INFERENCE_CHAT);
      const inferenceMode = pinned && b.model === undefined ? undefined : b.inferenceMode;
      return control.configure(id, { model: b.model, inferenceMode, effort: b.effort, mode: b.mode, config: b.config }, rc.principal);
    });
    return {
      "GET /v1/harnesses": (_req, rc) => json({ harnesses: control.harnesses(rc.url.searchParams.get("machineId") ?? undefined, rc.principal) }),
      "POST /v1/harnesses/:id/probe": async (req, rc) => {
        const b = (await req.json().catch(() => ({}))) as { machineId?: string };
        control.probeHarness(req.params.id as AgentKind, b.machineId, rc.principal);
        return json({ ok: true });
      },
      "POST /v1/threads/:id/config": configure(false),
      "POST /v1/pinned/threads/:id/config": configure(true),
      "POST /v1/threads/:id/steer": onThread<{ text?: string; content?: PromptPart[] }>(async (id, b) => ({
        promptId: await control.prompt(id, b.text ?? "", { content: b.content, steer: true }),
      })),
      "POST /v1/threads/:id/unqueue": onThread<{ promptId: string }>((id, b) => control.unqueue(id, b.promptId)),
      "POST /v1/threads/:id/permission": onThread<{ requestId: string; optionId: string }>((id, b) => control.permission(id, b.requestId, b.optionId)),
      "POST /v1/threads/:id/answer": onThread<{ requestId: string; action: "accept" | "decline" | "cancel"; content?: Record<string, unknown> }>((id, b) =>
        control.answer(id, b.requestId, b.action ?? "accept", b.content),
      ),
    };
  },
};
