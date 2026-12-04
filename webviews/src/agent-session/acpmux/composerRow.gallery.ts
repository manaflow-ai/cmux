// l10n-allow-file: gallery fixtures (sample chats and model names), not shipped UI.
// The composer's controls row (Composer.tsx, ComposerPickers.tsx, composerLocation.css)
// at the widths a chat pane takes (hq#1957 item 15): the permission mode, then one model button
// ("Opus 5.5  Medium", Leo 2026-10-20) and the context ring; the box keeps +, the mic and Send or
// Stop. Labels stay whole while the row has room, and a narrow pane shortens the effort first, then
// the model's name, and drops the permission label. Fast mode is a checkbox row of the model
// button's menu, never a bolt in the row. These chats have started, so no location strip heads the
// card (locationRow.ts). test/composer-row-layout.test.ts measures it.
import { agentPaneEntry } from "../../gallery/format";
import { assistant, CATALOG, chat, summary, user } from "../../gallery/fixtures/acpmux";
import type { Play, PlayContext } from "../../gallery/play";
import type { AcpmuxSnapshot } from "./model";
import { MODEL_PICKER } from "./composerSelectors";
import { setComposerSettings } from "./composerSettings";

const finished = [
  user("Add retries with backoff to the fetch helper", 10),
  assistant("Done: GETs retry, POSTs only with a policy.", 9),
  summary(9, { status: "completed" }),
];

const effort = {
  id: "effort",
  name: "Reasoning",
  category: "thought_level",
  currentValue: "medium",
  options: [
    { value: "low", name: "Low" },
    { value: "medium", name: "Medium" },
    { value: "high", name: "High" },
    { value: "xhigh", name: "Extra High" },
  ],
};

const fastMode = {
  id: "fast-mode",
  name: "Fast mode",
  category: "model_config",
  currentValue: "on",
  options: [
    { value: "off", name: "Off" },
    { value: "on", name: "On" },
  ],
};

const modes = {
  currentModeId: "auto",
  availableModes: [
    { id: "ask", name: "Supervised", description: "Ask before changing files or running commands" },
    { id: "edit", name: "Auto-accept edits", description: "Apply file edits without asking" },
    { id: "auto", name: "Auto", description: "Choose the safest approval level for each action" },
    { id: "bypassPermissions", name: "Bypass permissions", description: "Run actions without approval" },
  ],
};

// The chat in Leo's report: Claude Opus 5.5, Medium, Auto (no context ring: the model's tooltip says the usage).
// Claude Code steers (acpmux `steering`), so a prompt typed mid-turn draws the ↵ control.
function row(fields: Parameters<typeof chat>[1] = {}, extra: Partial<NonNullable<AcpmuxSnapshot["summary"]>> = {}) {
  const snapshot = chat(finished, { title: "Composer row", ...fields });
  return {
    ...snapshot,
    summary: { ...snapshot.summary!, configOptions: [effort], modes, steering: true, ...extra },
  } satisfies AcpmuxSnapshot;
}

/// Fast mode as Claude Code offers it (off/on).
function speed(current: string) {
  return {
    id: "fast-mode",
    name: "Fast mode",
    category: "model_config",
    currentValue: current,
    options: [{ value: "off" }, { value: "on" }],
  };
}

/** Fast mode lives in the model button's menu (Leo 2026-10-20): the row draws no bolt, and the
 *  menu's Fast mode checkbox sends the pick through the real pane's native command boundary, then
 *  follows the confirmed option. The play leaves the menu open on the confirmed state. */
function toggleFast(current: "on" | "off"): Play {
  return async (ctx) => {
    type Message = { method?: string; params?: { configId?: string; value?: string } };
    const pane = ctx.document.defaultView as unknown as {
      webkit: { messageHandlers: { agentSession: { postMessage(message: Message): unknown } } };
      cmuxAcpmuxBridge: { receive(snapshot: AcpmuxSnapshot): void };
    };
    const handler = pane.webkit.messageHandlers.agentSession;
    const original = handler.postMessage;
    const picks: string[] = [];
    handler.postMessage = (message) => {
      if (message.method === "chat.effort" && message.params?.configId === "fast-mode" && message.params.value)
        picks.push(message.params.value);
      return original(message);
    };
    const button = { selector: MODEL_PICKER } as const;
    const fast = { selector: ".acpmux-quick-menu .acpmux-quick-fast" } as const;
    try {
      await ctx.waitFor(() => ctx.document.querySelector(button.selector));
      if (ctx.document.querySelector(".acpmux-fast")) throw new Error("the composer must draw no speed bolt");
      await ctx.click(button);
      await ctx.waitFor(() => ctx.document.querySelector(fast.selector));
      const checked = () => ctx.find(fast).getAttribute("aria-checked");
      if (checked() !== String(current === "on")) throw new Error("Fast mode's check must follow the session");
      const next = current === "on" ? "off" : "on";
      await ctx.click(fast);
      await ctx.waitFor(() => picks.length > 0);
      if (picks[0] !== next) throw new Error(`fast mode command: expected ${next}, received ${picks[0]}`);
      // As the app does, publish the session's confirmed option through the pane bridge.
      pane.cmuxAcpmuxBridge.receive(row({}, { configOptions: [effort, speed(next)] }));
      await ctx.waitFor(() => checked() === String(next === "on"));
    } finally {
      handler.postMessage = original;
    }
  };
}

const LONG_MODEL = "claude-opus-5-5-1m";
const longCatalog = CATALOG.map((entry) =>
  entry.id === "claude"
    ? {
        ...entry,
        models: [
          {
            id: LONG_MODEL,
            name: "Opus 5.5 with a one-million-token context window",
            efforts: ["low", "medium", "high", "max"],
          },
          ...entry.models,
        ],
      }
    : entry,
);

// The model as the catalog names it in Leo's capture ("Claude Opus 5.5"; its short name is
// "Opus 5.5"), and a permission mode with a long label: the row the footer steps measure.
const leoCatalog = CATALOG.map((entry) =>
  entry.id === "claude"
    ? {
        ...entry,
        models: entry.models.map((model) =>
          model.id === "claude-opus-5-5" ? { ...model, name: "Claude Opus 5.5" } : model,
        ),
      }
    : entry,
);

/** Bypass permissions, the longest mode label: the quiet row Leo recorded (2026-11-28: "we just
 *  have insanely wack looking loading states"), whose model chip drew "Opus 5.5 Medium" over
 *  "Opus Med" and flipped between them. */
const bypass = { ...modes, currentModeId: "bypassPermissions" };

const frames = (ctx: PlayContext, count: number) =>
  new Promise<void>((done) => {
    const view = ctx.document.defaultView!;
    const next = (left: number) => (left ? view.requestAnimationFrame(() => next(left - 1)) : done());
    next(count);
  });

/** The plain quiet row at `width` (CSS px, the pane's), checked: each unit draws one form, the
 *  status's screen-reader words take no room, and the step holds across frames (no flip). */
function quietRowAt(width?: number): Play {
  return async (ctx) => {
    setComposerSettings({ plainFooter: true });
    await ctx.waitFor(() =>
      ctx.document.querySelector('.acpmux-composer-foot[data-footer-look="plain"] .acpmux-model'),
    );
    if (width) await ctx.resize(width);
    await frames(ctx, 4);
    const foot = ctx.document.querySelector<HTMLElement>(".acpmux-composer-foot")!;
    const drawn = (selector: string) =>
      [...foot.querySelectorAll<HTMLElement>(selector)].filter((el) => {
        const style = getComputedStyle(el);
        return style.display !== "none" && style.visibility !== "hidden" && style.position !== "absolute";
      }).length;
    const step = foot.dataset.fitExtra ?? "0";
    if (drawn(".acpmux-model .acpmux-model-name:not([data-short]), .acpmux-model .acpmux-model-short") > 1)
      throw new Error("the model chip draws two names at once");
    if (drawn('.acpmux-model [data-fit-part="effort"]') > 1)
      throw new Error("the model chip draws two efforts at once");
    for (const words of foot.querySelectorAll<HTMLElement>(".ui-sr-only"))
      if (getComputedStyle(words).position !== "absolute") throw new Error("screen-reader words draw in the quiet row");
    await frames(ctx, 8);
    if ((foot.dataset.fitExtra ?? "0") !== step) throw new Error(`the quiet row flipped from step ${step}`);
  };
}

export default agentPaneEntry({
  id: "agent-pane.composer-row",
  title: "Composer controls row",
  area: "Agent pane",
  height: 300,
  widths: { narrow: 420, normal: 720, wide: 1100 },
  anchors: [{ selector: ".acpmux-composer-bar" }, { selector: ".acpmux-composer-box" }],
  covers: [
    "agent-session/acpmux/composerLocation.css",
    "agent-session/acpmux/Composer.tsx#Composer",
    "agent-session/acpmux/ComposerPickers.tsx#ComposerPickers",
    "agent-session/acpmux/QuickModelMenu.tsx#QuickModelMenu",
  ],
  variants: {
    "wrap-one-line": {
      composerLook: "claude",
      note: "A short prompt keeps the leading and trailing controls on its first line.",
      ready: { draft: "Check composer wrapping" },
      snapshot: row(),
    },
    "wrap-two-lines": {
      composerLook: "claude",
      note: "A soft wrap keeps the first line at its fixed top inset and the controls in place.",
      ready: {
        draft:
          "Check composer wrapping and keep the first line, caret and controls in place as the prompt grows downward.",
      },
      snapshot: row(),
    },
    "claude-auto": {
      composerLook: "claude",
      note: "Auto on the left; one model button, Opus 5.5  Medium, then the context ring on the right; mic and Send in the box.",
      snapshot: row(),
    },
    // Leo, 2026-12-04: "for these pickers i think we can get rid of them on the bottom and only have it in session
    // info", then "machine and local". With AutoCloud's lab on and the place's modes offered, the row still draws no
    // machine chip and no Local chip: Session Info's machine row picks both (agent-pane.hybrid-session-info-cloud).
    "no-machine-or-place": {
      composerLook: "claude",
      note: "AutoCloud's lab on and Local/AutoCloud offered: no machine chip and no Local chip in the row; Session Info's machine row picks where the chat runs.",
      display: { "labs.autoCloud": true },
      snapshot: row(),
      play: async (ctx) => {
        const { setHeaderState } = await import("./header/headerState");
        setHeaderState({ place: { mode: "local", at: "local", modes: ["local", "auto"] } });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-composer-foot .acpmux-model"));
        await frames(ctx, 4);
      },
    },
    "router-opus-on-codex": {
      composerLook: "claude",
      note: "Codex running Opus 5.5 through a router (Lawrence 2026-11-10): the chip's logo is the model's own provider, Claude's, beside Opus 5.5  Medium, never the harness's OpenAI mark (chipFace.ts).",
      snapshot: {
        ...row({ harness: "codex", model: "claude-opus-5-5" }, { harness: "codex", family: "codex" }),
        catalog: CATALOG.map((entry) =>
          entry.id === "codex"
            ? {
                ...entry,
                models: [
                  ...entry.models,
                  { id: "claude-opus-5-5", name: "Opus 5.5", efforts: ["low", "medium", "high", "xhigh"] },
                ],
              }
            : entry,
        ),
      },
    },
    "grid-running": {
      composerLook: "claude",
      note: "Grid measurement: running with the steer / queue placeholder and no draft.",
      snapshot: row({ isWorking: true }),
    },
    "grid-draft": {
      composerLook: "claude",
      note: "Grid measurement: a single plain text line and Send.",
      ready: { draft: "Check the grid lines" },
      snapshot: row(),
    },
    "grid-draft-lines": {
      composerLook: "claude",
      note: "A two-line draft keeps its text column on the composer's 44px grid line while the controls stay on the last line.",
      snapshot: row(),
      ready: { draft: "First line of the draft\nSecond line of the draft" },
    },
    "long-model": {
      composerLook: "claude",
      note: "A long model name: it shows whole while the row has room and is the last label to shorten.",
      snapshot: { ...row({ model: LONG_MODEL }), catalog: longCatalog },
    },
    "leo-report": {
      composerLook: "claude",
      note: "Claude Opus 5.5 with Fast mode on, Medium and Auto: a narrower pane swaps whole units (effort's short name, the model's family, the mode's label, the model's mark alone), never an ellipsis; the effort stays inside the one model button and no bolt shows.",
      snapshot: {
        ...row({}, { configOptions: [effort, fastMode], modes }),
        catalog: leoCatalog,
      },
    },
    granted: {
      composerLook: "claude",
      note: "A chat-wide allowance: the row still shows one lock, the mode's; the granted status gets no slot in it.",
      snapshot: {
        ...row(),
        permissionGroups: {
          supported: true,
          ready: true,
          busy: false,
          loading: false,
          chatAllowance: true,
          groups: [],
        },
      },
    },
    "fast-off": {
      composerLook: "claude",
      note: "A model with fast mode, off: no bolt in the row; the model button's menu ends on an unchecked Fast mode row, and a click turns it on.",
      snapshot: row({}, { configOptions: [effort, speed("off")] }),
      play: toggleFast("off"),
    },
    "fast-on": {
      composerLook: "claude",
      note: "Fast on: the button still reads Opus 5.5  Medium, with no Fast word; the menu's Fast mode row is checked, and a click turns it off.",
      snapshot: row({}, { configOptions: [effort, speed("on")] }),
      play: toggleFast("on"),
    },
    "quiet-row-bypass": {
      composerLook: "claude",
      note: "The plain row under the box with Bypass permissions: Opus 5.5  Medium whole while it fits, one form per unit, the status's live words unseen.",
      snapshot: row({}, { modes: bypass }),
      play: quietRowAt(),
    },
    "quiet-row-bypass-leo-width": {
      composerLook: "claude",
      note: "Leo's recording (2026-11-28), a pane about 430 px wide: the chip takes one step and holds it; never Opus 5.5 Medium drawn over Opus Med.",
      snapshot: row({}, { modes: bypass }),
      play: quietRowAt(430),
    },
    "quiet-row-bypass-narrow": {
      composerLook: "claude",
      note: "Narrower, about 380 px: the effort's short name and the model's family, still one form each, still steady.",
      snapshot: row({}, { modes: bypass }),
      play: quietRowAt(380),
    },
    queued: {
      composerLook: "claude",
      note: "A running turn with prompts queued above the field: Stop takes Send's circle, the row keeps its clusters.",
      snapshot: {
        ...row({ isWorking: true }),
        queue: [
          { id: "q1", prompt: "Then add a test for the 429 path" },
          { id: "q2", prompt: "And update the README" },
        ],
      },
    },
  },
});
