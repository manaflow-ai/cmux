import { describe, expect, it } from "vitest"
import { CLOUD_UNBOUND } from "../src/platform-cloud.ts"
import { unreachableKind } from "../src/http.ts"

// Each owner.unreachable cmux-api answers is logged with the kind of the exception behind it (a token the prod
// log reader prints, never the message), so the call that threw is found from the log.
describe("unreachableKind", () => {
  it("names each exception a Durable Object call throws", () => {
    expect(unreachableKind(new Error(CLOUD_UNBOUND))).toBe("unbound")
    expect(unreachableKind(new Error("Durable Object reset because its code was updated."))).toBe("do_reset")
    expect(unreachableKind(new Error("Durable Object is overloaded. Too many requests queued."))).toBe("do_overloaded")
    expect(unreachableKind(new Error("Network connection lost."))).toBe("network_lost")
    expect(unreachableKind(new Error("Exceeded CPU time limit"))).toBe("limit_exceeded")
    expect(unreachableKind(new Error("The operation timed out"))).toBe("timeout")
    expect(unreachableKind(new TypeError("Cannot read properties of undefined"))).toBe("type_error")
    expect(unreachableKind(Object.assign(new Error("busy"), { overloaded: true }))).toBe("do_overloaded")
    expect(unreachableKind(Object.assign(new Error("internal error"), { retryable: true }))).toBe("do_retryable")
    expect(unreachableKind("something else")).toBe("error")
  })

  it("is always a token the log reader keeps", () => {
    for (const e of [new Error("x"), new TypeError("y"), new Error("Network connection lost."), null, undefined]) {
      expect(unreachableKind(e)).toMatch(/^[a-z][a-z0-9_.:-]{0,47}$/)
    }
  })
})
