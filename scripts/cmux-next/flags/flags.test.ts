import { describe, expect, it } from "bun:test"
import { runCli } from "./cli.ts"
import { handleJsonRpc } from "./mcp.ts"

describe("cmux-flags CLI and MCP server", () => {
  it("runs rollout and simulate through CLI with actor headers", async () => {
    const calls: Array<{ url: string; method: string; headers: Record<string, string>; body: unknown }> = []
    const fetcher: typeof fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      calls.push({
        url: String(input),
        method: init?.method ?? "GET",
        headers: (init?.headers ?? {}) as Record<string, string>,
        body: init?.body ? JSON.parse(String(init.body)) : undefined
      })
      return new Response(JSON.stringify({ ok: true }), { status: 200 })
    }) as typeof fetch

    const lines: Array<string> = []
    const code = await runCli([
      "rollout", "onboarding-pricing-wall-release",
      "--env", "staging",
      "--percent", "25",
      "--reason", "staged rollout",
      "--token", "test-secret-token-123456"
    ], { fetcher, stdout: (s) => lines.push(s) })
    expect(code).toBe(0)
    expect(calls[0]).toMatchObject({
      url: "https://cloud-api-staging.cmux.dev/internal/v1/flags/onboarding-pricing-wall-release/rollout/staging",
      method: "POST",
      body: { enabled: true, percentage: 25, reason: "staged rollout", actorKind: "cli" }
    })
    expect(calls[0]!.headers["x-cmux-actor-kind"]).toBe("cli")
  })

  it("handles MCP initialize, tools/list, and audited tools/call", async () => {
    const init = await handleJsonRpc({ jsonrpc: "2.0", id: 1, method: "initialize" })
    expect((init?.result as any).serverInfo.name).toBe("cmux-flags")

    const list = await handleJsonRpc({ jsonrpc: "2.0", id: 2, method: "tools/list" })
    const toolNames = ((list?.result as any).tools as Array<{ name: string }>).map((t) => t.name)
    expect(toolNames).toContain("flags_rollout")
    expect(toolNames).toContain("flags_simulate")
    expect(toolNames).toContain("flags_rollback")

    const calls: Array<{ url: string; body: any }> = []
    const fetcher: typeof fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      calls.push({ url: String(input), body: init?.body ? JSON.parse(String(init.body)) : null })
      return new Response(JSON.stringify({ config: { revision: 2 } }), { status: 200 })
    }) as typeof fetch

    const callRes = await handleJsonRpc({
      jsonrpc: "2.0",
      id: 3,
      method: "tools/call",
      params: {
        name: "flags_rollout",
        arguments: {
          key: "onboarding-mobile-qr-release",
          env: "staging",
          percentage: 50,
          actorKind: "cli", // must not spoof MCP actorKind
          reason: "half of staging"
        }
      }
    }, { fetcher, token: "test-secret-token-123456" })
    expect((callRes?.result as any).isError).toBeUndefined()
    expect(calls[0]!.url).toBe("https://cloud-api-staging.cmux.dev/internal/v1/flags/onboarding-mobile-qr-release/rollout/staging")
    expect(calls[0]!.body.actorKind).toBe("mcp")

    // Notifications without id receive null (no response), and ping succeeds
    expect(await handleJsonRpc({ jsonrpc: "2.0", method: "notifications/cancelled" })).toBeNull()
    expect(await handleJsonRpc({ jsonrpc: "2.0", id: 9, method: "ping" })).toEqual({ jsonrpc: "2.0", id: 9, result: {} })
  })
})
