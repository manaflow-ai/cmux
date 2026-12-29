import { describe, expect, test } from "bun:test";
import {
  SessionPager,
  resetSharedShapesCacheForTest,
  withSharedShapes,
} from "../src/agent-session/acpmux/sessionPages";

type Row = { sessionId: string; modes?: unknown; configOptions?: unknown };

describe("Wave 83 — sessionPages single-pass pageOf filtering & shared shape interning", () => {
  test("SessionPager filters invalid sessions and interns shared modes/configOptions in one pass", async () => {
    resetSharedShapesCacheForTest();
    const request = async (_method: string, _params: Record<string, unknown>) => ({
      sessions: [
        { sessionId: "", modes: { currentModeId: "a" } },
        {
          sessionId: "s-1",
          modes: { currentModeId: "code", availableModes: [{ id: "code", name: "Code" }] },
          configOptions: [{ id: "model", value: "claude" }],
        },
        null,
        {
          sessionId: "s-2",
          modes: { currentModeId: "code", availableModes: [{ id: "code", name: "Code" }] },
          configOptions: [{ id: "model", value: "claude" }],
        },
      ],
    });
    const pager = new SessionPager<Row>(request);
    const rows = await pager.whole();
    expect(rows.map((s) => s.sessionId)).toEqual(["s-1", "s-2"]);
    expect(rows[0]!.modes).toBe(rows[1]!.modes);
    expect(rows[0]!.configOptions).toBe(rows[1]!.configOptions);
    const single: Row = withSharedShapes({
      sessionId: "s-3",
      modes: { currentModeId: "code", availableModes: [{ id: "code", name: "Code" }] },
    });
    expect(single.modes).toBe(rows[0]!.modes);
  });
});
