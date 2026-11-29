// l10n-allow-file: test fixture text, not shipped UI.
// `agentPane.display.liveLineTokens` (conversation/liveLineTokens.ts): the running turn's live line
// says the tokens written so far after its time only when a look asks for them. Off, the default,
// keeps the line as cmux#42247 left it; One count is "21s · 47.4K tokens", the reference desktop
// app's live line (parity C2); Out and in draws the split. Leo, 2026-11-27: "and likewise i hope
// y'all looked at allll the featuresets and animations and whatnot of those apps to go..."
import { afterEach, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { Thinking } from "../src/agent-session/acpmux/conversation/Thinking";
import { WaitingOnContext } from "../src/agent-session/acpmux/conversation/waitingOn";
import { WorkingCountsContext, type WorkingCounts } from "../src/agent-session/acpmux/conversation/workingForModel";
import {
  configureLiveLineTokens,
  LIVE_LINE_TOKENS_KEY,
  LiveLineTokensContext,
  liveLineTokensOf,
  type LiveLineTokens,
} from "../src/agent-session/acpmux/conversation/liveLineTokens";

const START = Date.UTC(2026, 10, 29, 9, 0, 0);
const counts: WorkingCounts = {
  tokens: 47_400,
  split: { output: 47_400, input: 1_200, cacheRead: 2_600_000, cacheWrite: 98_800 },
};

afterEach(() => configureLiveLineTokens({}));

const drawn = (look: LiveLineTokens | undefined, props: Parameters<typeof Thinking>[0] = {}, value = counts) =>
  renderToStaticMarkup(
    <LiveLineTokensContext.Provider value={look}>
      <WorkingCountsContext.Provider value={value}>
        <Thinking since={START} now={() => START + 21_000} below turnTotal {...props} />
      </WorkingCountsContext.Provider>
    </LiveLineTokensContext.Provider>,
  )
    .replace(/<[^>]*aria-hidden="true"[^>]*><\/span>/g, "")
    .replace(/<[^>]+>/g, " ")
    .replace(/\s+/g, " ")
    .trim();

test("off by default: the line says its time and no tokens", () => {
  const text = drawn(undefined);
  expect(text).toContain("21s");
  expect(text).not.toContain("tokens");
  expect(text).not.toContain("47.4K");
});

test("One count: the turn's output after its time, nothing read folded in", () => {
  const text = drawn("total");
  expect(text).toContain("47.4K tokens");
  expect(text).not.toContain("2.6M");
  expect(text).not.toContain("out");
});

test("Out and in: output and the uncached input apart", () => {
  const text = drawn("split");
  expect(text).toContain("47.4K");
  expect(text).toContain("out");
  expect(text).toContain("in");
});

test("no count yet, or a wait: no tokens and no separator for them", () => {
  expect(drawn("total", {}, {})).not.toContain("tokens");
  const waitingText = renderToStaticMarkup(
    <LiveLineTokensContext.Provider value="total">
      <WaitingOnContext.Provider value="permission">
        <WorkingCountsContext.Provider value={counts}>
          <Thinking since={START} now={() => START + 21_000} below turnTotal />
        </WorkingCountsContext.Provider>
      </WaitingOnContext.Provider>
    </LiveLineTokensContext.Provider>,
  );
  expect(waitingText).not.toContain("47.4K");
});

test("the setting's value reaches the line through the display event", () => {
  expect(liveLineTokensOf("total")).toBe("total");
  expect(liveLineTokensOf("split")).toBe("split");
  expect(liveLineTokensOf("loud")).toBe("off");
  expect(liveLineTokensOf(undefined)).toBe("off");
  configureLiveLineTokens({ [LIVE_LINE_TOKENS_KEY]: "total" });
  expect(drawn(undefined)).toContain("47.4K tokens");
});
