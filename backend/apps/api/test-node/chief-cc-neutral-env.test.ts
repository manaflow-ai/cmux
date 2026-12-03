import { describe, expect, it } from "vitest"
import type { Env } from "../src/env.ts"
import { ccApiUrl, ccConfigured, ccKey } from "../src/chief-brain-cc/vm.ts"

/** The turn machines' provider key and API base read the neutral names first, else the old ones. */
describe("chief-cc provider env names", () => {
  const base = { CHIEF_CC_ENABLED: "1", CHIEF_CC_TS_OAUTH: "{}", CHIEF_CC_SNAPSHOT: "snap", ENVIRONMENT: "staging" }
  it("takes the neutral key alone, the old key alone, and the neutral one when both are set", () => {
    expect(ccKey({ ...base, CHIEF_CC_VM_API_KEY: "n" } as unknown as Env)).toBe("n")
    expect(ccKey({ ...base, CHIEF_CC_FREESTYLE_API_KEY: "o" } as unknown as Env)).toBe("o")
    expect(ccKey({ ...base, CHIEF_CC_VM_API_KEY: "n", CHIEF_CC_FREESTYLE_API_KEY: "o" } as unknown as Env)).toBe("n")
    expect(ccApiUrl({ CHIEF_CC_FREESTYLE_API_URL: "https://o.test" } as unknown as Env)).toBe("https://o.test")
    expect(ccApiUrl({ CHIEF_CC_VM_API_URL: "https://n.test" } as unknown as Env)).toBe("https://n.test")
  })
  it("is configured with either key name and not without one", () => {
    expect(ccConfigured({ ...base, CHIEF_CC_VM_API_KEY: "n" } as unknown as Env)).toBe(true)
    expect(ccConfigured({ ...base, CHIEF_CC_FREESTYLE_API_KEY: "o" } as unknown as Env)).toBe(true)
    expect(ccConfigured(base as unknown as Env)).toBe(false)
  })
})
