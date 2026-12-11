import { PENDING_CONNECTION_TTL_MS, type Connection } from "@cmux/protocol"
import { describe, expect, it } from "vitest"
import { asSeen } from "../src/domains/connections.ts"
import { signedInWithInstall } from "./cloud-bind-support.ts"
import { op, read } from "./github-token-support.ts"

/**
 * hq#13939 (server): a pending connect with no page behind it. Leo, 2026-11-19: "The connect with GitHub or whatever,
 * the various ways that people will want to use it. Having all those paths be proper."
 */

const githubRows = async (session: string) => ((await read(session, "integration.list")).body.value.connections as Array<any>).filter((c) => c.provider === "github")

describe("GitHub pending connects", { timeout: 60_000 }, () => {
  it("a newer Connect ends the earlier pending one, whose late callback is refused as expired", async () => {
    const a = await signedInWithInstall("gh-pending-one-per-person", "cli")
    const first = await op(a.session, "integration.connect", { provider: "github", sharing: "team" })
    const second = await op(a.session, "integration.connect", { provider: "github", sharing: "team" })
    const ids = [first.body.value.connection.id, second.body.value.connection.id]
    expect((await githubRows(a.session)).map((c) => [c.id, c.status])).toEqual([[ids[0], "expired"], [ids[1], "pending"]])
    const stale = new URL(first.body.value.authorize_url).searchParams.get("state")!
    const late = await op(a.session, "integration.complete", { state: stale, code: "c", installation_id: "99", setup_action: "install" })
    expect(late.body.ok).toBe(false)
    expect(late.body.error.message).toContain("expired")
  })

  it("a pending connect past its lifetime reads as expired before the alarm commits it", () => {
    const pending = { id: "conn_1", status: "pending", created_at: 1_000 } as unknown as Connection
    expect(asSeen(pending, 1_000 + PENDING_CONNECTION_TTL_MS - 1).status).toBe("pending")
    expect(asSeen(pending, 1_000 + PENDING_CONNECTION_TTL_MS).status).toBe("expired")
    const active = { ...pending, status: "active" } as Connection
    expect(asSeen(active, 1_000 + PENDING_CONNECTION_TTL_MS * 2)).toBe(active)
  })
})
