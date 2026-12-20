import { afterAll, describe, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  CloudClient,
  SpeculativePrewarmClient,
  createWorkspacePrewarmTransport,
} from "@cloud-ts/client";
import type { AgentKind, ChatEvent, ThreadInfo } from "@cloud-ts/protocol";
import type { Capabilities } from "@cloud-ts/protocol/ext/capabilities";
import { Bridge } from "../src/bridge.ts";
import { resolveBridgeTermTarget } from "../src/cli.ts";
import { CloudV3Bridge } from "../src/cloud-v3.ts";
import { CLOUD, Extras, type ExtSession } from "../src/extras.ts";
import { ModelLogins } from "../src/model-login.ts";
import { MoveRegistry, toCloud } from "../src/moves.ts";
import type { Json, RpcPeer } from "../src/rpc.ts";
import { SessionStore } from "../src/state.ts";
import { capabilities } from "../../../server/control/src/features/capabilities.ts";
import { cloudV3, cloudV3Feature } from "../../../server/control/src/features/cloud-v3.ts";
import type { Feature } from "../../../server/control/src/features/types.ts";
import { start } from "../../../server/control/src/main.ts";

/**
 * $0 Wire-Exact Multi-Harness Cloud v3 Bridge CI Suite.
 *
 * Exercises the real `cmux-bridge` Cloud v3 wiring (`Bridge`, `CloudV3Bridge`, `Extras`,
 * `ModelLogins`, `toCloud`, `resolveBridgeTermTarget`, `SpeculativePrewarmClient`) against an
 * in-process `server/control` instance using deterministic, in-memory wire-exact protocol
 * simulators for all 4 agent wire protocols:
 *   1. Anthropic Messages SSE (`claude`)
 *   2. OpenAI Responses SSE & WebSocket (`codex`)
 *   3. Google Gemini SSE (`gemini` / `agy`)
 *   4. OpenAI-Compatible Chat Completions SSE (`opencode` / `deepseek` / `kimi` / `morph`)
 *
 * Zero real LLM calls, zero external network calls, zero new dependencies, < 1s runtime.
 */

const TOKEN = "sim-bridge-api-token-CANARY-API-0001";
const tmpDirs: string[] = [];
const cleanups: Array<() => void> = [];

function mkTmp(prefix = "cmux-bridge-sim-"): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tmpDirs.push(dir);
  return dir;
}

afterAll(() => {
  for (const fn of cleanups.splice(0)) fn();
  for (const dir of tmpDirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function authHeaders(extra: Record<string, string> = {}): Record<string, string> {
  return { authorization: `Bearer ${TOKEN}`, "content-type": "application/json", ...extra };
}

type AcpNotification = { method: string; params: Json };

function makeTestPeer(): { peer: RpcPeer; notifications: AcpNotification[] } {
  const notifications: AcpNotification[] = [];
  const peer = {
    notify(method: string, params: Json) {
      notifications.push({ method, params });
    },
    async request<T = Json>() {
      return {} as T;
    },
  } as unknown as RpcPeer;
  return { peer, notifications };
}

function getSessionUpdates(notifications: AcpNotification[]): Array<Record<string, unknown>> {
  const out: Array<Record<string, unknown>> = [];
  for (const n of notifications) {
    if (n.method !== "session/update") continue;
    const upd = (n.params as { update?: Record<string, unknown> })?.update;
    if (upd) out.push(upd);
  }
  return out;
}

function findCloudMeta(notifications: AcpNotification[]): Record<string, unknown> | undefined {
  for (const upd of getSessionUpdates(notifications)) {
    const meta = (upd._meta as Record<string, unknown> | undefined)?.["cmux.cloud"] as
      | Record<string, unknown>
      | undefined;
    if (meta?.threadId && meta?.workspaceId) return meta;
  }
  return undefined;
}

// ============================================================================
// Wire-Exact In-Memory Protocol Simulators & Parsers ($0, zero network)
// ============================================================================

type SseFrame = { event?: string; data: string };

function encodeSse(frames: SseFrame[]): string {
  return frames
    .map((f) => `${f.event ? `event: ${f.event}\n` : ""}data: ${f.data}\n\n`)
    .join("");
}

function parseSseFrames(raw: string): SseFrame[] {
  const frames: SseFrame[] = [];
  for (const block of raw.split("\n\n")) {
    const trimmed = block.trim();
    if (!trimmed) continue;
    let event: string | undefined;
    const dataLines: string[] = [];
    for (const line of trimmed.split("\n")) {
      if (line.startsWith("event:")) event = line.slice("event:".length).trim();
      else if (line.startsWith("data:")) dataLines.push(line.slice("data:".length).trim());
    }
    if (dataLines.length > 0) frames.push({ event, data: dataLines.join("\n") });
  }
  return frames;
}

type SimWireHttpResponse = {
  status: number;
  headers: Record<string, string>;
  body: string;
};

type DecodedWireTurn = {
  thinking: string[];
  toolCalls: Array<{ id: string; name: string; input: Record<string, unknown> }>;
  text: string[];
  stopReason: string;
  pingCount: number;
  boundaryFreezeHintsMs: number[];
  sawDoneSentinel: boolean;
};

// 1. Anthropic Messages SSE (`claude`): thinking + tool_use + ping keepalives + 429 retry + 401 refresh
class AnthropicSseSimulator {
  attempts = 0;
  readonly seenTokens: string[] = [];
  readonly seenToolResults: Array<{ toolUseId: string; content: string }> = [];

  constructor(
    private readonly validToken: string,
    private readonly inject429Once = true,
    private readonly requireFreshToken = true,
  ) {}

  request(req: {
    token: string;
    toolResult?: { toolUseId: string; content: string };
  }): SimWireHttpResponse {
    this.attempts += 1;
    this.seenTokens.push(req.token);

    if (this.inject429Once && this.attempts === 1) {
      return {
        status: 429,
        headers: { "content-type": "application/json", "retry-after": "0" },
        body: JSON.stringify({
          type: "error",
          error: { type: "rate_limit_error", message: "Simulated 429 rate limit" },
        }),
      };
    }

    if (this.requireFreshToken && req.token !== this.validToken) {
      return {
        status: 401,
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          type: "error",
          error: { type: "authentication_error", message: "Simulated 401 expired OAuth token" },
        }),
      };
    }

    if (!req.toolResult) {
      return {
        status: 200,
        headers: { "content-type": "text/event-stream", "x-request-id": "req_sim_claude_1" },
        body: encodeSse([
          {
            event: "message_start",
            data: JSON.stringify({
              type: "message_start",
              message: {
                id: "msg_sim_claude_1",
                type: "message",
                role: "assistant",
                model: "claude-sonnet-4-20250514",
                content: [],
                stop_reason: null,
                usage: { input_tokens: 140, output_tokens: 1 },
              },
            }),
          },
          { event: "ping", data: JSON.stringify({ type: "ping" }) },
          {
            event: "content_block_start",
            data: JSON.stringify({
              type: "content_block_start",
              index: 0,
              content_block: { type: "thinking", thinking: "" },
            }),
          },
          {
            event: "content_block_delta",
            data: JSON.stringify({
              type: "content_block_delta",
              index: 0,
              delta: { type: "thinking_delta", thinking: "Checking Cloud Home workspace via Anthropic SSE." },
            }),
          },
          { event: "ping", data: JSON.stringify({ type: "ping" }) },
          { event: "content_block_stop", data: JSON.stringify({ type: "content_block_stop", index: 0 }) },
          {
            event: "content_block_start",
            data: JSON.stringify({
              type: "content_block_start",
              index: 1,
              content_block: { type: "tool_use", id: "toolu_sim_claude_01", name: "Bash", input: {} },
            }),
          },
          {
            event: "content_block_delta",
            data: JSON.stringify({
              type: "content_block_delta",
              index: 1,
              delta: { type: "input_json_delta", partial_json: "{\"command\":" },
            }),
          },
          {
            event: "content_block_delta",
            data: JSON.stringify({
              type: "content_block_delta",
              index: 1,
              delta: { type: "input_json_delta", partial_json: "\"pwd\"}" },
            }),
          },
          { event: "content_block_stop", data: JSON.stringify({ type: "content_block_stop", index: 1 }) },
          {
            event: "message_delta",
            data: JSON.stringify({
              type: "message_delta",
              delta: { stop_reason: "tool_use", stop_sequence: null },
              usage: { output_tokens: 48 },
            }),
          },
          { event: "message_stop", data: JSON.stringify({ type: "message_stop" }) },
        ]),
      };
    }

    this.seenToolResults.push(req.toolResult);
    return {
      status: 200,
      headers: { "content-type": "text/event-stream", "x-request-id": "req_sim_claude_2" },
      body: encodeSse([
        {
          event: "message_start",
          data: JSON.stringify({
            type: "message_start",
            message: {
              id: "msg_sim_claude_2",
              type: "message",
              role: "assistant",
              model: "claude-sonnet-4-20250514",
              content: [],
              stop_reason: null,
              usage: { input_tokens: 180, output_tokens: 1 },
            },
          }),
        },
        { event: "ping", data: JSON.stringify({ type: "ping" }) },
        {
          event: "content_block_start",
          data: JSON.stringify({
            type: "content_block_start",
            index: 0,
            content_block: { type: "text", text: "" },
          }),
        },
        {
          event: "content_block_delta",
          data: JSON.stringify({
            type: "content_block_delta",
            index: 0,
            delta: { type: "text_delta", text: `Claude verified workspace: ${req.toolResult.content.trim()}` },
          }),
        },
        { event: "content_block_stop", data: JSON.stringify({ type: "content_block_stop", index: 0 }) },
        {
          event: "message_delta",
          data: JSON.stringify({
            type: "message_delta",
            delta: { stop_reason: "end_turn", stop_sequence: null },
            usage: { output_tokens: 16 },
          }),
        },
        { event: "message_stop", data: JSON.stringify({ type: "message_stop" }) },
      ]),
    };
  }
}

function parseAnthropicSse(raw: string): DecodedWireTurn {
  const frames = parseSseFrames(raw);
  const thinking: string[] = [];
  const text: string[] = [];
  const toolCalls: Array<{ id: string; name: string; input: Record<string, unknown> }> = [];
  const openTools = new Map<number, { id: string; name: string; partialJson: string }>();
  let pingCount = 0;
  let stopReason = "end_turn";

  for (const f of frames) {
    const payload = JSON.parse(f.data) as Record<string, unknown>;
    const type = payload.type as string;
    if (type === "ping") {
      pingCount += 1;
      continue;
    }
    if (type === "content_block_start") {
      const idx = payload.index as number;
      const block = payload.content_block as Record<string, unknown>;
      if (block.type === "tool_use") {
        openTools.set(idx, {
          id: String(block.id),
          name: String(block.name),
          partialJson: "",
        });
      }
    } else if (type === "content_block_delta") {
      const idx = payload.index as number;
      const delta = payload.delta as Record<string, unknown>;
      if (delta.type === "thinking_delta" && typeof delta.thinking === "string") {
        thinking.push(delta.thinking);
      } else if (delta.type === "text_delta" && typeof delta.text === "string") {
        text.push(delta.text);
      } else if (delta.type === "input_json_delta" && typeof delta.partial_json === "string") {
        const entry = openTools.get(idx);
        if (entry) entry.partialJson += delta.partial_json;
      }
    } else if (type === "content_block_stop") {
      const idx = payload.index as number;
      const entry = openTools.get(idx);
      if (entry) {
        toolCalls.push({
          id: entry.id,
          name: entry.name,
          input: JSON.parse(entry.partialJson || "{}") as Record<string, unknown>,
        });
        openTools.delete(idx);
      }
    } else if (type === "message_delta") {
      const delta = payload.delta as { stop_reason?: string } | undefined;
      if (delta?.stop_reason) stopReason = delta.stop_reason;
    }
  }

  return {
    thinking,
    toolCalls,
    text,
    stopReason,
    pingCount,
    boundaryFreezeHintsMs: [],
    sawDoneSentinel: false,
  };
}

// 2. OpenAI Responses SSE & WS (`codex`): reasoning + function_call + function_call_output + 0ms boundary freeze hints
class OpenAiResponsesSimulator {
  readonly seenOutputs: Array<{ callId: string; output: string }> = [];

  streamFrames(req: {
    transport: "sse" | "ws";
    functionCallOutput?: { call_id: string; output: string };
  }): { headers: Record<string, string>; sseBody?: string; wsFrames?: string[] } {
    const events: Array<{ type: string; [k: string]: unknown }> = !req.functionCallOutput
      ? [
          {
            type: "response.created",
            response: { id: "resp_sim_codex_1", status: "in_progress", model: "gpt-5.3-codex" },
          },
          {
            type: "response.reasoning_summary_text.delta",
            item_id: "rs_1",
            delta: "Inspecting workspace target before executing command.",
          },
          {
            type: "response.output_item.added",
            output_index: 0,
            item: {
              id: "fc_1",
              type: "function_call",
              call_id: "call_sim_codex_01",
              name: "shell",
              arguments: "",
            },
          },
          {
            type: "response.function_call_arguments.delta",
            item_id: "fc_1",
            call_id: "call_sim_codex_01",
            delta: "{\"command\":",
          },
          {
            type: "response.function_call_arguments.delta",
            item_id: "fc_1",
            call_id: "call_sim_codex_01",
            delta: "\"git status --short\"}",
          },
          {
            type: "response.function_call_arguments.done",
            item_id: "fc_1",
            call_id: "call_sim_codex_01",
            arguments: "{\"command\":\"git status --short\"}",
          },
          {
            type: "response.boundary_freeze_hint",
            freeze_ms: 0,
            reason: "tool_boundary",
          },
          {
            type: "response.completed",
            response: { id: "resp_sim_codex_1", status: "completed" },
          },
        ]
      : (() => {
          this.seenOutputs.push({
            callId: req.functionCallOutput.call_id,
            output: req.functionCallOutput.output,
          });
          return [
            {
              type: "response.created",
              response: { id: "resp_sim_codex_2", status: "in_progress", model: "gpt-5.3-codex" },
            },
            {
              type: "response.output_text.delta",
              item_id: "msg_1",
              delta: `Codex (${req.transport}) verified workspace: `,
            },
            {
              type: "response.output_text.delta",
              item_id: "msg_1",
              delta: req.functionCallOutput.output.trim(),
            },
            {
              type: "response.boundary_freeze_hint",
              freeze_ms: 0,
              reason: "turn_complete",
            },
            {
              type: "response.completed",
              response: { id: "resp_sim_codex_2", status: "completed" },
            },
          ];
        })();

    const headers = {
      "content-type": req.transport === "sse" ? "text/event-stream" : "application/json",
      "x-cmux-boundary-freeze-ms": "0",
    };
    if (req.transport === "sse") {
      return {
        headers,
        sseBody: encodeSse(events.map((ev) => ({ event: ev.type, data: JSON.stringify(ev) }))),
      };
    }
    return {
      headers,
      wsFrames: events.map((ev) => JSON.stringify(ev)),
    };
  }
}

function parseOpenAiResponses(input: {
  headers: Record<string, string>;
  sseBody?: string;
  wsFrames?: string[];
}): DecodedWireTurn {
  const rawPayloads =
    input.sseBody !== undefined
      ? parseSseFrames(input.sseBody).map((f) => JSON.parse(f.data) as Record<string, unknown>)
      : (input.wsFrames ?? []).map((frame) => JSON.parse(frame) as Record<string, unknown>);

  const thinking: string[] = [];
  const text: string[] = [];
  const toolCalls: Array<{ id: string; name: string; input: Record<string, unknown> }> = [];
  const callsById = new Map<string, { name: string; args: string }>();
  const boundaryFreezeHintsMs: number[] = [];

  if (input.headers["x-cmux-boundary-freeze-ms"] !== undefined) {
    boundaryFreezeHintsMs.push(Number(input.headers["x-cmux-boundary-freeze-ms"]));
  }

  for (const ev of rawPayloads) {
    const type = String(ev.type);
    if (type === "response.reasoning_summary_text.delta" && typeof ev.delta === "string") {
      thinking.push(ev.delta);
    } else if (type === "response.output_item.added") {
      const item = ev.item as Record<string, unknown>;
      if (item?.type === "function_call") {
        callsById.set(String(item.call_id), { name: String(item.name), args: "" });
      }
    } else if (type === "response.function_call_arguments.delta") {
      const entry = callsById.get(String(ev.call_id));
      if (entry && typeof ev.delta === "string") entry.args += ev.delta;
    } else if (type === "response.function_call_arguments.done") {
      const callId = String(ev.call_id);
      const entry = callsById.get(callId);
      const rawArgs = typeof ev.arguments === "string" ? ev.arguments : entry?.args ?? "{}";
      toolCalls.push({
        id: callId,
        name: entry?.name ?? "function",
        input: JSON.parse(rawArgs) as Record<string, unknown>,
      });
    } else if (type === "response.output_text.delta" && typeof ev.delta === "string") {
      text.push(ev.delta);
    } else if (type === "response.boundary_freeze_hint" && typeof ev.freeze_ms === "number") {
      boundaryFreezeHintsMs.push(ev.freeze_ms);
    }
  }

  return {
    thinking,
    toolCalls,
    text,
    stopReason: toolCalls.length > 0 ? "tool_use" : "end_turn",
    pingCount: 0,
    boundaryFreezeHintsMs,
    sawDoneSentinel: false,
  };
}

// 3. Google Gemini SSE (`gemini` / `agy`): functionCall + functionResponse + 401 auth refresh
class GeminiSseSimulator {
  attempts = 0;
  readonly seenFunctionResponses: Array<{ name: string; response: Record<string, unknown> }> = [];

  constructor(
    private readonly validToken: string,
    private readonly providerLabel: "gemini" | "agy",
  ) {}

  request(req: {
    token: string;
    functionResponse?: { name: string; response: Record<string, unknown> };
  }): SimWireHttpResponse {
    this.attempts += 1;
    if (req.token !== this.validToken) {
      return {
        status: 401,
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          error: {
            code: 401,
            message: "Request had invalid authentication credentials.",
            status: "UNAUTHENTICATED",
          },
        }),
      };
    }

    if (!req.functionResponse) {
      return {
        status: 200,
        headers: { "content-type": "text/event-stream" },
        body: encodeSse([
          {
            data: JSON.stringify({
              candidates: [
                {
                  content: {
                    role: "model",
                    parts: [{ thought: true, text: `Planning ${this.providerLabel} workspace inspection.` }],
                  },
                  index: 0,
                },
              ],
            }),
          },
          {
            data: JSON.stringify({
              candidates: [
                {
                  content: {
                    role: "model",
                    parts: [
                      {
                        functionCall: {
                          name: "workspace_exec",
                          args: { command: "ls -la /workspace" },
                        },
                      },
                    ],
                  },
                  finishReason: "STOP",
                  index: 0,
                },
              ],
            }),
          },
        ]),
      };
    }

    this.seenFunctionResponses.push(req.functionResponse);
    return {
      status: 200,
      headers: { "content-type": "text/event-stream" },
      body: encodeSse([
        {
          data: JSON.stringify({
            candidates: [
              {
                content: {
                  role: "model",
                  parts: [
                    {
                      text: `${this.providerLabel} verified Cloud Home: ${String(req.functionResponse.response.stdout ?? "").trim()}`,
                    },
                  ],
                },
                finishReason: "STOP",
                index: 0,
              },
            ],
            usageMetadata: { promptTokenCount: 95, candidatesTokenCount: 21, totalTokenCount: 116 },
          }),
        },
      ]),
    };
  }
}

function parseGeminiSse(raw: string): DecodedWireTurn {
  const frames = parseSseFrames(raw);
  const thinking: string[] = [];
  const text: string[] = [];
  const toolCalls: Array<{ id: string; name: string; input: Record<string, unknown> }> = [];
  let callCounter = 0;

  for (const f of frames) {
    const chunk = JSON.parse(f.data) as {
      candidates?: Array<{
        content?: {
          parts?: Array<{
            thought?: boolean;
            text?: string;
            functionCall?: { name: string; args?: Record<string, unknown> };
          }>;
        };
      }>;
    };
    for (const candidate of chunk.candidates ?? []) {
      for (const part of candidate.content?.parts ?? []) {
        if (part.thought && typeof part.text === "string") {
          thinking.push(part.text);
        } else if (part.functionCall) {
          callCounter += 1;
          toolCalls.push({
            id: `gemini_fc_${callCounter}`,
            name: part.functionCall.name,
            input: part.functionCall.args ?? {},
          });
        } else if (typeof part.text === "string") {
          text.push(part.text);
        }
      }
    }
  }

  return {
    thinking,
    toolCalls,
    text,
    stopReason: toolCalls.length > 0 ? "tool_use" : "end_turn",
    pingCount: 0,
    boundaryFreezeHintsMs: [],
    sawDoneSentinel: false,
  };
}

// 4. OpenAI-Compatible Chat Completions (`opencode` / `deepseek` / `kimi` / `morph`)
type OpenAiCompatProvider = "opencode" | "deepseek" | "kimi" | "morph";

class OpenAiChatCompletionsSimulator {
  readonly seenToolMessages: Array<{ toolCallId: string; content: string }> = [];

  constructor(
    private readonly provider: OpenAiCompatProvider,
    private readonly model: string,
  ) {}

  request(req: {
    toolMessage?: { toolCallId: string; content: string };
  }): SimWireHttpResponse {
    if (!req.toolMessage) {
      const id = `chatcmpl_sim_${this.provider}_1`;
      return {
        status: 200,
        headers: { "content-type": "text/event-stream" },
        body: encodeSse([
          {
            data: JSON.stringify({
              id,
              object: "chat.completion.chunk",
              model: this.model,
              choices: [
                {
                  index: 0,
                  delta: {
                    role: "assistant",
                    reasoning_content: `Reasoning on ${this.provider} (${this.model}) before workspace tool call.`,
                  },
                  finish_reason: null,
                },
              ],
            }),
          },
          {
            data: JSON.stringify({
              id,
              object: "chat.completion.chunk",
              model: this.model,
              choices: [
                {
                  index: 0,
                  delta: {
                    tool_calls: [
                      {
                        index: 0,
                        id: `call_${this.provider}_01`,
                        type: "function",
                        function: { name: "exec_home", arguments: "{\"command\":" },
                      },
                    ],
                  },
                  finish_reason: null,
                },
              ],
            }),
          },
          {
            data: JSON.stringify({
              id,
              object: "chat.completion.chunk",
              model: this.model,
              choices: [
                {
                  index: 0,
                  delta: {
                    tool_calls: [
                      {
                        index: 0,
                        function: { arguments: `"echo ${this.provider}-ok"}` },
                      },
                    ],
                  },
                  finish_reason: null,
                },
              ],
            }),
          },
          {
            data: JSON.stringify({
              id,
              object: "chat.completion.chunk",
              model: this.model,
              choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }],
            }),
          },
          { data: "[DONE]" },
        ]),
      };
    }

    this.seenToolMessages.push(req.toolMessage);
    const id = `chatcmpl_sim_${this.provider}_2`;
    return {
      status: 200,
      headers: { "content-type": "text/event-stream" },
      body: encodeSse([
        {
          data: JSON.stringify({
            id,
            object: "chat.completion.chunk",
            model: this.model,
            choices: [
              {
                index: 0,
                delta: {
                  role: "assistant",
                  content: `${this.provider}/${this.model} done: ${req.toolMessage.content.trim()}`,
                },
                finish_reason: null,
              },
            ],
          }),
        },
        {
          data: JSON.stringify({
            id,
            object: "chat.completion.chunk",
            model: this.model,
            choices: [{ index: 0, delta: {}, finish_reason: "stop" }],
          }),
        },
        { data: "[DONE]" },
      ]),
    };
  }
}

function parseOpenAiChatCompletionsSse(raw: string): DecodedWireTurn {
  const frames = parseSseFrames(raw);
  const thinking: string[] = [];
  const text: string[] = [];
  const toolsByIndex = new Map<number, { id: string; name: string; args: string }>();
  let stopReason = "end_turn";
  let sawDoneSentinel = false;

  for (const f of frames) {
    if (f.data === "[DONE]") {
      sawDoneSentinel = true;
      break;
    }
    const chunk = JSON.parse(f.data) as {
      choices?: Array<{
        delta?: {
          reasoning_content?: string;
          content?: string;
          tool_calls?: Array<{
            index: number;
            id?: string;
            function?: { name?: string; arguments?: string };
          }>;
        };
        finish_reason?: string | null;
      }>;
    };
    for (const choice of chunk.choices ?? []) {
      const delta = choice.delta;
      if (delta?.reasoning_content) thinking.push(delta.reasoning_content);
      if (delta?.content) text.push(delta.content);
      for (const tc of delta?.tool_calls ?? []) {
        const cur = toolsByIndex.get(tc.index) ?? { id: "", name: "", args: "" };
        if (tc.id) cur.id = tc.id;
        if (tc.function?.name) cur.name += tc.function.name;
        if (tc.function?.arguments) cur.args += tc.function.arguments;
        toolsByIndex.set(tc.index, cur);
      }
      if (choice.finish_reason === "tool_calls") stopReason = "tool_use";
      else if (choice.finish_reason === "stop") stopReason = "end_turn";
    }
  }

  const toolCalls = [...toolsByIndex.entries()]
    .sort(([a], [b]) => a - b)
    .map(([, tc]) => ({
      id: tc.id,
      name: tc.name,
      input: JSON.parse(tc.args || "{}") as Record<string, unknown>,
    }));

  return {
    thinking,
    toolCalls,
    text,
    stopReason,
    pingCount: 0,
    boundaryFreezeHintsMs: [],
    sawDoneSentinel,
  };
}

/**
 * Helper to publish a decoded two-phase wire turn (thinking -> tool_call -> execHome -> text -> turn_end)
 * directly onto a real `server/control` workspace thread while optionally firing a streaming prewarm hint.
 */
async function publishWireTurnToControl(opts: {
  append: (threadId: string, ev: ChatEvent) => void;
  threadId: string;
  workspaceId: string;
  cloudV3: CloudV3Bridge;
  turn1: DecodedWireTurn;
  runTurn2: (
    toolCall: { id: string; name: string; input: Record<string, unknown> },
    stdout: string,
  ) => Promise<DecodedWireTurn> | DecodedWireTurn;
  onStreamChunk?: () => Promise<void> | void;
}): Promise<void> {
  const { append, threadId, workspaceId, cloudV3, turn1, runTurn2, onStreamChunk } = opts;

  for (const thought of turn1.thinking) {
    append(threadId, { t: "thinking", text: thought });
    if (onStreamChunk) await onStreamChunk();
  }

  let finalTurn = turn1;
  if (turn1.toolCalls.length > 0) {
    const tc = turn1.toolCalls[0]!;
    const command = typeof tc.input.command === "string" ? tc.input.command : "pwd";
    append(threadId, {
      t: "tool",
      id: tc.id,
      title: `${tc.name}: ${command}`,
      name: tc.name,
      kind: "execute",
      status: "running",
      input: tc.input,
    });
    const execRes = await cloudV3.execHome({ workspaceId, threadId, command });
    append(threadId, { t: "tool_output", id: tc.id, data: execRes.stdout });
    append(threadId, {
      t: "tool",
      id: tc.id,
      title: `${tc.name}: ${command}`,
      name: tc.name,
      kind: "execute",
      status: execRes.ok ? "done" : "failed",
      input: tc.input,
      output: { stdout: execRes.stdout, exitCode: execRes.exitCode },
      exit: { code: execRes.exitCode, signal: null },
    });
    finalTurn = await runTurn2(tc, execRes.stdout);
  }

  for (const chunk of finalTurn.text) {
    append(threadId, { t: "text", text: chunk });
  }
  append(threadId, { t: "turn_end", stop: "end_turn" });
}

// ============================================================================
// End-to-End Multi-Harness Cloud v3 Bridge CI Tests
// ============================================================================

describe("Cloud v3 cmux-bridge wire-exact multi-harness CI suite ($0, zero network)", () => {
  test("feature-flag OFF preserves Cloud v2 behavior across all 4 harnesses with zero v3 traffic", async () => {
    const dir = mkTmp();
    const app = await start({
      port: 0,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      apiToken: TOKEN,
      dataDir: join(dir, "flag-off"),
      features: [capabilities, cloudV3],
      env: {},
    });
    cleanups.push(() => app.stop());

    const client = new CloudClient({ baseUrl: app.url, token: TOKEN });
    const v3Bridge = new CloudV3Bridge(client);
    expect(await v3Bridge.workspaceEnabled()).toBe(false);

    const caps = (await (await fetch(`${app.url}/v1/capabilities`, { headers: authHeaders() })).json()) as Capabilities;
    expect(caps.runtimes?.workspace.enabled).toBe(false);
    expect(caps.features["cloud-v3"]).toBeUndefined();

    for (const [method, path, body] of [
      ["POST", "/v1/cloud-v3/home", "{}"],
      ["POST", "/v1/cloud-v3/home/exec", JSON.stringify({ command: "pwd" })],
      ["GET", "/v1/cloud-v3/versions", undefined],
      ["POST", "/v1/cloud-v3/oauth/refresh-singleflight", JSON.stringify({ provider: "claude" })],
      ["POST", "/v1/workspaces/ws_off/prewarm", "{}"],
    ] as const) {
      const res = await fetch(`${app.url}${path}`, {
        method,
        headers: authHeaders(),
        ...(body ? { body } : {}),
      });
      expect(res.status).toBe(404);
      expect(((await res.json()) as { code?: string }).code).toBe("cloud_v3_disabled");
    }

    // Extras cloud_prewarm stays on Cloud v2 `/v1/prewarm` for all 4 harness families when flag is OFF.
    const prewarmCalls: string[] = [];
    const spyingClient = {
      async call<T>(method: string, path: string): Promise<T> {
        prewarmCalls.push(`${method} ${path}`);
        if (path === "/v1/capabilities") {
          return { ...caps, features: { ...caps.features, prewarm: true } } as T;
        }
        return { ok: true } as T;
      },
    } as unknown as CloudClient;
    const store = new SessionStore(join(dir, "sessions-off.json"));
    const extras = new Extras(
      {
        client: spyingClient,
        store,
        statePath: join(dir, "sessions-off.json"),
        size: "sm",
        log: () => {},
        persist: () => {},
        busy: () => false,
        bind: async () => {},
        cloudV3: new CloudV3Bridge(spyingClient),
      },
      { CMUX_CLOUD_V2_AUTO: "off", CMUX_CLOUD_V3_PREWARM_DEBOUNCE_MS: "0" },
    );

    for (const agent of ["claude", "codex", "gemini", "opencode"] as const) {
      const session: ExtSession = {
        id: `cv2_off_${agent}`,
        agent,
        model: `${agent}/default`,
        effort: "high",
        mode: "default",
        size: "sm",
        createdAt: Date.now(),
        lastSeq: 0,
      };
      await extras.setOption(session, CLOUD.prewarm, `sm:${agent}`);
    }
    extras.close();

    expect(prewarmCalls.some((c) => c === "POST /v1/prewarm")).toBe(true);
    expect(prewarmCalls.some((c) => c.includes("/v1/workspaces/"))).toBe(false);
    expect(prewarmCalls.some((c) => c.includes("/v1/cloud-v3/"))).toBe(false);

    // Terminal target resolver keeps legacy machine threads intact and rejects null-machine without workspace runtime.
    expect(
      resolveBridgeTermTarget({
        thread: { id: "thr_legacy", machineId: "m_legacy_1" },
        workspaceRuntimeEnabled: false,
      }),
    ).toEqual({ kind: "machine", machineId: "m_legacy_1", threadId: "thr_legacy" });
    expect(() =>
      resolveBridgeTermTarget({
        thread: { id: "thr_null_off", machineId: null },
        workspaceRuntimeEnabled: false,
      }),
    ).toThrow(/name a machine or workspace/);
  });

  test("Anthropic SSE (claude): thinking + tool_use + ping keepalives + 429 retry + 401 OAuth singleflight through real Bridge", async () => {
    const dir = mkTmp();
    const STALE_SECRET = "sk-ant-oat01-CANARY-CLAUDE-STALE-1111";
    const FRESH_SECRET = "sk-ant-oat01-CANARY-CLAUDE-FRESH-2222";
    const logs: string[] = [];
    const prewarmed: string[] = [];
    const execCommands: string[] = [];
    let oauthSingleflightCalls = 0;

    const sim = new AnthropicSseSimulator(FRESH_SECRET, true, true);
    let capturedThread: ThreadInfo | undefined;
    let triggerTurn!: (thread: ThreadInfo) => void;
    const threadReady = new Promise<ThreadInfo>((resolve) => {
      triggerTurn = resolve;
    });

    const hookFeature: Feature = {
      name: "sim-claude-hook",
      onThreadCreated(thread) {
        capturedThread = thread;
        triggerTurn(thread);
      },
    };

    const app = await start({
      port: 0,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      apiToken: TOKEN,
      dataDir: join(dir, "claude-v3"),
      features: [
        capabilities,
        cloudV3Feature({
          handlers: {
            exec: (req) => {
              execCommands.push(req.command);
              return {
                ok: true,
                workspaceId: req.workspaceId ?? "ws_home",
                exitCode: 0,
                stdout: "/home/cmux/cloud-home\n",
                stderr: "",
              };
            },
            refreshOAuth: (req) => {
              oauthSingleflightCalls += 1;
              return {
                ok: true,
                provider: req.provider,
                accountKey: req.accountKey ?? "claude-oauth",
                refreshedAt: 1_700_000_000_000,
                expiresAt: 1_700_003_600_000,
                env: { CLAUDE_CODE_OAUTH_TOKEN: FRESH_SECRET },
              };
            },
            prewarmWorkspace: (workspaceId) => {
              prewarmed.push(workspaceId);
              return { ok: true, workspaceId, state: "ready" };
            },
          },
        }),
        hookFeature,
      ],
      env: { CLOUD_TS_CLOUD_V3_ENABLED: "1" },
    });
    cleanups.push(() => app.stop());

    const client = new CloudClient({ baseUrl: app.url, token: TOKEN });
    const v3Bridge = new CloudV3Bridge(client, (line) => logs.push(line));
    const deliveredCreds: Array<{ threadId: string; env: Record<string, string> }> = [];
    const logins = new ModelLogins({
      source: async () => ({
        env: { CLAUDE_CODE_OAUTH_TOKEN: STALE_SECRET },
        expiresAt: Date.now() + 60_000,
        connection: "claude-oauth",
      }),
      put: async (threadId, creds) => {
        deliveredCreds.push({ threadId, env: creds.env });
      },
      baseUrl: app.url,
      log: (line) => logs.push(line),
      refreshSingleflight: async (req) => {
        const res = await v3Bridge.refreshOAuthSingleflight({
          provider: req.agent,
          accountKey: req.connection,
          threadId: req.threadId,
          expiresAt: req.expiresAt,
        });
        return res.ok && res.env ? { env: res.env, expiresAt: res.expiresAt, connection: req.connection } : undefined;
      },
    });
    cleanups.push(() => logins.close());

    const extras = new Extras(
      {
        client,
        store: new SessionStore(join(dir, "claude-extras.json")),
        statePath: join(dir, "claude-extras.json"),
        size: "sm",
        log: (line) => logs.push(line),
        persist: () => {},
        busy: () => false,
        bind: async () => {},
        cloudV3: v3Bridge,
      },
      { CMUX_CLOUD_V2_AUTO: "off", CMUX_CLOUD_V3_PREWARM_DEBOUNCE_MS: "0" },
    );
    cleanups.push(() => extras.close());

    const { peer, notifications } = makeTestPeer();
    const bridge = new Bridge(peer, {
      baseUrl: app.url,
      token: TOKEN,
      agent: "claude",
      size: "sm",
      statePath: join(dir, "claude-sessions.json"),
      terminalCommand: "cmux-cloud-v2 term",
      terminalArgv: ["cmux-cloud-v2", "term"],
      env: { CMUX_CLOUD_V2_AUTO: "off" },
      log: (line) => logs.push(line),
      modelLogin: async () => ({
        env: { CLAUDE_CODE_OAUTH_TOKEN: STALE_SECRET },
        expiresAt: Date.now() + 60_000,
        connection: "claude-oauth",
      }),
    });
    cleanups.push(() => bridge.close());

    const created = (await peer.onRequest!("session/new", { cwd: dir })) as { sessionId: string };
    const startLogin = await logins.forStart(created.sessionId, "claude", "claude-sonnet-4");
    let activeToken = startLogin!.env.CLAUDE_CODE_OAUTH_TOKEN!;

    const promptPromise = peer.onRequest!("session/prompt", {
      sessionId: created.sessionId,
      prompt: [{ type: "text", text: "Check my Cloud Home directory" }],
    }) as Promise<{ stopReason: string }>;

    const thread = await threadReady;
    expect(thread.machineId).toBeNull();
    expect(thread.runtime?.kind).toBe("workspace");
    const workspaceId = thread.runtime?.kind === "workspace" ? thread.runtime.workspaceId : "";
    expect(workspaceId).toBeTruthy();
    logins.started(created.sessionId, thread.id);

    // Wire-exact Anthropic retry loop: 429 -> retry -> 401 -> ModelLogins singleflight refresh -> 200 SSE
    let firstRes = sim.request({ token: activeToken });
    expect(firstRes.status).toBe(429);
    expect(firstRes.headers["retry-after"]).toBe("0");

    firstRes = sim.request({ token: activeToken });
    expect(firstRes.status).toBe(401);
    expect(await logins.refresh(created.sessionId)).toBe(true);
    expect(oauthSingleflightCalls).toBe(1);
    activeToken = deliveredCreds.at(-1)!.env.CLAUDE_CODE_OAUTH_TOKEN!;
    expect(activeToken).toBe(FRESH_SECRET);

    firstRes = sim.request({ token: activeToken });
    expect(firstRes.status).toBe(200);
    const turn1 = parseAnthropicSse(firstRes.body);
    expect(turn1.pingCount).toBe(2);
    expect(turn1.stopReason).toBe("tool_use");
    expect(turn1.toolCalls).toEqual([{ id: "toolu_sim_claude_01", name: "Bash", input: { command: "pwd" } }]);

    const extSession: ExtSession = {
      id: created.sessionId,
      agent: "claude",
      model: "claude/claude-sonnet-4",
      effort: "high",
      mode: "default",
      size: "sm",
      createdAt: Date.now(),
      lastSeq: 0,
    };

    await publishWireTurnToControl({
      append: (tid, ev) => app.control.append(tid, ev),
      threadId: thread.id,
      workspaceId,
      cloudV3: v3Bridge,
      turn1,
      onStreamChunk: async () => {
        await extras.setOption(extSession, CLOUD.prewarm, `workspace:${workspaceId}`);
      },
      runTurn2: (tc, stdout) => {
        const res2 = sim.request({ token: activeToken, toolResult: { toolUseId: tc.id, content: stdout } });
        expect(res2.status).toBe(200);
        const decoded2 = parseAnthropicSse(res2.body);
        expect(decoded2.pingCount).toBe(1);
        expect(decoded2.stopReason).toBe("end_turn");
        return decoded2;
      },
    });

    const result = await promptPromise;
    expect(result.stopReason).toBe("end_turn");
    expect(app.control.machines.size).toBe(0);
    expect(execCommands).toEqual(["pwd"]);
    expect(prewarmed).toEqual([workspaceId]);
    expect(sim.seenToolResults).toEqual([
      { toolUseId: "toolu_sim_claude_01", content: "/home/cmux/cloud-home\n" },
    ]);

    const updates = getSessionUpdates(notifications);
    expect(updates.some((u) => u.sessionUpdate === "agent_thought_chunk")).toBe(true);
    expect(updates.some((u) => u.sessionUpdate === "tool_call" && u.toolCallId === "toolu_sim_claude_01")).toBe(true);
    expect(
      updates.some(
        (u) => u.sessionUpdate === "tool_call_update" && u.toolCallId === "toolu_sim_claude_01" && u.status === "completed",
      ),
    ).toBe(true);
    expect(
      updates.some(
        (u) =>
          u.sessionUpdate === "agent_message_chunk" &&
          (u.content as { text?: string } | undefined)?.text?.includes("/home/cmux/cloud-home"),
      ),
    ).toBe(true);

    const cloudMeta = findCloudMeta(notifications);
    expect(cloudMeta).toBeDefined();
    expect(cloudMeta!.machineId).toBeNull();
    expect(cloudMeta!.workspaceId).toBe(workspaceId);
    expect(cloudMeta!.terminalArgv).toEqual([
      "cmux-cloud-v2",
      "term",
      "--thread",
      capturedThread!.id,
      "--workspace",
      workspaceId,
    ]);

    // Zero leaked secrets in bridge logs or ACP updates
    const serialized = `${logs.join("\n")}\n${JSON.stringify(notifications)}`;
    expect(serialized).not.toContain(STALE_SECRET);
    expect(serialized).not.toContain(FRESH_SECRET);
    expect(serialized).not.toContain(TOKEN);
  });

  test("OpenAI Responses SSE & WS (codex): reasoning + function_call + function_call_output + 0ms boundary freeze hints", async () => {
    for (const transport of ["sse", "ws"] as const) {
      const dir = mkTmp(`codex-${transport}-`);
      const logs: string[] = [];
      let resolveThread!: (thread: ThreadInfo) => void;
      const threadReady = new Promise<ThreadInfo>((r) => {
        resolveThread = r;
      });

      const app = await start({
        port: 0,
        pool: {},
        warmAgents: "",
        idlePauseMs: 0,
        development: false,
        apiToken: TOKEN,
        dataDir: join(dir, "control"),
        features: [
          capabilities,
          cloudV3Feature({
            handlers: {
              exec: (req) => ({
                ok: true,
                workspaceId: req.workspaceId ?? "ws_codex",
                exitCode: 0,
                stdout: `clean-tree-${transport}\n`,
                stderr: "",
              }),
            },
          }),
          {
            name: `sim-codex-${transport}`,
            onThreadCreated(t) {
              resolveThread(t);
            },
          },
        ],
        env: { CLOUD_TS_CLOUD_V3_ENABLED: "1" },
      });
      cleanups.push(() => app.stop());

      const client = new CloudClient({ baseUrl: app.url, token: TOKEN });
      const v3Bridge = new CloudV3Bridge(client, (line) => logs.push(line));
      const { peer, notifications } = makeTestPeer();
      const bridge = new Bridge(peer, {
        baseUrl: app.url,
        token: TOKEN,
        agent: "codex",
        size: "sm",
        statePath: join(dir, "sessions.json"),
        terminalCommand: "cmux-cloud-v2 term",
        terminalArgv: ["cmux-cloud-v2", "term"],
        env: { CMUX_CLOUD_V2_AUTO: "off" },
        log: (line) => logs.push(line),
        modelLogin: async () => undefined,
      });
      cleanups.push(() => bridge.close());

      const created = (await peer.onRequest!("session/new", { cwd: dir })) as { sessionId: string };
      const promptPromise = peer.onRequest!("session/prompt", {
        sessionId: created.sessionId,
        prompt: [{ type: "text", text: `Run codex over ${transport}` }],
      }) as Promise<{ stopReason: string }>;

      const thread = await threadReady;
      const workspaceId = thread.runtime?.kind === "workspace" ? thread.runtime.workspaceId : "";
      expect(thread.machineId).toBeNull();
      expect(workspaceId).toBeTruthy();

      // Workspace-bound terminal routing for codex workspace thread
      expect(resolveBridgeTermTarget({ thread, workspaceRuntimeEnabled: true })).toEqual({
        kind: "workspace",
        workspaceId,
        threadId: thread.id,
      });

      const sim = new OpenAiResponsesSimulator();
      const wire1 = sim.streamFrames({ transport });
      const turn1 = parseOpenAiResponses(wire1);
      expect(turn1.boundaryFreezeHintsMs).toEqual([0, 0]);
      expect(turn1.toolCalls).toEqual([
        { id: "call_sim_codex_01", name: "shell", input: { command: "git status --short" } },
      ]);

      let turn2FreezeHints: number[] = [];
      await publishWireTurnToControl({
        append: (tid, ev) => app.control.append(tid, ev),
        threadId: thread.id,
        workspaceId,
        cloudV3: v3Bridge,
        turn1,
        runTurn2: (tc, stdout) => {
          const wire2 = sim.streamFrames({
            transport,
            functionCallOutput: { call_id: tc.id, output: stdout },
          });
          const turn2 = parseOpenAiResponses(wire2);
          turn2FreezeHints = turn2.boundaryFreezeHintsMs;
          return turn2;
        },
      });

      const res = await promptPromise;
      expect(res.stopReason).toBe("end_turn");
      expect(turn2FreezeHints).toEqual([0, 0]);
      expect(sim.seenOutputs).toEqual([
        { callId: "call_sim_codex_01", output: `clean-tree-${transport}\n` },
      ]);
      expect(app.control.machines.size).toBe(0);

      const updates = getSessionUpdates(notifications);
      expect(updates.some((u) => u.sessionUpdate === "agent_thought_chunk")).toBe(true);
      expect(updates.some((u) => u.sessionUpdate === "tool_call" && u.toolCallId === "call_sim_codex_01")).toBe(true);
      expect(
        updates.some(
          (u) =>
            u.sessionUpdate === "agent_message_chunk" &&
            (u.content as { text?: string } | undefined)?.text?.includes(`Codex (${transport}) verified workspace`),
        ),
      ).toBe(true);
    }
  });

  test("Google Gemini SSE (gemini & agy): functionCall + functionResponse + coalesced 401 auth refresh", async () => {
    for (const variant of [
      { agent: "gemini" as const, providerLabel: "gemini" as const, envKey: "GEMINI_OAUTH_TOKEN" },
      { agent: "antigravity" as const, providerLabel: "agy" as const, envKey: "AGY_OAUTH_TOKEN" },
    ]) {
      const dir = mkTmp(`gemini-${variant.providerLabel}-`);
      const STALE_TOK = `ya29.CANARY-${variant.providerLabel.toUpperCase()}-STALE-3333`;
      const FRESH_TOK = `ya29.CANARY-${variant.providerLabel.toUpperCase()}-FRESH-4444`;
      const logs: string[] = [];
      let refreshBackendCalls = 0;
      let releaseRefresh: (() => void) | undefined;
      let resolveThread!: (thread: ThreadInfo) => void;
      const threadReady = new Promise<ThreadInfo>((r) => {
        resolveThread = r;
      });

      const app = await start({
        port: 0,
        pool: {},
        warmAgents: "",
        idlePauseMs: 0,
        development: false,
        apiToken: TOKEN,
        dataDir: join(dir, "control"),
        features: [
          capabilities,
          cloudV3Feature({
            handlers: {
              exec: (req) => ({
                ok: true,
                workspaceId: req.workspaceId ?? "ws_gemini",
                exitCode: 0,
                stdout: `README.md (${variant.providerLabel})\n`,
                stderr: "",
              }),
              refreshOAuth: async (req) => {
                refreshBackendCalls += 1;
                await new Promise<void>((resolve) => {
                  releaseRefresh = resolve;
                });
                return {
                  ok: true,
                  provider: req.provider,
                  accountKey: req.accountKey ?? `${variant.providerLabel}-acct`,
                  refreshedAt: 1_700_000_000_000,
                  expiresAt: 1_700_003_600_000,
                  env: { [variant.envKey]: FRESH_TOK },
                };
              },
            },
          }),
          {
            name: `sim-${variant.providerLabel}`,
            onThreadCreated(t) {
              resolveThread(t);
            },
          },
        ],
        env: { CLOUD_TS_CLOUD_V3_ENABLED: "1" },
      });
      cleanups.push(() => app.stop());

      const client = new CloudClient({ baseUrl: app.url, token: TOKEN });
      const v3Bridge = new CloudV3Bridge(client, (line) => logs.push(line));
      const { peer, notifications } = makeTestPeer();
      const bridge = new Bridge(peer, {
        baseUrl: app.url,
        token: TOKEN,
        agent: variant.agent,
        size: "sm",
        statePath: join(dir, "sessions.json"),
        terminalCommand: "cmux-cloud-v2 term",
        terminalArgv: ["cmux-cloud-v2", "term"],
        env: { CMUX_CLOUD_V2_AUTO: "off" },
        log: (line) => logs.push(line),
        modelLogin: async () => ({
          env: { [variant.envKey]: STALE_TOK },
          expiresAt: Date.now() + 60_000,
          connection: `${variant.providerLabel}-acct`,
        }),
      });
      cleanups.push(() => bridge.close());

      const created = (await peer.onRequest!("session/new", { cwd: dir })) as { sessionId: string };
      const promptPromise = peer.onRequest!("session/prompt", {
        sessionId: created.sessionId,
        prompt: [{ type: "text", text: `Inspect Cloud Home via ${variant.providerLabel}` }],
      }) as Promise<{ stopReason: string }>;

      const thread = await threadReady;
      const workspaceId = thread.runtime?.kind === "workspace" ? thread.runtime.workspaceId : "";
      expect(thread.machineId).toBeNull();
      expect(workspaceId).toBeTruthy();

      const sim = new GeminiSseSimulator(FRESH_TOK, variant.providerLabel);
      const unauthorized = sim.request({ token: STALE_TOK });
      expect(unauthorized.status).toBe(401);
      expect(unauthorized.body).toContain("UNAUTHENTICATED");

      // Two concurrent 401 refresh callers coalesce into ONE singleflight backend OAuth refresh.
      const r1 = v3Bridge.refreshOAuthSingleflight({
        provider: variant.agent,
        accountKey: `${variant.providerLabel}-acct`,
        threadId: thread.id,
      });
      const r2 = v3Bridge.refreshOAuthSingleflight({
        provider: variant.agent,
        accountKey: `${variant.providerLabel}-acct`,
        threadId: thread.id,
      });
      for (let i = 0; i < 50 && !releaseRefresh; i++) await Bun.sleep(2);
      expect(releaseRefresh).toBeDefined();
      releaseRefresh!();
      const [a1, a2] = await Promise.all([r1, r2]);
      expect(refreshBackendCalls).toBe(1);
      expect([a1.coalesced, a2.coalesced].sort()).toEqual([false, true]);
      const freshToken = a1.env![variant.envKey]!;
      expect(freshToken).toBe(FRESH_TOK);

      const okRes1 = sim.request({ token: freshToken });
      expect(okRes1.status).toBe(200);
      const turn1 = parseGeminiSse(okRes1.body);
      expect(turn1.thinking).toEqual([`Planning ${variant.providerLabel} workspace inspection.`]);
      expect(turn1.toolCalls).toEqual([
        { id: "gemini_fc_1", name: "workspace_exec", input: { command: "ls -la /workspace" } },
      ]);

      await publishWireTurnToControl({
        append: (tid, ev) => app.control.append(tid, ev),
        threadId: thread.id,
        workspaceId,
        cloudV3: v3Bridge,
        turn1,
        runTurn2: (tc, stdout) => {
          const okRes2 = sim.request({
            token: freshToken,
            functionResponse: { name: tc.name, response: { stdout, exitCode: 0 } },
          });
          expect(okRes2.status).toBe(200);
          return parseGeminiSse(okRes2.body);
        },
      });

      const done = await promptPromise;
      expect(done.stopReason).toBe("end_turn");
      expect(sim.seenFunctionResponses).toHaveLength(1);
      expect(app.control.machines.size).toBe(0);

      const updates = getSessionUpdates(notifications);
      expect(updates.some((u) => u.sessionUpdate === "agent_thought_chunk")).toBe(true);
      expect(updates.some((u) => u.sessionUpdate === "tool_call" && u.toolCallId === "gemini_fc_1")).toBe(true);
      expect(
        updates.some(
          (u) =>
            u.sessionUpdate === "agent_message_chunk" &&
            (u.content as { text?: string } | undefined)?.text?.includes(`${variant.providerLabel} verified Cloud Home`),
        ),
      ).toBe(true);

      const serialized = `${logs.join("\n")}\n${JSON.stringify(notifications)}`;
      expect(serialized).not.toContain(STALE_TOK);
      expect(serialized).not.toContain(FRESH_TOK);
    }
  });

  test("OpenAI-Compatible Chat Completions (opencode / deepseek / kimi / morph): reasoning_content + delta.tool_calls + [DONE]", async () => {
    const matrix: Array<{ provider: OpenAiCompatProvider; model: string }> = [
      { provider: "opencode", model: "opencode-default" },
      { provider: "deepseek", model: "deepseek-reasoner" },
      { provider: "kimi", model: "kimi-k2-thinking" },
      { provider: "morph", model: "morph-v3-fast" },
    ];

    const dir = mkTmp("oai-compat-matrix-");
    const threadWaiters = new Map<string, (t: ThreadInfo) => void>();
    const pendingThreads = new Map<string, ThreadInfo>();

    const app = await start({
      port: 0,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      apiToken: TOKEN,
      dataDir: join(dir, "control"),
      features: [
        capabilities,
        cloudV3Feature({
          handlers: {
            exec: (req) => ({
              ok: true,
              workspaceId: req.workspaceId ?? "ws_oai",
              exitCode: 0,
              stdout: `ran:${req.command}\n`,
              stderr: "",
            }),
          },
        }),
        {
          name: "sim-oai-compat",
          onThreadCreated(t) {
            const key = t.clientRef ?? t.id;
            const waiter = threadWaiters.get(key);
            if (waiter) {
              threadWaiters.delete(key);
              waiter(t);
            } else {
              pendingThreads.set(key, t);
            }
          },
        },
      ],
      env: { CLOUD_TS_CLOUD_V3_ENABLED: "1" },
    });
    cleanups.push(() => app.stop());

    const client = new CloudClient({ baseUrl: app.url, token: TOKEN });
    const v3Bridge = new CloudV3Bridge(client);

    for (const entry of matrix) {
      const { peer, notifications } = makeTestPeer();
      const bridge = new Bridge(peer, {
        baseUrl: app.url,
        token: TOKEN,
        agent: "opencode",
        size: "sm",
        statePath: join(dir, `sessions-${entry.provider}.json`),
        terminalCommand: "cmux-cloud-v2 term",
        terminalArgv: ["cmux-cloud-v2", "term"],
        env: { CMUX_CLOUD_V2_AUTO: "off" },
        modelLogin: async () => undefined,
      });
      cleanups.push(() => bridge.close());

      const created = (await peer.onRequest!("session/new", { cwd: dir })) as { sessionId: string };
      const threadReady = new Promise<ThreadInfo>((resolve) => {
        const already = pendingThreads.get(created.sessionId);
        if (already) {
          pendingThreads.delete(created.sessionId);
          resolve(already);
        } else {
          threadWaiters.set(created.sessionId, resolve);
        }
      });

      const promptPromise = peer.onRequest!("session/prompt", {
        sessionId: created.sessionId,
        prompt: [{ type: "text", text: `Run ${entry.provider} (${entry.model})` }],
      }) as Promise<{ stopReason: string }>;

      const thread = await threadReady;
      const workspaceId = thread.runtime?.kind === "workspace" ? thread.runtime.workspaceId : "";
      expect(thread.machineId).toBeNull();
      expect(workspaceId).toBeTruthy();

      const sim = new OpenAiChatCompletionsSimulator(entry.provider, entry.model);
      const wire1 = sim.request({});
      expect(wire1.status).toBe(200);
      const turn1 = parseOpenAiChatCompletionsSse(wire1.body);
      expect(turn1.sawDoneSentinel).toBe(true);
      expect(turn1.stopReason).toBe("tool_use");
      expect(turn1.thinking[0]).toContain(entry.provider);
      expect(turn1.toolCalls).toEqual([
        { id: `call_${entry.provider}_01`, name: "exec_home", input: { command: `echo ${entry.provider}-ok` } },
      ]);

      let sawDone2 = false;
      await publishWireTurnToControl({
        append: (tid, ev) => app.control.append(tid, ev),
        threadId: thread.id,
        workspaceId,
        cloudV3: v3Bridge,
        turn1,
        runTurn2: (tc, stdout) => {
          const wire2 = sim.request({ toolMessage: { toolCallId: tc.id, content: stdout } });
          expect(wire2.status).toBe(200);
          const turn2 = parseOpenAiChatCompletionsSse(wire2.body);
          sawDone2 = turn2.sawDoneSentinel;
          return turn2;
        },
      });

      const done = await promptPromise;
      expect(done.stopReason).toBe("end_turn");
      expect(sawDone2).toBe(true);
      expect(sim.seenToolMessages).toHaveLength(1);

      const updates = getSessionUpdates(notifications);
      expect(updates.some((u) => u.sessionUpdate === "agent_thought_chunk")).toBe(true);
      expect(updates.some((u) => u.sessionUpdate === "tool_call" && u.toolCallId === `call_${entry.provider}_01`)).toBe(true);
      expect(
        updates.some(
          (u) =>
            u.sessionUpdate === "agent_message_chunk" &&
            (u.content as { text?: string } | undefined)?.text?.includes(`${entry.provider}/${entry.model} done:`),
        ),
      ).toBe(true);
    }

    expect(app.control.machines.size).toBe(0);
  });

  test("local-to-cloud handoff (toCloud), workspace terminal routing, and clean rollback across all 4 harnesses", async () => {
    const dir = mkTmp("handoff-v3-");
    const app = await start({
      port: 0,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      apiToken: TOKEN,
      dataDir: join(dir, "control"),
      features: [capabilities, cloudV3Feature({ enabled: true })],
      env: {},
    });
    cleanups.push(() => app.stop());

    const client = new CloudClient({ baseUrl: app.url, token: TOKEN });
    const v3Bridge = new CloudV3Bridge(client);
    const registry = new MoveRegistry(join(dir, "moves.json"));

    const harnesses: AgentKind[] = ["claude", "codex", "gemini", "opencode"];
    for (const agent of harnesses) {
      let stopped = 0;
      let resumed = 0;
      const moved = await toCloud(
        {
          client,
          registry,
          cloudV3: v3Bridge,
          hostId: "sim-mac",
          local: {
            async get() {
              return {
                sessionId: `local_${agent}`,
                harness: agent,
                agent,
                agentSessionId: `sess_${agent}_1`,
                cwd: dir,
                title: `Move ${agent}`,
                working: false,
              };
            },
            async stop() {
              stopped += 1;
            },
            async resume() {
              resumed += 1;
            },
            async open() {
              return `shown_${agent}`;
            },
            close() {},
          },
        },
        `local_${agent}`,
      );

      expect(stopped).toBe(1);
      expect(resumed).toBe(0);
      expect(moved.thread.machineId).toBeNull();
      expect(moved.thread.runtime?.kind).toBe("workspace");
      const wsId = moved.thread.runtime?.kind === "workspace" ? moved.thread.runtime.workspaceId : "";
      expect(moved.entry.workspaceId).toBe(wsId);
      expect(moved.entry.place).toBe("cloud");

      // Workspace-bound terminal routing resolves moved thread + explicit `--workspace` override cleanly.
      expect(resolveBridgeTermTarget({ thread: moved.thread, workspaceRuntimeEnabled: true })).toEqual({
        kind: "workspace",
        workspaceId: wsId,
        threadId: moved.thread.id,
      });
      expect(
        resolveBridgeTermTarget({
          thread: moved.thread,
          workspaceId: "ws_override_99",
          workspaceRuntimeEnabled: true,
        }),
      ).toEqual({
        kind: "workspace",
        workspaceId: "ws_override_99",
        threadId: moved.thread.id,
      });
    }

    expect(app.control.machines.size).toBe(0);

    // Clean rollback: if createThread fails after local.stop, toCloud resumes the local session.
    let rollbackStopped = 0;
    let rollbackResumed = 0;
    const failingClient = Object.create(client) as CloudClient;
    failingClient.createThread = async () => {
      throw new Error("simulated upstream 503 during createThread");
    };
    await expect(
      toCloud(
        {
          client: failingClient,
          registry,
          cloudV3: v3Bridge,
          hostId: "sim-mac",
          local: {
            async get() {
              return {
                sessionId: "local_fail",
                harness: "claude",
                agent: "claude",
                agentSessionId: "sess_fail_1",
                cwd: dir,
                title: "Rollback test",
                working: false,
              };
            },
            async stop() {
              rollbackStopped += 1;
            },
            async resume() {
              rollbackResumed += 1;
            },
            async open() {
              return "shown_fail";
            },
            close() {},
          },
        },
        "local_fail",
      ),
    ).rejects.toThrow(/simulated upstream 503/);
    expect(rollbackStopped).toBe(1);
    expect(rollbackResumed).toBe(1);
  });

  test("streaming prewarm hints cooldown/error-swallow, OAuth singleflight fallback, and mid-stream error recovery", async () => {
    const dir = mkTmp("recovery-v3-");
    let prewarmHits = 0;
    let failNextPrewarm = false;

    const app = await start({
      port: 0,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      apiToken: TOKEN,
      dataDir: join(dir, "control"),
      features: [
        capabilities,
        cloudV3Feature({
          handlers: {
            prewarmWorkspace: (workspaceId) => {
              prewarmHits += 1;
              if (failNextPrewarm) throw new Error("simulated prewarm 503");
              return { ok: true, workspaceId, state: "ready" };
            },
          },
        }),
      ],
      env: { CLOUD_TS_CLOUD_V3_ENABLED: "1" },
    });
    cleanups.push(() => app.stop());

    const client = new CloudClient({ baseUrl: app.url, token: TOKEN });

    // 1. SpeculativePrewarmClient singleflight + cooldown + transient error swallowing on streaming hints.
    let nowMs = 1_000;
    const prewarmer = new SpeculativePrewarmClient({
      cloudWorkspaceV3Enabled: true,
      debounceMs: 0,
      cooldownMs: 30_000,
      errorBackoffMs: 5_000,
      now: () => nowMs,
      transport: createWorkspacePrewarmTransport(client),
    });

    const burst = await Promise.all([
      prewarmer.prewarmOnFocus("ws_stream_1"),
      prewarmer.prewarmOnFocus("ws_stream_1"),
      prewarmer.prewarmOnFocus("ws_stream_1"),
    ]);
    expect(prewarmHits).toBe(1);
    expect(burst[0]!.status).toBe("warmed");
    expect(burst.slice(1).every((r) => r.status === "in_flight_joined" || r.status === "cooldown")).toBe(true);

    // Within cooldown window: zero extra network calls.
    const withinCooldown = await prewarmer.prewarmOnFocus("ws_stream_1");
    expect(withinCooldown.status).toBe("cooldown");
    expect(prewarmHits).toBe(1);

    // Transient 503 after cooldown is swallowed cleanly without throwing.
    nowMs += 31_000;
    failNextPrewarm = true;
    const swallowed = await prewarmer.prewarmOnFocus("ws_stream_1");
    expect(swallowed.status).toBe("error_swallowed");
    expect(prewarmHits).toBe(2);
    prewarmer.dispose();

    // 2. ModelLogins.refresh falls back to local source when singleflight throws, without leaking secrets.
    const FALLBACK_SECRET = "sk-fallback-CANARY-SECRET-5555";
    const fallbackLogs: string[] = [];
    const delivered: Array<{ threadId: string; env: Record<string, string> }> = [];
    const logins = new ModelLogins({
      source: async () => ({
        env: { ANTHROPIC_API_KEY: FALLBACK_SECRET },
        expiresAt: Date.now() + 120_000,
        connection: "claude-fallback",
      }),
      put: async (threadId, creds) => {
        delivered.push({ threadId, env: creds.env });
      },
      baseUrl: app.url,
      log: (line) => fallbackLogs.push(line),
      refreshSingleflight: async () => {
        throw new Error("simulated singleflight 500");
      },
    });
    await logins.forStart("chat_fb", "claude", "claude-sonnet-4");
    logins.started("chat_fb", "thr_fb_1");
    expect(await logins.refresh("chat_fb")).toBe(true);
    expect(delivered).toEqual([{ threadId: "thr_fb_1", env: { ANTHROPIC_API_KEY: FALLBACK_SECRET } }]);
    expect(fallbackLogs.some((l) => l.includes("singleflight refresh fallback"))).toBe(true);
    expect(fallbackLogs.join("\n")).not.toContain(FALLBACK_SECRET);
    logins.close();

    // 3. Mid-stream error event cleanly ends a Bridge turn and surfaces the error message without hanging.
    let resolveErrThread!: (t: ThreadInfo) => void;
    const errThreadReady = new Promise<ThreadInfo>((r) => {
      resolveErrThread = r;
    });
    const errApp = await start({
      port: 0,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      apiToken: TOKEN,
      dataDir: join(dir, "control-err"),
      features: [
        capabilities,
        cloudV3Feature({ enabled: true }),
        {
          name: "sim-err-hook",
          onThreadCreated(t) {
            resolveErrThread(t);
          },
        },
      ],
      env: {},
    });
    cleanups.push(() => errApp.stop());

    const { peer, notifications } = makeTestPeer();
    const bridge = new Bridge(peer, {
      baseUrl: errApp.url,
      token: TOKEN,
      agent: "claude",
      size: "sm",
      statePath: join(dir, "err-sessions.json"),
      env: { CMUX_CLOUD_V2_AUTO: "off" },
      modelLogin: async () => undefined,
    });
    cleanups.push(() => bridge.close());

    const created = (await peer.onRequest!("session/new", { cwd: dir })) as { sessionId: string };
    const promptPromise = peer.onRequest!("session/prompt", {
      sessionId: created.sessionId,
      prompt: [{ type: "text", text: "trigger mid-stream error" }],
    }) as Promise<{ stopReason: string }>;

    const errThread = await errThreadReady;
    errApp.control.append(errThread.id, { t: "thinking", text: "Starting turn before simulated fault." });
    errApp.control.append(errThread.id, { t: "error", message: "Simulated upstream stream reset" });
    errApp.control.append(errThread.id, { t: "turn_end", stop: "error" });

    await expect(promptPromise).rejects.toThrow("Simulated upstream stream reset");
    const updates = getSessionUpdates(notifications);
    expect(updates.some((u) => u.sessionUpdate === "agent_thought_chunk")).toBe(true);
  });

  test("zero leaked secrets audit across all 4 harnesses (logs, telemetry, and ACP notifications)", async () => {
    const dir = mkTmp("secret-audit-");
    const canaries = [
      TOKEN,
      "sk-ant-oat01-CANARY-AUDIT-CLAUDE-9901",
      "sk-proj-CANARY-AUDIT-CODEX-9902",
      "ya29.CANARY-AUDIT-GEMINI-9903",
      "sk-or-v1-CANARY-AUDIT-OPENCODE-9904",
      "sk-ant-oat01-CANARY-AUDIT-REFRESHED-9999",
    ];
    const secretByAgent: Record<string, { envKey: string; value: string }> = {
      claude: { envKey: "CLAUDE_CODE_OAUTH_TOKEN", value: canaries[1]! },
      codex: { envKey: "OPENAI_API_KEY", value: canaries[2]! },
      gemini: { envKey: "GEMINI_OAUTH_TOKEN", value: canaries[3]! },
      opencode: { envKey: "OPENROUTER_API_KEY", value: canaries[4]! },
    };

    const allLogs: string[] = [];
    const allNotifications: AcpNotification[] = [];
    const threadWaiters = new Map<string, (t: ThreadInfo) => void>();
    const pendingThreads = new Map<string, ThreadInfo>();

    const app = await start({
      port: 0,
      pool: {},
      warmAgents: "",
      idlePauseMs: 0,
      development: false,
      apiToken: TOKEN,
      dataDir: join(dir, "control"),
      features: [
        capabilities,
        cloudV3Feature({
          handlers: {
            refreshOAuth: (req) => ({
              ok: true,
              provider: req.provider,
              accountKey: req.accountKey ?? "audit-acct",
              refreshedAt: 1_700_000_000_000,
              expiresAt: 1_700_003_600_000,
              env: { CLAUDE_CODE_OAUTH_TOKEN: canaries[5]! },
            }),
          },
        }),
        {
          name: "sim-audit",
          onThreadCreated(t) {
            const key = t.clientRef ?? t.id;
            const waiter = threadWaiters.get(key);
            if (waiter) {
              threadWaiters.delete(key);
              waiter(t);
            } else {
              pendingThreads.set(key, t);
            }
          },
        },
      ],
      env: { CLOUD_TS_CLOUD_V3_ENABLED: "1" },
    });
    cleanups.push(() => app.stop());

    const client = new CloudClient({ baseUrl: app.url, token: TOKEN });
    const v3Bridge = new CloudV3Bridge(client, (line) => allLogs.push(line));

    for (const agent of ["claude", "codex", "gemini", "opencode"] as const) {
      const secret = secretByAgent[agent]!;
      const { peer, notifications } = makeTestPeer();
      const bridge = new Bridge(peer, {
        baseUrl: app.url,
        token: TOKEN,
        agent,
        size: "sm",
        statePath: join(dir, `audit-${agent}.json`),
        terminalCommand: "cmux-cloud-v2 term",
        terminalArgv: ["cmux-cloud-v2", "term"],
        env: { CMUX_CLOUD_V2_AUTO: "off" },
        log: (line) => allLogs.push(line),
        modelLogin: async () => ({
          env: { [secret.envKey]: secret.value },
          expiresAt: Date.now() + 60_000,
          connection: `${agent}-audit`,
        }),
      });
      cleanups.push(() => bridge.close());

      const created = (await peer.onRequest!("session/new", { cwd: dir })) as { sessionId: string };
      const threadReady = new Promise<ThreadInfo>((resolve) => {
        const already = pendingThreads.get(created.sessionId);
        if (already) {
          pendingThreads.delete(created.sessionId);
          resolve(already);
        } else {
          threadWaiters.set(created.sessionId, resolve);
        }
      });

      const promptPromise = peer.onRequest!("session/prompt", {
        sessionId: created.sessionId,
        prompt: [{ type: "text", text: `Audit ${agent}` }],
      }) as Promise<{ stopReason: string }>;

      const thread = await threadReady;
      await v3Bridge.refreshOAuthSingleflight({ provider: agent, accountKey: `${agent}-audit`, threadId: thread.id });
      app.control.append(thread.id, { t: "text", text: `Audit complete for ${agent}` });
      app.control.append(thread.id, { t: "turn_end", stop: "end_turn" });

      const done = await promptPromise;
      expect(done.stopReason).toBe("end_turn");
      allNotifications.push(...notifications);
    }

    expect(allLogs.length).toBeGreaterThan(0);
    expect(allNotifications.length).toBeGreaterThan(0);

    const combinedTelemetry = `${allLogs.join("\n")}\n${JSON.stringify(allNotifications)}`;
    for (const canary of canaries) {
      expect(combinedTelemetry).not.toContain(canary);
    }
  });
});
