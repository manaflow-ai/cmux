import { describe, expect, test } from "bun:test";
import { cmuxLinkInfoFrom } from "../../../chat/transcript/chips/cmuxLinkResolve";
import { cmuxLinkTarget } from "../../../chat/transcript/conversation/cmuxLinks";
import { agentMaskUrl } from "../../../chat/shared/agentBrandMask";

// Leo, 2026-11-29: "i wonder why these dont simply have the claude icon". A chat link's chip
// carries its harness so it draws the agent's mark, not the generic chat glyph.
const link = (harness: string) =>
  `https://cmux.com/deeplink/agent?harness=${harness}&session=01a22795-7119-774b-8316-c10dbc63171b&host=gcp-agent-lane-21&name=thinking-swap-fade`;

describe("chat link chip harness", () => {
  test("the link's harness= reaches the chip, resolved or listed", () => {
    for (const harness of ["claude", "codex"]) {
      const target = cmuxLinkTarget(link(harness));
      expect(target).toBeDefined();
      const info = cmuxLinkInfoFrom(target!, {}, { sessionId: "s1", name: "thinking-swap-fade" });
      expect(info?.kind).toBe("chat");
      expect(info?.harness).toBe(harness);
    }
  });
  test("acpmux's resolve answer names the harness when the link does not", () => {
    const target = cmuxLinkTarget("https://cmux.com/deeplink/agent?session=s1&host=h&name=n");
    const info = cmuxLinkInfoFrom(target!, {}, { sessionId: "s1", name: "n", harness: "codex" });
    expect(info?.harness).toBe("codex");
  });
  test("the draft chip has a mask for Claude and ChatGPT, none for an unknown harness", () => {
    expect(agentMaskUrl("claude")).toStartWith('url("data:image/svg+xml,');
    expect(agentMaskUrl("codex")).toStartWith('url("data:image/svg+xml,');
    expect(agentMaskUrl("no-such-harness")).toBeUndefined();
  });
});
