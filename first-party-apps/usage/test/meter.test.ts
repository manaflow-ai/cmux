import { describe, expect, test } from "bun:test"
import { normalizeMeter } from "../src/meter.ts"

describe("normalizeMeter", () => {
  test("keeps provider totals and clamps window percentages", () => {
    expect(
      normalizeMeter({
        providers: [
          {
            provider: "claude",
            chats: 3,
            working: 1,
            tokens24h: 12_345,
            costUsd24h: 1.25,
            calls24h: 8,
            limits: { plan: "Max", windows: [{ id: "five_hour", usedPercent: 120, resetsAtMs: 10 }], chat: "chat-1", reportedAtMs: 20 }
          }
        ],
        totals: { chats: 3, working: 1, tokens24h: 12_345, costUsd24h: 1.25, calls24h: 8 }
      })
    ).toEqual({
      providers: [
        {
          provider: "claude",
          chats: 3,
          working: 1,
          tokens24h: 12_345,
          costUsd24h: 1.25,
          calls24h: 8,
          limits: { plan: "Max", windows: [{ id: "five_hour", usedPercent: 100, resetsAtMs: 10 }], chat: "chat-1", reportedAtMs: 20 }
        }
      ],
      totals: { chats: 3, working: 1, tokens24h: 12_345, costUsd24h: 1.25, calls24h: 8 }
    })
  })

  test("derives absent totals from providers", () => {
    expect(
      normalizeMeter({
        providers: [
          { provider: "claude", chats: 2, working: 1, tokens24h: 100, costUsd24h: null, calls24h: 4, limits: null },
          { provider: "codex", chats: 1, working: 0, tokens24h: 50, costUsd24h: 0.5, calls24h: 2, limits: null }
        ]
      })?.totals
    ).toEqual({ chats: 3, working: 1, tokens24h: 150, costUsd24h: 0.5, calls24h: 6 })
  })

  test("preserves explicit zero totals", () => {
    expect(normalizeMeter({ providers: [{ provider: "claude", chats: 3, working: 2, tokens24h: 100, costUsd24h: 1, calls24h: 4, limits: null }], totals: { chats: 0, working: 0, tokens24h: 0, costUsd24h: 0, calls24h: 0 } })?.totals).toEqual({ chats: 0, working: 0, tokens24h: 0, costUsd24h: 0, calls24h: 0 })
  })

  test("drops malformed windows and top-level values", () => {
    expect(normalizeMeter(null)).toBeNull()
    expect(normalizeMeter([])).toBeNull()
    expect(normalizeMeter({ nope: true })).toBeNull()
    expect(normalizeMeter({ providers: [{ provider: "claude", chats: -1, working: 2, limits: { windows: [{ id: "bad" }, { id: "weekly", usedPercent: -5 }] } }] })).toEqual({
      providers: [{ provider: "claude", chats: 0, working: 2, tokens24h: null, costUsd24h: null, calls24h: null, limits: { plan: null, windows: [{ id: "weekly", usedPercent: 0, resetsAtMs: null }], chat: "", reportedAtMs: null } }],
      totals: { chats: 0, working: 2, tokens24h: null, costUsd24h: null, calls24h: null }
    })
  })
})
