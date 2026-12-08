// The tour's top card draws each beat's title and subtitle in the app language. The host sends them in English
// (TourBeat.title, .subtitle in ImmersiveOnboardingState.swift); a Japanese app showed that English until the page
// drew its own catalog's copy by beat number.
import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { installDom } from "../../settings/testDom";
import { createStrings } from "../../shared/i18n";
import table from "../generated/strings.json";
import { ImmersiveOnboardingRoot, type ImmersivePayload } from "./ImmersiveOnboarding";

const restore = installDom();
const mounted: Array<{ root: Root; el: HTMLElement }> = [];
afterEach(async () => {
  while (mounted.length > 0) {
    const item = mounted.pop()!;
    await act(async () => item.root.unmount());
    item.el.remove();
  }
  document.documentElement.classList.remove("cmux-immersive");
});
afterAll(restore);

const english = {
  1: [
    "Watch your agent work.",
    "Live thinking, tool calls, inline diffs, and streaming answers inside one focused workspace.",
  ],
  4: [
    "Get notified when an agent finishes.",
    "Background workspaces ping you when a task completes. Click checkout-api or press ⇧⌘U to view its finished reply.",
  ],
} as const;

async function mountTour(language: string, beat: 1 | 4) {
  const payload = {
    immersive: true,
    surface: "tourTop",
    stage: "Live Tour",
    stageIndex: 1,
    isExpandingFromSplash: false,
    beat,
    tourCounter: `${beat} / 4`,
    tourTitle: english[beat][0],
    tourSubtitle: english[beat][1],
    tourInteractiveComplete: false,
    tourAutoAdvance: false,
    isCurrentBeatGated: false,
    nudgeToken: 0,
    isMuted: false,
    showDevBar: false,
    safeInsets: { top: 0, bottom: 0, left: 0, right: 0 },
    showcaseRect: { x: 0, y: 0, width: 1000, height: 600 },
  } as unknown as ImmersivePayload;
  const client = {
    call: async () => ({}) as never,
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  const el = document.createElement("div");
  document.body.append(el);
  const root = createRoot(el);
  mounted.push({ root, el });
  const strings = createStrings(table, [language]);
  await act(async () => root.render(<ImmersiveOnboardingRoot client={client} initial={payload} strings={strings} />));
  return el;
}

const shown = (el: HTMLElement) => [
  el.querySelector(".imm-tour-title.imm-glass-in")?.textContent,
  el.querySelector(".imm-tour-sub.imm-glass-in")?.textContent,
];

test("a Japanese app draws the tour card's title and subtitle in Japanese", async () => {
  const el = await mountTour("ja", 1);
  expect(shown(el)).toEqual([
    "エージェントの作業を見てみましょう。",
    "思考の過程、ツール呼び出し、インラインの差分、ストリーミングされる回答を、ひとつのワークスペースでリアルタイムに確認できます。",
  ]);
});

test("every language translates every beat, and English reads the host's copy", async () => {
  const en = await mountTour("en", 4);
  expect(shown(en)).toEqual([...english[4]]);
  for (const language of ["zh-Hans", "ko", "de", "ar"]) {
    const el = await mountTour(language, 4);
    const [title, subtitle] = shown(el);
    expect(title).not.toBe(english[4][0]);
    expect(subtitle).toContain("⇧⌘U");
    expect(subtitle).toContain("checkout-api");
  }
});
