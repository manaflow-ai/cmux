// l10n-allow-file: gallery fixtures exercise picker states and labels, not shipped copy.
import { useEffect, useMemo, useState, useLayoutEffect } from "react";
import { componentEntry } from "../../gallery/format";
import type { Play } from "../../gallery/play";
import type { AcpmuxSnapshot } from "./model";
import { ComposerPickers } from "./ComposerPickers";
import { buildPickerCatalog } from "./modelCatalogData";
import { BUNDLED_MODEL_CATALOG } from "./bundledModelCatalog";
import { ChatAccountsContext, readChatAccounts, type ChatAccounts } from "./chatAccounts";
import { HarnessUpdatesContext } from "./harnessUpdateList";
import { rememberFullAccess, rememberStartMode } from "./startMode";
import { OnNewTab } from "./newTabComposer";
import { newTabStart } from "./newtab/chipDefaults";
import { MODEL_PICKER_STYLE_KEY, setChatDisplay } from "./chatDisplay";
import { cloudInference } from "./cloudV2Inference";
import { CLOUD_V2_HARNESS } from "./cloudV2";

/// The chat's accounts: its CLI login alone, as Leo's chat had (the Account row names it).
const galleryAccounts: ChatAccounts = {
  list: async () => ({ accounts: [] }),
  set: async () => undefined,
};

/** `claude`: Leo's started claude-sr2 chat (2026-10-21), whose model menu listed nine models. */
/** `managed`: acpmux answered `"fullAccess": "managed"` (MDM keeps full access off, #23322). */
/** `unlisted`: acpmux has not answered with its harnesses yet; the bundled catalog is the menu. */
type Props = {
  claude?: boolean;
  accounts?: boolean;
  managed?: boolean;
  unlisted?: boolean;
  codexRelease?: "available" | "updating" | "installed";
  /// A new chat before its first send, whose acpmux on this Mac answers `start` for its start mode;
  /// `cloud`: Cloud is picked as where it runs, so its first send starts it on a Cloud machine.
  newChat?: {
    start: { modeId: string; name: string };
    cloud?: boolean;
    /// After the first Cloud send, before the machine's agent reports modes (App.tsx `cloudChat`): `card`, the
    /// start's card on this Mac's page; `machine`, the page moved to the machine, no session yet; `session`, the
    /// chat's session there before its modes. `sent`: the mode the start carried.
    cloudStarted?: "card" | "machine" | "session";
    sent?: string;
  };
  /// A New Tab opened after a chat on this Mac picked Haiku: acpmux saved Haiku as its start
  /// (`start`, source saved) and names New Tab's own start apart (`start.newTab`, Opus 5.5).
  newTabAfterChatPick?: boolean;
  /// A new chat whose saved effort, Max, the model it starts on (Haiku 5.5) does not offer: acpmux
  /// starts it on High and reports `start.effortUnfit`. `picked`: the person then picked High for
  /// it; `cloud`: Cloud is picked, whose chip names Cloud's own level.
  effortUnfit?: "here" | "picked" | "cloud";
  /// Settings > Model Picker Style set to Menu (#58140): the model button opens the compact menu.
  /// The default, List, opens the one shared columns picker every composer opens (#55848).
  menu?: boolean;
  /// A new Cloud chat of a person whose plan includes Particle's models (cloudV2Inference.ts): the picker lists
  /// them under Particle's own entry, first in the rail, and the chat starts on Particle-1.
  cloudIncluded?: boolean | "shared";
};

const directAccounts: ChatAccounts = {
  list: async () =>
    readChatAccounts({
      routes: [
        { id: "personal", name: "Personal", kind: "direct-subscription", serves: true },
        { id: "work", name: "Work API", kind: "direct-api-key", serves: true },
        { id: "codex", name: "Codex account", kind: "direct-subscription", serves: false },
        ...["subrouter", "cliproxyapi", "custom-anthropic", "custom-openai", "local-coderouter", "cmux-router"].map(
          (kind) => ({ id: kind, name: kind, kind, serves: true }),
        ),
      ],
      active: { routeId: "personal", scope: "chat" },
      family: "claude",
    }),
  set: async () => undefined,
};

/// Claude Code's model list as Leo's chat reported it: its aliases named as the releases they run,
/// its 1M and plan modes, and Fable 5.1 pinned. The chat runs the pinned release claude-opus-5-5
/// on claude-sr2, a Claude Code profile the model catalog does not map; Claude Code's `opus` is the
/// same model, so the menu lists it once.
const claudeCodeModels = [
  { id: "default", name: "Default (recommended)" },
  { id: "opus", name: "Opus 5.5" },
  { id: "claude-fable-5-1[1m]", name: "Fable 5.1 · 1M context" },
  { id: "sonnet", name: "Sonnet 5.5" },
  { id: "haiku", name: "Haiku 5.5" },
  { id: "opus[1m]", name: "Opus · 1M context" },
  { id: "opusplan", name: "Opus plan · Sonnet execute" },
  { id: "sonnet[1m]", name: "Sonnet · 1M context" },
  { id: "claude-fable-5-1", name: "Fable 5.1" },
];

const claudeSnapshot: AcpmuxSnapshot = {
  type: "snapshot",
  protocolVersion: 1,
  rows: [],
  sessions: [],
  connection: "gallery",
  isWorking: false,
  queue: [],
  canLoadOlder: false,
  catalog: [{ id: "claude-sr2", name: "Claude Code", family: "claude-sr2", models: claudeCodeModels }],
  summary: {
    sessionId: "gallery-claude",
    harness: "claude-sr2",
    family: "claude-sr2",
    model: "claude-opus-5-5",
    turnCount: 12,
    usage: { used: 300_000, size: 1_000_000 },
    modes: {
      availableModes: [
        { id: "default", name: "Default" },
        { id: "acceptEdits", name: "Accept edits" },
        { id: "bypassPermissions", name: "Bypass permissions" },
      ],
      currentModeId: "default",
    },
    configOptions: [
      {
        id: "model",
        name: "Model",
        category: "model",
        currentValue: "claude-opus-5-5",
        options: claudeCodeModels.map((model) => ({ value: model.id, name: model.name })),
      },
      {
        id: "effort",
        name: "Effort",
        category: "thought_level",
        currentValue: "medium",
        options: ["low", "medium", "high", "xhigh", "max"].map((value) => ({ value, name: value })),
      },
      {
        id: "fast-mode",
        name: "Fast mode",
        currentValue: "off",
        options: [
          { value: "off", name: "Off" },
          { value: "on", name: "On" },
        ],
      },
    ],
  },
};

const codexSnapshot: AcpmuxSnapshot = {
  type: "snapshot",
  protocolVersion: 1,
  rows: [],
  sessions: [],
  connection: "gallery",
  isWorking: false,
  queue: [],
  canLoadOlder: false,
  catalog: [
    {
      id: "codex",
      name: "Codex",
      models: [
        {
          id: "gpt-6.1-sol",
          name: "GPT-6.1 Sol",
          efforts: ["low", "medium", "high"],
          defaultEffort: "medium",
          fast: true,
          inlineFast: true,
          contextWindow: 200_000,
        },
        { id: "gpt-6-astra", name: "GPT-6 Astra", efforts: ["low", "high"] },
      ],
    },
    {
      id: "claude",
      name: "Claude Code",
      models: [{ id: "claude-sonnet-5-5", name: "Sonnet 5.5", efforts: ["medium", "high"] }],
    },
  ],
  summary: {
    sessionId: "gallery-composer",
    harness: "codex",
    model: "gpt-6.1-sol",
    turnCount: 1,
    usage: { used: 48_000, size: 200_000 },
    modes: {
      availableModes: [
        { id: "default", name: "Default", description: "Ask before sensitive actions." },
        { id: "full-access", name: "Full access", description: "Run actions without asking." },
        { id: "plan", name: "Plan", description: "Read and propose without editing." },
      ],
      currentModeId: "default",
    },
    configOptions: [
      {
        id: "effort",
        name: "Effort",
        category: "thought_level",
        currentValue: "medium",
        options: [
          { value: "low", name: "Low" },
          { value: "medium", name: "Medium" },
          { value: "high", name: "High" },
        ],
      },
      {
        id: "fast-mode",
        name: "Fast mode",
        currentValue: "off",
        options: [
          { value: "off", name: "Off" },
          { value: "on", name: "On" },
        ],
      },
      // Codex still reports this option for its /plan command and mode paths; the footer leaves it
      // out of the generic Options chip.
      {
        id: "collaboration_mode",
        name: "Collaboration mode",
        category: "collaboration_mode",
        currentValue: "default",
        options: [
          { value: "default", name: "Default" },
          { value: "plan", name: "Plan", description: "Write a plan before editing." },
        ],
      },
    ],
  },
};

function GalleryComposerPickers(props: Props) {
  // As the Settings pick would set it, before the play's first click; cleared when the variant goes.
  useLayoutEffect(() => {
    setChatDisplay(props.menu ? { [MODEL_PICKER_STYLE_KEY]: "menu" } : {});
    return () => setChatDisplay({});
  }, [props.menu]);
  if (props.newTabAfterChatPick) return <GalleryNewTabAfterChatPick />;
  if (props.cloudIncluded) return <GalleryCloudIncluded shared={props.cloudIncluded === "shared"} />;
  if (props.effortUnfit) return <GalleryEffortUnfit place={props.effortUnfit} />;
  return props.newChat ? <GalleryNewChatPickers {...props.newChat} /> : <GalleryStartedPickers {...props} />;
}

/// What the backend says the plan includes (cloud-ts `GET /v1/model-route/inference`): Particle's four models, each
/// run by the machine's Claude Code agent, Kimi only in shared-data mode here.
const includedStatus = {
  state: "included",
  tier: "zdr",
  default: { agent: "claude", model: "particle-ai/particle-1", tier: "zdr", consent_needed: false },
  offer: (
    [
      ["particle-ai/particle-1", "Particle-1", "zdr"],
      ["deepseek-ai/deepseek-v41-flash-1017", "DeepSeek V4.1 Flash", "zdr"],
      ["moonshotai/kimi-k3.1-pro", "Kimi K3.1 Pro", "retained"],
      ["particle-ai/glm-5.3-flash", "GLM 5.3 Flash (Particle)", "zdr"],
    ] as const
  ).map(([model, name, tier], rank) => ({
    id: `included:${model}`,
    agent: "claude",
    model,
    name,
    provider: "Particle",
    tier,
    rank,
    ...(rank === 0 ? { preselect: "no_login" } : {}),
  })),
  retention: null,
};

/// A new Cloud chat (Cloud v2) of a person on a plan with included models: Particle is the rail's first entry,
/// with its own mark, and the chip names Particle-1 under it. Claude Code and Codex list their own models only.
function GalleryCloudIncluded({ shared = false }: { shared?: boolean }) {
  const [heard, setHeard] = useState(false);
  useEffect(() => {
    // `shared`: the person is in shared-data mode, which serves all four models with three times the usage.
    const retention = {
      available: true,
      providers: ["Particle"],
      models: includedStatus.offer.map((offer) => ({ id: offer.model, name: offer.name })),
      consented_at: 1,
      team_required: false,
      team_enabled: false,
      can_manage_team: false,
      active: true,
      quota: [],
      retained_multiplier: 3,
    };
    cloudInference.hear({
      "cmux.cloud": { inference: shared ? { ...includedStatus, tier: "retained", retention } : includedStatus },
    });
    setHeard(true);
  }, []);
  const snapshot: AcpmuxSnapshot = {
    ...codexSnapshot,
    origin: "local",
    catalog: [
      ...codexSnapshot.catalog,
      { id: CLOUD_V2_HARNESS, name: "Cloud V2", models: [{ id: "claude/default", name: "Claude Code default" }] },
    ],
    summary: { sessionId: "", harness: "claude", model: "particle-ai/particle-1", turnCount: 0, cwd: NEW_CHAT_FOLDER },
    startsOnCloud: true,
  };
  return (
    <ChatAccountsContext.Provider value={galleryAccounts}>
      <div className="acpmux-composer-gallery-shell">
        <div className="acpmux-composer-gallery-copy">
          <strong>New Cloud chat, models included with the plan</strong>
          <span>Particle is its own entry, first under the star; Claude Code runs its models on the machine.</span>
        </div>
        {heard && (
          <ComposerPickers
            snapshot={snapshot}
            harnessesListed
            onModel={() => undefined}
            onMode={() => undefined}
            onEffort={() => undefined}
            showPlan
            holdsStartMode
          />
        )}
      </div>
    </ChatAccountsContext.Provider>
  );
}

/// acpmux's harness listing when the saved effort, Max, is one Haiku does not offer (start_defaults.rs):
/// the chat starts on Haiku's High, and `effortUnfit` names the person's Max so the chip keeps it.
const effortUnfitCatalog: AcpmuxSnapshot["catalog"] = [
  {
    id: "claude-sr2",
    name: "Claude Code",
    family: "claude-sr2",
    models: claudeCodeModels,
    start: {
      model: "haiku",
      modelSource: "saved",
      effort: "high",
      effortSource: "catalog",
      effortUnfit: { effort: "max", model: "haiku" },
    },
  },
];

/// Leo 2026-11-28: "Never silently change the model when reasoning effort is unsupported; show the
/// incompatibility and keep the human's choice."
function GalleryEffortUnfit({ place }: { place: "here" | "picked" | "cloud" }) {
  const snapshot: AcpmuxSnapshot = {
    ...claudeSnapshot,
    origin: "local",
    catalog: effortUnfitCatalog,
    summary: { sessionId: "", harness: "claude-sr2", turnCount: 0, cwd: NEW_CHAT_FOLDER, model: "haiku" },
    ...(place === "cloud" ? { startsOnCloud: true as const } : {}),
  };
  const copy = {
    here: ["Saved Max, Haiku starts", "The chip keeps naming Max, marked; its title says the chat starts on High."],
    picked: ["Then High picked", "The person's new pick is theirs: no mark."],
    cloud: ["Cloud picked", "Cloud's chip names Cloud's own level, never this Mac's saved one."],
  }[place];
  return (
    <ChatAccountsContext.Provider value={galleryAccounts}>
      <div className="acpmux-composer-gallery-shell">
        <div className="acpmux-composer-gallery-copy">
          <strong>{copy[0]}</strong>
          <span>{copy[1]}</span>
        </div>
        <ComposerPickers
          snapshot={snapshot}
          harnessesListed
          onModel={() => undefined}
          onMode={() => undefined}
          onEffort={() => undefined}
          showPlan
          {...(place === "picked" ? { startLevel: { harness: "claude-sr2", value: "high" } } : {})}
        />
      </div>
    </ChatAccountsContext.Provider>
  );
}

/// acpmux's harness listing after a chat picked Haiku (start_defaults.rs): the pick is the next
/// chat's saved start, and New Tab's own start (`newTab`) is the chain below that pick, Opus 5.5.
const afterChatPickCatalog: AcpmuxSnapshot["catalog"] = [
  {
    id: "claude-sr2",
    name: "Claude Code",
    family: "claude-sr2",
    models: claudeCodeModels,
    start: { model: "haiku", modelSource: "saved", newTab: { model: "opus", modelSource: "catalog" } },
  },
];

/// The chat that picked Haiku, and a New Tab opened after it, as NewTabPage.tsx draws its chips
/// (newTabStart under OnNewTab). Leo 2026-11-27: "it should purely just be new tab".
function GalleryNewTabAfterChatPick() {
  const chat: AcpmuxSnapshot = {
    ...claudeSnapshot,
    catalog: afterChatPickCatalog,
    summary: { ...claudeSnapshot.summary!, model: "haiku" },
  };
  const blank: AcpmuxSnapshot = { ...claudeSnapshot, catalog: afterChatPickCatalog, summary: undefined };
  const { snapshot: newTab } = newTabStart(
    blank,
    blank.catalog,
    undefined,
    undefined,
    { harness: "", model: "" },
    true,
  );
  const rail = (snapshot: AcpmuxSnapshot) => (
    <ComposerPickers
      snapshot={snapshot}
      harnessesListed
      onModel={() => undefined}
      onMode={() => undefined}
      onEffort={() => undefined}
      showPlan
    />
  );
  return (
    <ChatAccountsContext.Provider value={galleryAccounts}>
      <div className="acpmux-composer-gallery-shell">
        <div className="acpmux-composer-gallery-copy">
          <strong>Chat, after picking Haiku</strong>
          <span>The chat runs the model it picked.</span>
        </div>
        {rail(chat)}
        <div className="acpmux-composer-gallery-copy">
          <strong>New Tab, opened after</strong>
          <span>New Tab names its own default, not the chat&apos;s pick.</span>
        </div>
        <OnNewTab.Provider value>{rail(newTab)}</OnNewTab.Provider>
      </div>
    </ChatAccountsContext.Provider>
  );
}

/// The access chip names `mode` (not the bare word Mode).
async function expectModeChip(ctx: Parameters<Play>[0], mode: string) {
  const text = () => ctx.document.querySelector(".acpmux-mode .acpmux-mode-text")?.textContent?.trim();
  await ctx.waitFor(() => text() === mode);
}

/// Opens a Cloud start's Mode menu: Claude Code's Cloud modes, Auto checked.
const openCloudMode: Play = async (ctx) => {
  await expectModeChip(ctx, "Auto");
  await ctx.click({ role: "button", name: "Mode" });
  await ctx.waitFor(() => ctx.document.querySelector('[role="menuitemradio"][aria-checked="true"]') !== null);
  const label = (item: Element | null) => item?.querySelector(".acpmux-menu-label")?.textContent?.trim();
  const checked = label(ctx.document.querySelector('[role="menuitemradio"][aria-checked="true"]'));
  if (checked !== "Auto") throw new Error(`the Cloud Mode menu checks ${checked}, not Auto`);
  const labels = [...ctx.document.querySelectorAll('[role="menuitemradio"]')].map(label);
  const expected = ["Auto", "Bypass permissions", "Manual"];
  if (labels.length !== expected.length || expected.some((name) => !labels.includes(name)))
    throw new Error(`the Cloud Mode menu lists ${labels.join(" | ")}, not ${expected.join(" | ")}`);
};

const NEW_CHAT_FOLDER = "/Users/gallery/cloud-proof";

/// A new chat's rail before its first send: the access chip names the mode this Mac's acpmux would
/// start it in, or, with Cloud picked, the mode the Cloud machine starts it in at the same level.
function GalleryNewChatPickers({ start, cloud, cloudStarted, sent }: NonNullable<Props["newChat"]>) {
  const [answered, setAnswered] = useState(false);
  useEffect(() => {
    rememberStartMode("claude-sr2", NEW_CHAT_FOLDER, start);
    setAnswered(true);
  }, [start]);
  const snapshot: AcpmuxSnapshot = {
    ...claudeSnapshot,
    origin: "local",
    summary: { sessionId: "", harness: "claude-sr2", turnCount: 0, cwd: NEW_CHAT_FOLDER },
    ...(cloud ? { startsOnCloud: true as const } : {}),
    ...(cloudStarted
      ? {
          cloudChat: true as const,
          ...(cloudStarted !== "card" ? { origin: "remote" as const } : {}),
          ...(cloudStarted !== "session" && sent ? { cloudStartMode: sent } : {}),
          ...(cloudStarted === "session"
            ? {
                sessionId: "cloud-gallery",
                summary: { sessionId: "cloud-gallery", harness: "claude-sr2", turnCount: 1, cwd: NEW_CHAT_FOLDER },
              }
            : {}),
        }
      : {}),
  };
  const title = cloudStarted
    ? `Cloud start sent (${cloudStarted === "card" ? "its card, this Mac's page" : cloudStarted === "machine" ? "page on the machine, no session" : "session, modes not reported"})`
    : cloud
      ? "New chat, Cloud picked"
      : "New chat on this Mac";
  const pickers = (
    <ComposerPickers
      snapshot={snapshot}
      harnessesListed
      onModel={() => undefined}
      onMode={() => undefined}
      onEffort={() => undefined}
      showPlan
      holdsStartMode={cloud === true}
    />
  );
  return (
    <ChatAccountsContext.Provider value={galleryAccounts}>
      <div className="acpmux-composer-gallery-shell">
        <div className="acpmux-composer-gallery-copy">
          <strong>{title}</strong>
          <span>
            {cloudStarted
              ? "The chip names the mode the Cloud start carried until the agent reports its own."
              : cloud
                ? "The Cloud machine starts it at your start level."
                : "acpmux on this Mac names the start mode."}
          </span>
        </div>
        {answered &&
          (cloudStarted ? (
            // The started chat's rail sits in the chat's composer bar, which draws the Mode chip's label.
            <div className="acpmux-composer-bar">{pickers}</div>
          ) : (
            pickers
          ))}
      </div>
    </ChatAccountsContext.Provider>
  );
}

function GalleryStartedPickers({ claude, accounts, managed, unlisted, codexRelease }: Props) {
  // As an acpmux answer would set it; cleared again when the variant goes.
  useEffect(() => {
    rememberFullAccess(managed ? "managed" : undefined);
    return () => rememberFullAccess(undefined);
  }, [managed]);
  const [release, setRelease] = useState(codexRelease);
  const initialSnapshot = claude ? claudeSnapshot : codexSnapshot;
  const [model, setModel] = useState(initialSnapshot.summary!.model!);
  const [mode, setMode] = useState(initialSnapshot.summary!.modes!.currentModeId!);
  const [effort, setEffort] = useState("medium");
  const [fast, setFast] = useState("off");
  const snapshot = useMemo<AcpmuxSnapshot>(
    () => ({
      ...initialSnapshot,
      ...(release
        ? {
            catalog: initialSnapshot.catalog.map((h) =>
              h.id !== "codex"
                ? h
                : {
                    ...h,
                    topModels: ["gpt-6.2-astra", ...h.models.map((m) => m.id)],
                    models: [
                      {
                        id: "gpt-6.2-astra",
                        name: "GPT-6.2 Astra",
                        ...(release === "installed"
                          ? {}
                          : {
                              codexUpdateVersion: "0.171.0",
                              unavailable:
                                "Included in Codex 0.171.0. Update Codex to check availability for this account.",
                            }),
                      },
                      ...h.models,
                    ],
                  },
            ),
          }
        : {}),
      summary: {
        ...initialSnapshot.summary!,
        model,
        modes: { ...initialSnapshot.summary!.modes!, currentModeId: mode },
        configOptions: initialSnapshot.summary!.configOptions!.map((option) => ({
          ...option,
          currentValue: option.id === "effort" ? effort : option.id === "fast-mode" ? fast : option.currentValue,
        })),
      },
    }),
    [initialSnapshot, effort, fast, mode, model, release],
  );
  // The model catalog's join, as the agent pane builds it, so Claude Code's aliases fold.
  const pickerCatalog = useMemo(
    () =>
      claude || unlisted || release
        ? buildPickerCatalog({
            catalog: BUNDLED_MODEL_CATALOG,
            acpmux: unlisted ? [] : snapshot.catalog,
            provisional: unlisted,
            session: {
              harness: snapshot.summary?.harness,
              model: snapshot.summary?.model,
              configOptions: snapshot.summary?.configOptions,
            },
          })
        : undefined,
    [claude, snapshot, unlisted, release],
  );
  const pickers = (
    <ComposerPickers
      snapshot={unlisted ? { ...snapshot, catalog: [], summary: undefined } : snapshot}
      harnessesListed={!unlisted}
      {...(pickerCatalog ? { pickerCatalog } : {})}
      onModel={setModel}
      onMode={setMode}
      onEffort={(id, value) => (id === "fast-mode" ? setFast(value) : setEffort(value))}
      showPlan
    />
  );
  return (
    <ChatAccountsContext.Provider value={accounts ? directAccounts : galleryAccounts}>
      <div className="acpmux-composer-gallery-shell">
        <div className="acpmux-composer-gallery-copy">
          <strong>Composer controls</strong>
          <span>One model button (model and effort), permission, and Plan controls share one quiet footer rail.</span>
        </div>
        <HarnessUpdatesContext.Provider
          value={
            release && release !== "installed"
              ? {
                  rows: [
                    {
                      harness: "codex",
                      agent: "Codex",
                      version: "0.164.0",
                      latest: "0.171.0",
                      phase: release === "updating" ? "updating" : undefined,
                      update: () => setRelease("installed"),
                    },
                  ],
                  updateAll: () => setRelease("installed"),
                }
              : undefined
          }
        >
          {pickers}
        </HarnessUpdatesContext.Provider>
      </div>
    </ChatAccountsContext.Provider>
  );
}

// The model button opens its one menu (Leo 2026-10-20): numbered models, then Effort, More models
// and Fast mode. The full picker (the search) is its More models row; Fast is always a toggle row.
// That compact menu is Model Picker Style Menu's (#58140), so its scenes set `menu`.
const MODEL = { role: "button", name: "Model" } as const;
const quickRows = '.acpmux-quick-menu [role="menuitemradio"]';

const openModel: Play = async (ctx) => {
  await ctx.click(MODEL);
  await ctx.waitFor(() => ctx.document.querySelector(quickRows) !== null);
  if (ctx.document.querySelector(".acpmux-fast")) throw new Error("the composer must draw no Fast bolt");
  if (!ctx.document.querySelector(".acpmux-quick-menu .acpmux-quick-fast"))
    throw new Error("the compact model menu has no Fast mode toggle");
  const headers = [...ctx.document.querySelectorAll<HTMLElement>(".acpmux-quick-menu .ui-menu-group-label")];
  if (headers.some((node) => node.textContent?.trim()))
    throw new Error("the compact model menu should not show a static session header");
};

const openAccounts: Play = async (ctx) => {
  await ctx.click(MODEL);
  await ctx.waitFor(() => ctx.document.querySelector(quickRows) !== null);
  await ctx.focus({ role: "menuitem", name: /^Account/ });
  await ctx.press("Enter");
  await ctx.waitFor(() =>
    [...ctx.document.querySelectorAll(".acpmux-quick-menu")].some(
      (menu) => menu.textContent?.includes("Personal") && !menu.querySelector(".acpmux-quick-sub"),
    ),
  );
};

const modelFocus: Play = async (ctx) => {
  const trigger = ctx.find(MODEL);
  await ctx.click(MODEL);
  await ctx.waitFor(() => {
    const menu = ctx.document.querySelector(".acpmux-quick-menu");
    return menu !== null && menu.contains(ctx.document.activeElement);
  });
  await ctx.press("ArrowDown");
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-quick-menu [data-highlighted]") !== null);
  await ctx.press("Escape");
  await ctx.waitFor(() => !ctx.document.querySelector('[role="menu"]') && ctx.document.activeElement === trigger);
};

const modelPressDragRelease: Play = async (ctx) => {
  await ctx.pointer.down(MODEL);
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-quick-menu") !== null);
  await ctx.waitFor(() => {
    const popup = ctx.document.querySelector<HTMLElement>(".acpmux-quick-menu");
    if (!popup) return false;
    const rect = popup.getBoundingClientRect();
    return (
      rect.width > 0 && rect.height > 0 && ctx.document.defaultView?.getComputedStyle(popup).visibility !== "hidden"
    );
  });
  // Astra may sit under More models in this fixture: drag to the current model's row, which still
  // exercises the button's press-drag-release path and closes the menu.
  // Onto its name: the row's trailing columns hold its effort item, which opens the levels instead.
  const row = {
    selector: ".acpmux-quick-model-effort[data-running] > .acpmux-quick-item .acpmux-quick-label",
  } as const;
  await ctx.pointer.move(row);
  await ctx.pointer.up(row);
  await ctx.waitFor(
    () => !ctx.document.querySelector('[role="menu"]') && ctx.document.activeElement === ctx.find(MODEL),
  );
};

// Before acpmux answers (the first open after launch): the bundled models, never an empty menu and
// never Not installed (Leo 2026-11-08: "we know what the models are").
const openUnlisted: Play = async (ctx) => {
  await ctx.click(MODEL);
  // An unlocked composer's model menu is the columns menu (QuickModelColumns).
  await ctx.waitFor(() => ctx.document.querySelector('.acpmux-cols [role="option"]') !== null);
  if (ctx.document.querySelector(".acpmux-cols")?.textContent?.includes("Not installed"))
    throw new Error("a bundled harness reads Not installed before acpmux answers");
};

// The current model's effort is a side dropdown beside its row (#27948): its effort item opens the
// model's levels in a submenu of their own.
const RUNNING_EFFORT = ".acpmux-quick-model-effort[data-running] .acpmux-quick-effort-trigger";
/// The checked level in that dropdown.
const CHECKED_EFFORT = '.acpmux-quick-effort-menu .acpmux-quick-effort-segment[aria-checked="true"]';

/// Opens the model menu, then the running model's effort dropdown; resolves with the dropdown.
async function openEffortMenu(ctx: Parameters<Play>[0]): Promise<HTMLElement> {
  await ctx.click(MODEL);
  await ctx.waitFor(() => ctx.document.querySelector(RUNNING_EFFORT) !== null);
  // A submenu trigger opens on hover or from the keyboard: focus it and press ArrowRight.
  await ctx.focus({ selector: RUNNING_EFFORT });
  await ctx.press("ArrowRight");
  let levels: HTMLElement | undefined;
  await ctx.waitFor(() => {
    levels = ctx.document.querySelector<HTMLElement>(".acpmux-quick-effort-menu") ?? undefined;
    return levels;
  });
  return levels!;
}

const openEffort: Play = async (ctx) => {
  const levels = await openEffortMenu(ctx);
  await ctx.waitFor(() => levels.querySelector('[role="menuitemradio"][aria-checked="true"]') !== null);
};

const effortFocus: Play = async (ctx) => {
  const trigger = ctx.find(MODEL);
  const levels = await openEffortMenu(ctx);
  const checked = levels.querySelector<HTMLElement>('[aria-checked="true"]')!;
  await ctx.focus({ selector: CHECKED_EFFORT });
  await ctx.waitFor(() => ctx.document.activeElement === checked);
  await ctx.press("ArrowDown");
  await ctx.waitFor(() => {
    const highlighted = ctx.document.querySelector(".acpmux-quick-menu [data-highlighted]");
    return highlighted !== null && highlighted !== checked;
  });
  // The first Escape closes the effort dropdown back to its row; the next closes the menu.
  await ctx.press("Escape");
  await ctx.waitFor(() => !ctx.document.querySelector(".acpmux-quick-effort-menu"));
  if (ctx.document.querySelector('[role="menu"]')) await ctx.press("Escape");
  await ctx.waitFor(() => !ctx.document.querySelector('[role="menu"]') && ctx.document.activeElement === trigger);
};

const effortPick: Play = async (ctx) => {
  const levels = await openEffortMenu(ctx);
  const high = [...levels.querySelectorAll<HTMLElement>(".acpmux-quick-effort-segment")].find(
    (segment) => (segment.querySelector(".acpmux-menu-label")?.textContent ?? segment.textContent)?.trim() === "High",
  );
  if (!high) throw new Error("the current model's effort control offers no High");
  await ctx.click({ selector: `.acpmux-quick-menu [aria-label="${high.getAttribute("aria-label")}"]` });
  await ctx.waitFor(() => !ctx.document.querySelector('[role="menu"]'));
  await ctx.waitFor(
    () =>
      ctx.document.querySelector(".acpmux-model .acpmux-model-detail:not(.acpmux-fit-label)")?.textContent === "High",
  );
};

const fastMode: Play = async (ctx) => {
  const fast = { selector: ".acpmux-quick-menu .acpmux-quick-fast" } as const;
  await ctx.click(MODEL);
  await ctx.waitFor(() => ctx.document.querySelector(fast.selector) !== null);
  if (ctx.document.querySelector(".acpmux-fast")) throw new Error("the composer must draw no Fast bolt");
  if (ctx.find(fast).getAttribute("aria-checked") !== "false") throw new Error("Fast mode must start off");
  await ctx.click(fast);
  await ctx.waitFor(() => ctx.document.querySelector(fast.selector)?.getAttribute("aria-checked") === "true");
};

const morePicker: Play = async (ctx) => {
  await ctx.click(MODEL);
  await ctx.waitFor(() => ctx.document.querySelector(quickRows) !== null);
  await ctx.click({ role: "menuitem", name: /^More models/ });
  await ctx.waitFor(() => ctx.document.querySelector('[role="dialog"] [type="search"]') !== null);
};

/// Opens a new Cloud chat's picker on a plan with included models: Particle leads the rail and is the open tab,
/// with its four models (Particle-1 checked) and none of them in Claude Code's list.
const openIncluded: Play = async (ctx) => {
  const chip = () => ctx.document.querySelector(".acpmux-chips")?.textContent ?? "";
  await ctx.waitFor(() => chip().includes("Particle-1"));
  await ctx.click(MODEL);
  // Chips Style Columns' picker (the default): its rail's tabs after Starred, and the open tab's rows.
  const tabs = () =>
    [...ctx.document.querySelectorAll<HTMLElement>('.acpmux-cols-tab[role="tab"]')].filter(
      (tab) => tab.getAttribute("title") !== "Starred",
    );
  const rows = () =>
    [...ctx.document.querySelectorAll<HTMLElement>(".acpmux-cols-row")].map((row) => row.textContent?.trim() ?? "");
  await ctx.waitFor(() => tabs().length > 0 && rows().length > 0);
  if (tabs()[0]?.getAttribute("title") !== "Particle" || tabs()[0]?.getAttribute("aria-selected") !== "true")
    throw new Error(`the rail leads with ${tabs()[0]?.getAttribute("title")}, not Particle selected`);
  const expected = ["Particle-1", "DeepSeek V4.1 Flash", "Kimi K3.1 Pro", "GLM 5.3 Flash"];
  if (rows().length !== expected.length || expected.some((name, index) => !rows()[index]!.startsWith(name)))
    throw new Error(`Particle lists ${rows().join(" | ")}`);
  if (!rows()[2]!.includes("Non-ZDR") || !rows()[0]!.includes("ZDR") || rows()[0]!.includes("Non-ZDR"))
    throw new Error("each included row names its own data tier");
  // The rail's first tab draws Particle's own mark, never a harness's of the same name.
  if (!tabs()[0]?.querySelector("svg")) throw new Error("the Particle tab draws no mark");
  const running = ctx.document.querySelector<HTMLElement>('.acpmux-cols-row[aria-selected="true"]')?.textContent ?? "";
  if (!running.startsWith("Particle-1")) throw new Error(`the running row is ${running}`);
};

/// The same picker for a person in shared-data mode: every row says Non-ZDR with the usage multiple, in short.
const openIncludedShared: Play = async (ctx) => {
  await ctx.waitFor(() => (ctx.document.querySelector(".acpmux-chips")?.textContent ?? "").includes("Particle-1"));
  await ctx.click(MODEL);
  const rows = () =>
    [...ctx.document.querySelectorAll<HTMLElement>(".acpmux-cols-row")].map((row) => row.textContent?.trim() ?? "");
  await ctx.waitFor(() => rows().length > 0);
  if (rows().length !== 4 || rows().some((row) => !row.includes("Included · Non-ZDR (3x)")))
    throw new Error(`shared-data rows read ${rows().join(" | ")}`);
};

const openMode: Play = async (ctx) => {
  await ctx.click({ role: "button", name: "Mode" });
  await ctx.waitFor(() => ctx.document.querySelector('[role="menuitemradio"][aria-checked="true"]') !== null);
  if (ctx.document.querySelector(".acpmux-access-heading"))
    throw new Error("the permission menu should not show a static header");
  const labels = [...ctx.document.querySelectorAll<HTMLElement>('[role="menuitemradio"] .acpmux-menu-label')].map(
    (node) => node.textContent?.trim(),
  );
  // Plan is the separate composer toggle; this menu contains permission modes only.
  const expected = ["Default", "Full access"];
  if (labels.length !== expected.length || labels.some((label, index) => label !== expected[index]))
    throw new Error(`Permission mode titles are not in menu order: ${labels.join(" | ")}`);
  for (const [index, item] of [...ctx.document.querySelectorAll<HTMLElement>('[role="menuitemradio"]')].entries()) {
    if (item.querySelector(".ui-menu-check")?.parentElement !== item)
      throw new Error("Permission mode checkmark is not in its leading column");
    if (item.querySelector<HTMLElement>(".ui-menu-shortcut")?.textContent?.trim() !== String(index + 1))
      throw new Error("Permission mode shortcut is not a trailing hint");
  }
};

const managedMode: Play = async (ctx) => {
  await ctx.click({ role: "button", name: "Mode" });
  await ctx.waitFor(() => ctx.document.querySelector('[role="menuitemradio"][aria-checked="true"]') !== null);
  const row = [...ctx.document.querySelectorAll<HTMLElement>('[role="menuitemradio"]')].find((item) =>
    item.textContent?.includes("Full access"),
  );
  if (row?.getAttribute("aria-disabled") !== "true") throw new Error("Full access must be disabled while managed");
  if (row.querySelector(".acpmux-menu-description")?.textContent?.trim() !== "Managed by your organization")
    throw new Error("Full access must say it is managed by the organization");
};

// The mode menu lists the modes alone (Leo, 2026-10-29): granted access is revoked from the chat
// menu's Revoke Granted Access (header/grantsMenu.ts), never from this menu.
const modesOnly: Play = async (ctx) => {
  await ctx.click({ role: "button", name: "Mode" });
  await ctx.waitFor(() => ctx.document.querySelector('[role="menuitemradio"]') !== null);
  if (ctx.document.querySelector(".acpmux-access-grants, .acpmux-access-grant"))
    throw new Error("The mode menu shows granted access");
  await ctx.press("Escape");
};

const modeFocus: Play = async (ctx) => {
  const trigger = ctx.find({ role: "button", name: "Mode" });
  await ctx.click({ role: "button", name: "Mode" });
  await ctx.waitFor(() => ctx.document.querySelector('[role="menuitemradio"][aria-checked="true"]') !== null);
  await ctx.press("2");
  await ctx.waitFor(() => !ctx.document.querySelector('[role="menu"]'));
  await ctx.click({ role: "button", name: "Mode" });
  await ctx.waitFor(() => ctx.document.querySelector('[role="menu"]') !== null);
  await ctx.press("Escape");
  await ctx.waitFor(() => !ctx.document.querySelector('[role="menu"]') && ctx.document.activeElement === trigger);
};

const planToggle: Play = async (ctx) => {
  await ctx.click({ role: "button", name: "Build" });
  await ctx.waitFor(() => ctx.find({ role: "button", name: "Plan" }).getAttribute("aria-pressed") === "true");
};

export default componentEntry<Props>({
  id: "agent-pane.composer-pickers",
  title: "Composer picker rail",
  area: "Agent pane",
  pane: true,
  height: 260,
  // Keep the narrow stage below the model picker's 407px column-layout breakpoint.
  widths: { narrow: 400, normal: 640, wide: 860 },
  anchors: [{ selector: ".acpmux-chips" }],
  checks: {
    anchorMovePx: { value: 0, reason: "Opening a picker must leave the composer rail in place." },
    layoutShiftMax: { value: 0, reason: "Picker surfaces are portaled and must not add flow to the composer." },
    longFrameFailMs: { value: 33, reason: "Composer picker actions should remain responsive on the gallery host." },
    settleMaxMs: { value: 250, reason: "Local picker opens and toggles should settle within a quarter second." },
  },
  covers: ["agent-session/acpmux/ComposerPickers.tsx#ComposerPickers", "agent-session/acpmux/QuickModelMenu.tsx"],
  load: async () => GalleryComposerPickers,
  styles: () =>
    Promise.all([
      import("./styles.css"),
      import("./composerControls.css"),
      import("./modelPicker.css"),
      import("./ComposerPickers.gallery.css"),
    ]),
  variants: {
    closed: { props: {} },
    "new-tab-after-chat-pick": {
      height: 360,
      note: "A chat on this Mac picked Haiku, then a New Tab opened: the chat's rail names Haiku 5.5 and New Tab's names its own default, Opus 5.5, never the chat's pick (Leo 2026-11-27: \"it should purely just be new tab\").",
      props: { newTabAfterChatPick: true },
      play: async (ctx) => {
        const names = () => [...ctx.document.querySelectorAll(".acpmux-chips")].map((rail) => rail.textContent ?? "");
        await ctx.waitFor(() => names().length === 2 && names()[0]!.includes("Haiku"));
        if (!names()[1]!.includes("Opus")) throw new Error(`New Tab's rail reads ${names()[1]}, not Opus 5.5`);
      },
    },
    "effort-unfit-here": {
      height: 260,
      note: 'Saved effort Max, and the chat starts on Haiku 5.5, which offers no Max: the chip still names Max, marked, its title saying the chat starts on High; acpmux never drops the pick quietly (Leo 2026-11-28: "Never silently change the model when reasoning effort is unsupported; show the incompatibility and keep the human\'s choice.").',
      props: { effortUnfit: "here" },
      play: async (ctx) => {
        const mark = () => ctx.document.querySelector<HTMLElement>(".acpmux-model-detail[data-effort-unfit]");
        await ctx.waitFor(() => mark() !== null);
        const title = mark()!.getAttribute("title") ?? "";
        if (!mark()!.textContent?.includes("Max")) throw new Error(`chip effort reads ${mark()!.textContent}`);
        if (!title.includes("High")) throw new Error(`unfit title reads ${title}`);
      },
    },
    "effort-unfit-picked": {
      height: 260,
      note: "The same chat after the person picks High: their new pick shows unmarked.",
      props: { effortUnfit: "picked" },
      play: async (ctx) => {
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-model-detail") !== null);
        if (ctx.document.querySelector("[data-effort-unfit]")) throw new Error("a picked level is still marked unfit");
      },
    },
    "effort-unfit-cloud": {
      height: 260,
      note: "Cloud picked: Cloud's chip names Cloud's own level, never this Mac's saved Max (model-picker-local-cloud-state).",
      props: { effortUnfit: "cloud" },
      play: async (ctx) => {
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-chips") !== null);
        if (ctx.document.querySelector("[data-effort-unfit]"))
          throw new Error("Cloud's chip shows this Mac's unfit level");
      },
    },
    "new-chat-here": {
      note: "A new chat on this Mac: the access chip names the mode this Mac's acpmux starts it in, Bypass permissions.",
      props: { newChat: { start: { modeId: "bypassPermissions", name: "Bypass permissions" } } },
      play: async (ctx) => expectModeChip(ctx, "Bypass permissions"),
    },
    "new-chat-cloud": {
      note: 'The same new chat with Cloud picked: the person\'s own Cloud machine starts it at their start level, full access, which on Claude Code is its Auto, so the chip names Auto from the first frame, never Manual and never the bare word Mode (Lawrence 2026-11-20: "we need to support auto mode for cloud mode for claude harness").',
      props: { newChat: { start: { modeId: "bypassPermissions", name: "Bypass permissions" }, cloud: true } },
      play: async (ctx) => expectModeChip(ctx, "Auto"),
    },
    "new-chat-cloud-menu": {
      note: "Its Mode menu: the modes a Cloud start runs in, Auto checked, with Manual and Bypass permissions; never Accept edits or Plan, which acpmux starts only on the person's own proof.",
      props: { newChat: { start: { modeId: "bypassPermissions", name: "Bypass permissions" }, cloud: true } },
      play: openCloudMode,
    },
    "cloud-start-card": {
      note: "After the first Cloud send, its card on this Mac's page: the chip names the mode the start carried (Manual), not this Mac's Bypass permissions (Austin 2026-12-02: \"the in between state not showing up the perms properly\").",
      props: {
        newChat: {
          start: { modeId: "bypassPermissions", name: "Bypass permissions" },
          cloudStarted: "card",
          sent: "default",
        },
      },
      play: async (ctx) => expectModeChip(ctx, "Manual"),
    },
    "cloud-start-machine": {
      note: "The page moved to the Cloud machine, the chat's session not there yet: the start's Bypass permissions, never the bare Mode.",
      props: {
        newChat: {
          start: { modeId: "bypassPermissions", name: "Bypass permissions" },
          cloudStarted: "machine",
          sent: "bypassPermissions",
        },
      },
      play: async (ctx) => expectModeChip(ctx, "Bypass permissions"),
    },
    "cloud-start-session": {
      note: "The chat's session on the machine before Claude reports its modes: the Cloud start's mode, never the bare Mode.",
      props: {
        newChat: { start: { modeId: "bypassPermissions", name: "Bypass permissions" }, cloudStarted: "session" },
      },
      play: async (ctx) => expectModeChip(ctx, "Bypass permissions"),
    },
    "new-chat-here-manual": {
      note: "A new chat on this Mac whose acpmux starts chats asking (agents.defaultPermissionMode ask): the chip names Manual.",
      props: { newChat: { start: { modeId: "default", name: "Manual" } } },
    },
    "new-chat-cloud-manual": {
      note: "Cloud picked with that setting: Manual, the mode the Cloud machine starts it in.",
      props: { newChat: { start: { modeId: "default", name: "Manual" }, cloud: true } },
      play: async (ctx) => expectModeChip(ctx, "Manual"),
    },
    "cloud-included": {
      height: 420,
      note: "A new Cloud chat on a plan with included models: Particle is its own entry, first in the rail under the star, with its four models and each one's data tier; the chip names Particle-1 under Particle's mark, and Claude Code lists only its own models (Austin 2026-12-05: \"particle should be its own harness ... it should not be categorized as inside of claude\").",
      props: { cloudIncluded: true },
      play: openIncluded,
    },
    "cloud-included-shared": {
      height: 420,
      note: "The same picker for a person in shared-data mode: every model that mode serves says Non-ZDR and how many times more included usage it gives, never ZDR; the long form is the note's tooltip.",
      props: { cloudIncluded: "shared" },
      play: openIncludedShared,
    },
    "pill-rail": {
      note: "The 400 px Codex rail keeps model, effort and access quiet; its reported collaboration mode has no footer control.",
      props: {},
    },
    "model-menu": {
      note: "The model button opens its one menu: this harness's models, numbered, then Effort, More models and the Fast mode toggle.",
      props: { menu: true },
      play: openModel,
    },
    "codex-release-available": { props: { menu: true, codexRelease: "available" }, play: morePicker },
    "codex-release-updating": { props: { menu: true, codexRelease: "updating" }, play: morePicker },
    "codex-release-installed": { props: { menu: true, codexRelease: "installed" }, play: morePicker },
    "model-more": {
      note: "More models opens the full picker with its search, the only way to it from the button.",
      props: { menu: true },
      play: morePicker,
    },
    "model-focus": {
      note: "The model menu owns focus while open; Escape closes it and restores focus to Model.",
      props: { menu: true },
      play: modelFocus,
    },
    "model-press-drag-release": {
      note: "Pressing Model, dragging onto a model row, and releasing picks the row and closes the menu.",
      props: { menu: true },
      play: modelPressDragRelease,
    },
    "effort-menu": {
      note: "The current model's row carries its effort levels inline, the current one checked; there is no Effort submenu or separate effort chip.",
      props: { menu: true },
      play: openEffort,
    },
    "effort-focus": {
      note: "From the current effort, arrow navigation moves the highlight; Escape closes the menu and restores focus to Model.",
      props: { menu: true },
      play: effortFocus,
    },
    // The id predates the one button; its point stays: a pick of High lands and the button names it.
    "effort-press-drag-release": {
      note: "Picking High in the current model's inline effort closes the menu, and the model button then reads High after the model.",
      props: { menu: true },
      play: effortPick,
    },
    "claude-model-menu": {
      note: "Leo's started claude-sr2 chat (2026-10-21; nine numbered rows, Opus 5.5 twice): the menu lists four models, Opus 5.5 once and checked; Effort names Medium, Account names CLI login, Fast mode names Off, and the rest are under More models.",
      props: { menu: true, claude: true },
      play: openModel,
    },
    "claude-direct-accounts": {
      height: 580,
      note: "Account lists the local harness login and its two direct accounts; compatible proxy and router transports stay out of the list.",
      props: { menu: true, claude: true, accounts: true },
      play: openAccounts,
    },
    "claude-effort-up": {
      note: "Opened from the composer at the window's foot, the menu grows up with the current model's inline effort, Medium checked (Leo 2026-10-21: the Effort submenu opened downward; #26521 folds it into the row).",
      props: { menu: true, claude: true },
      play: openEffort,
    },
    "fast-mode": {
      note: "Fast mode is the model picker’s toggle row: a click turns it on without adding a separate composer control; every non-off tier stays checked. The model button then shows a bolt beside the model name (#31287).",
      props: { menu: true },
      play: fastMode,
      checks: {
        layoutShiftMax: {
          value: 0.002,
          reason:
            "Turning Fast on draws the bolt after the model name on purpose (#31287), so Plan, the mode and the model detail to its right move 16 px: 0.0007 in Chromium.",
        },
      },
    },
    "permission-menu": { props: {}, play: openMode },
    "permission-managed": {
      note: "MDM keeps full access off (#23322): Full access is disabled and says Managed by your organization; the other rows are unchanged.",
      props: { managed: true },
      play: managedMode,
    },
    "modes-only": {
      note: "The mode menu lists the modes alone: no Granted access section (Leo, 2026-10-29); grants are revoked from the chat menu's Revoke Granted Access.",
      props: {},
      play: modesOnly,
    },
    "permission-focus": {
      note: "The numeric mode shortcut picks Full access; Escape from a reopen returns focus to Mode.",
      props: {},
      play: modeFocus,
    },
    plan: { props: {}, play: planToggle },
    "model-menu-before-acpmux": {
      note: "The first open after launch, before acpmux lists its harnesses: the bundled catalog's models, pickable at once, with no Not installed rows.",
      props: { unlisted: true },
      play: openUnlisted,
    },
  },
});
