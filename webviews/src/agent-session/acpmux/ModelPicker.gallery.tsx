// l10n-allow-file: gallery fixtures (sample models), not shipped UI.
import { componentEntry } from "../../gallery/format";
import type { ChatAccounts } from "./chatAccounts";
import type { ModelPickerProps } from "./modelPickerLayout";
import type { UsedLook } from "./quickModelMenuModel";
import type { Play, PlayContext } from "../../gallery/play";
import { BUNDLED_MODEL_CATALOG } from "./bundledModelCatalog";
import { topModelsFor } from "./topModels";
import { setModelMenuWidth } from "./modelMenuWidth";
import { mergeModelCatalog } from "./modelCatalog";
import { type UpdateOffer, UpdateOfferContext } from "./harnessHealthNoticeModel";
import { type HarnessUpdates, HarnessUpdatesContext } from "./harnessUpdateList";
import {
  SOL_SEARCH_CATALOG,
  SOL_SEARCH_QUERY,
  FABLE_SEARCH_CATALOG,
  FABLE_SEARCH_QUERY,
} from "../../gallery/fixtures/modelSearch";
import { MODEL_PICKER } from "./composerSelectors";
import { CloudServedContext, type CloudServed } from "./cloudServed";

/// The chat's agent CLI update on offer (hq#2569 #12), which the pane hands the chip by context, and
/// the outdated agent CLIs the menus' footer lists (harnessUpdateList.ts), which the pane hands the
/// same way.
type GalleryProps = ModelPickerProps & {
  update?: UpdateOffer;
  harnessUpdates?: HarnessUpdates;
  cloud?: { served?: CloudServed };
};

const update: UpdateOffer = {
  harness: "claude",
  agent: "Claude Code",
  version: "2.1.4",
  latest: "2.2.0",
  update: () => undefined,
  skip: () => undefined,
};

/// One outdated agent CLI, as Lawrence's menu had it (msg 48182, 2026-11-23): Claude Code and its Update.
const oneHarnessUpdate: HarnessUpdates = {
  rows: [
    {
      harness: "claude",
      agent: "Claude Code",
      version: "2.1.4",
      latest: "2.2.0",
      own: true,
      update: () => undefined,
      skip: () => undefined,
    },
  ],
  updateAll: () => undefined,
};

const catalog: ModelPickerProps["catalog"] = [
  {
    id: "claude",
    name: "Claude Code",
    models: [
      { id: "claude-opus-5-5", name: "Opus 5.5" },
      { id: "claude-sonnet-5-5", name: "Sonnet 5.5" },
      { id: "claude-opus-4-1", name: "Opus 4.1" },
      { id: "claude-haiku-4-5", name: "Haiku 4.5" },
    ],
  },
  {
    id: "codex",
    name: "Codex",
    models: [
      { id: "gpt-6.1-sol", name: "GPT-6.1-Sol" },
      { id: "gpt-6-astra", name: "GPT-6-Astra" },
      { id: "gpt-6-luna", name: "GPT-6-Luna" },
      { id: "daybreak-blue", name: "Daybreak Blue" },
    ],
  },
  { id: "terminal", name: "Terminal", pickable: false, models: [{ id: "shell", name: "Shell" }] },
];

const refresh = (
  status: "idle" | "fetching" | "updated" | "error",
  date?: string,
): ModelPickerProps["catalogRefresh"] => ({
  status,
  date,
  refresh: () => undefined,
});

const base: ModelPickerProps = {
  catalog,
  harness: "claude",
  model: "claude-opus-5-5",
  label: "Opus 5.5",
  efforts: [],
  recents: [],
  onLand: () => undefined,
  onEffort: () => undefined,
};

const localModel = { id: "local-model", name: "Local model" };
const cloudHarnesses = [
  { id: "gemini", name: "Gemini CLI", models: [localModel] },
  { id: "grok-build", name: "Grok Build", models: [localModel] },
  { id: "openrouter", name: "OpenRouter", models: [localModel] },
  { id: "opencode", name: "OpenCode", models: [localModel] },
  { id: "pi", name: "Pi", models: [localModel] },
];
const cloudPicker: ModelPickerProps = { ...base, quick: {}, catalog: [...catalog, ...cloudHarnesses] };
const cloudState = (families: CloudServed["families"]): GalleryProps["cloud"] => ({
  served: { runnableFamilies: ["claude", "codex"], families },
});
const partiallySetUp = cloudState({ claude: true, codex: false });

/// The bundled catalog's Claude Code and Codex models with their curated top lists (topModels/):
/// the top models first, everything else under More models (cx-espus).
const curated: ModelPickerProps = {
  ...base,
  catalog: BUNDLED_MODEL_CATALOG.harnesses
    .filter((harness) => harness.id === "claude" || harness.id === "codex")
    .map((harness) => ({
      id: harness.id,
      name: harness.name,
      models: harness.models.map((model) => ({ id: model.id, name: model.name, shortName: model.shortName })),
      ...(topModelsFor(harness.id) ? { top: topModelsFor(harness.id) } : {}),
    })),
};

/// Claude Code (acpmux's own backend: Ultracode on a model that runs Extra High) beside a router that
/// serves the same models and lists no levels: what a typed level or mode ranks.
const levelModeCatalog: ModelPickerProps["catalog"] = [
  {
    id: "claude",
    name: "Claude Code",
    kind: "claude-stdio",
    models: [
      { id: "claude-opus-5-5", name: "Opus 5.5", efforts: ["low", "medium", "high", "xhigh", "max"], fast: true },
      { id: "claude-sonnet-5-5", name: "Sonnet 5.5", efforts: ["low", "medium", "high", "xhigh", "max"] },
    ],
  },
  {
    id: "opencode",
    name: "OpenCode",
    models: [
      { id: "anthropic/claude-opus-5-5", name: "Claude Opus 5.5" },
      { id: "anthropic/claude-sonnet-5-5", name: "Claude Sonnet 5.5" },
    ],
  },
];

/// Provider-family recommendation states: synthetic harness reports make each family and its
/// newest release visible, including a newly shipped Codex family and older releases in More.
const familyRecommendationCatalog: ModelPickerProps["catalog"] = [
  {
    id: "claude",
    name: "Claude Code",
    top: ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-fable-5-1"],
    models: [
      // Catalog order deliberately differs from both the explicit top list and older-version order.
      { id: "claude-haiku-4-5", name: "Haiku 4.5", family: "Haiku" },
      { id: "claude-opus-4-6", name: "Opus 4.6", family: "Opus" },
      { id: "claude-fable-5-1", name: "Fable 5.1", family: "Fable" },
      { id: "claude-sonnet-5-5", name: "Sonnet 5.5", family: "Sonnet" },
      { id: "claude-haiku-5-5", name: "Haiku 5.5", family: "Haiku" },
      { id: "claude-opus-5-5", name: "Opus 5.5", family: "Opus" },
    ],
  },
  {
    id: "codex",
    name: "Codex",
    top: ["gpt-6.1-sol", "gpt-6.1-terra", "gpt-6.1-luna", "gpt-6-astra"],
    models: [
      { id: "gpt-6-sol", name: "GPT-6 Sol", family: "Sol" },
      { id: "gpt-6-astra", name: "GPT-6 Astra", family: "Astra" },
      { id: "gpt-6.1-luna", name: "GPT-6.1 Luna", family: "Luna" },
      { id: "gpt-6.1-terra", name: "GPT-6.1 Terra", family: "Terra" },
      { id: "gpt-6.1-sol", name: "GPT-6.1 Sol", family: "Sol" },
    ],
  },
];

const recommendationPlay =
  (top: readonly string[], more: readonly string[]): Play =>
  async (ctx) => {
    const rows = () =>
      [...ctx.document.querySelectorAll<HTMLButtonElement>('.acpmux-mp button[data-key^="model:"]')].map((button) =>
        button.getAttribute("data-key")!.slice("model:".length),
      );
    const assertOrder = (expected: readonly string[], state: string) => {
      const actual = rows();
      if (actual.length !== expected.length || actual.some((id, index) => id !== expected[index]))
        throw new Error(`${state}: expected ${JSON.stringify(expected)}, received ${JSON.stringify(actual)}`);
    };
    await ctx.click({ role: "button", name: "Model" });
    await ctx.waitFor(() => rows().length > 0);
    assertOrder(top, "Recommended models");
    await ctx.click({ selector: ".acpmux-mp-older" });
    await ctx.waitFor(() => ctx.document.querySelector('.acpmux-mp-older[aria-expanded="true"]') !== null);
    assertOrder([...top, ...more], "Expanded models");
  };

// These direct ModelPicker inputs omit top rather than borrowing the bundled harness lists.
const fallbackRecommendationCatalog = familyRecommendationCatalog.map(({ top: _top, ...entry }) => entry);

/// Claude Code's own list on Nov 9 (`list_models`, through the gateway): Fable 5.2 shipped before
/// cmux's catalog knew it, so it has no catalog family. It leads the Fable line; Fable 5.1 folds.
const liveFable52Rows: [id: string, name: string, family?: string][] = [
  ["claude-opus-5-5", "Opus 5.5", "Opus"],
  ["claude-fable-5-2", "Fable 5.2"],
  ["claude-fable-5-1", "Fable 5.1", "Fable"],
  ["claude-fable-5", "Fable 5", "Fable"],
  ["claude-sonnet-5-5", "Sonnet 5.5", "Sonnet"],
  ["claude-haiku-5-5", "Haiku 5.5", "Haiku"],
  ["claude-opus-5", "Opus 5", "Opus"],
  ["claude-sonnet-5", "Sonnet 5", "Sonnet"],
  ["claude-opus-4-8", "Opus 4.8", "Opus"],
];
const liveFable52: ModelPickerProps = {
  ...base,
  catalog: [
    {
      id: "claude",
      name: "Claude Code",
      top: liveFable52Rows.map(([id]) => id),
      models: liveFable52Rows.map(([id, name, family]) => ({ id, name, ...(family ? { family } : {}) })),
    },
  ],
  harness: "claude",
  model: "claude-opus-5-5",
  label: "Opus 5.5",
};

const familyRecommendationsClaude: ModelPickerProps = {
  ...base,
  catalog: familyRecommendationCatalog,
  harness: "claude",
  model: "claude-sonnet-5-5",
  label: "Sonnet 5.5",
};

const familyRecommendationsCodex: ModelPickerProps = {
  ...base,
  catalog: familyRecommendationCatalog,
  harness: "codex",
  // A current family away from the first position must not reorder the harness's list.
  model: "gpt-6.1-terra",
  label: "GPT-6.1 Terra",
  harnessFixed: true,
};

/// A machine with many agents installed (Lawrence 2026-10-13: the picker grew to the window's
/// height): each is its own harness profile, several of one brand (Claude Code, Claude Agent,
/// the subrouter and CodeRouter Claude routes).
const manyHarnesses: ModelPickerProps["catalog"] = [
  ...catalog.filter((entry) => entry.pickable !== false),
  ...[
    ["claude-acp", "Claude Agent"],
    ["claude-sr", "Claude (subrouter)"],
    ["claude-cr", "Claude (CodeRouter)"],
    ["cmux-codex", "cmux Codex"],
    ["gemini", "Gemini CLI"],
    ["opencode", "OpenCode"],
    ["pi", "Pi"],
    ["cursor", "Cursor"],
    ["kimi", "Kimi CLI"],
    ["amp-acp", "Amp"],
    ["goose", "goose"],
    ["qwen-code", "Qwen Code"],
    ["github-copilot-cli", "Copilot"],
    ["cline", "Cline"],
    ["auggie", "Auggie CLI"],
    ["junie", "Junie"],
    ["kilo", "Kilo"],
    ["mistral-vibe", "Mistral Vibe"],
    ["factory-droid", "Factory Droid"],
    ["devin", "Devin"],
    ["grok-build", "Grok Build"],
    ["deepagents", "DeepAgents"],
    ["poolside", "Poolside"],
    ["qoder", "Qoder CLI"],
  ].map(([id, name]) => ({ id: id!, name: name!, models: [{ id: `${id}-default`, name: "Default" }] })),
];

/// The open picker stays within the available anchor room on a tall stage, and its content
/// scrolls inside it (the harness rail) instead of stretching the menu.
const openPicker: Play = async (ctx) => {
  await ctx.click({ role: "button", name: "Model" });
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-mp") !== null);
};

/// A machine with many harnesses keeps the picker visible and the entire harness rail available.
/// The gallery stage is intentionally tall; its capped-height assumption belonged to the old
/// short-stage fixture and made this play fail identically on base and head.
const manyHarnessesVisible: Play = async (ctx) => {
  await ctx.click({ role: "button", name: "Model" });
  await ctx.waitFor(() => {
    const menu = ctx.document.querySelector<HTMLElement>(".acpmux-mp");
    const view = ctx.document.defaultView;
    if (!menu || !view || menu.style.visibility !== "visible") return false;
    const box = menu.getBoundingClientRect();
    // The whole picker sits inside the window: nothing clipped off an edge.
    const inWindow =
      box.top >= -1 && box.left >= -1 && box.bottom <= view.innerHeight + 1 && box.right <= view.innerWidth + 1;
    return (
      inWindow &&
      box.height > 300 &&
      menu.querySelectorAll(".acpmux-mp-harness").length >= 20 &&
      menu.querySelector(".acpmux-mp-content") !== null
    );
  });
  // Every harness stays reachable: scrolling the rail to its end brings the last harness fully
  // into the rail's view, and the rail itself ends inside the picker.
  await ctx.waitFor(() => {
    const menu = ctx.document.querySelector<HTMLElement>(".acpmux-mp");
    const rail = menu?.querySelector<HTMLElement>(".acpmux-mp-rail-viewport");
    const last = [...(menu?.querySelectorAll<HTMLElement>(".acpmux-mp-harness") ?? [])].at(-1);
    if (!menu || !rail || !last) return false;
    rail.scrollTop = rail.scrollHeight;
    const railBox = rail.getBoundingClientRect();
    const lastBox = last.getBoundingClientRect();
    return (
      lastBox.height > 0 &&
      lastBox.top >= railBox.top - 1 &&
      lastBox.bottom <= railBox.bottom + 1 &&
      railBox.bottom <= menu.getBoundingClientRect().bottom + 1
    );
  });
};

const openModels: Play = async (ctx) => {
  await ctx.click({ role: "button", name: "Model" });
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-mp-older") !== null);
};

const numericSearch: Play = async (ctx) => {
  await ctx.click({ role: "button", name: "Model" });
  const search = { selector: '.acpmux-mp input[role="combobox"]' };
  await ctx.waitFor(() => ctx.document.querySelector('.acpmux-mp input[role="combobox"]') !== null);
  await ctx.type("gpt", search);
  await ctx.press("1");
  // With a query active, a digit is search input rather than a row shortcut. The menu remains
  // mounted after the key, whereas the old shortcut path selected the first cross-harness match
  // and closed the picker.
  await ctx.waitFor(() => ctx.document.querySelector('.acpmux-mp input[role="combobox"]') !== null);
};

/// The model button's menu: with a harness rail, the columns (rail, models, Effort and Fast mode,
/// the account avatar above the rail); a started chat with no rail keeps the compact list menu.
const accounts: ChatAccounts = {
  list: async () => ({
    accounts: [
      { id: "max", name: "Claude Max", kind: "direct-subscription" },
      { id: "api", name: "Anthropic API key", kind: "direct-api-key" },
      { id: "subrouter", name: "subrouter", kind: "subrouter" },
    ],
    active: "max",
    scope: "chat",
    family: "claude",
  }),
  set: async () => undefined,
  // The card's Add account row, as the app's chats have it.
  add: async () => undefined,
};

const quick: ModelPickerProps = {
  ...curated,
  quick: {
    effort: {
      levels: [
        { id: "low", name: "Low" },
        { id: "medium", name: "Medium" },
        { id: "high", name: "High" },
      ],
      current: "medium",
      onPick: () => undefined,
    },
    account: { sessionId: "gallery-chat", accounts },
    fast: { checked: false, onChange: () => undefined },
  },
};

/// The optional effort treatment Leo asked to compare: a stepped track in the list menu. The
/// columns have no slider and list the same levels as rows.
const quickSlider: ModelPickerProps = {
  ...quick,
  quick: {
    ...quick.quick!,
    effort: { ...quick.quick!.effort!, slider: true, sliderStyle: "accent" },
  },
};

/// A started Claude chat can fork to Codex, excluding another Claude-family profile. Codex's models
/// list and pick as a New Tab's do (Leo 2026-11-06: "Everybody wants to see the models"); a pick of
/// one is held for the next message, which forks.
const startedFork: ModelPickerProps = {
  ...quick,
  harness: "claude",
  model: curated.catalog.find((entry) => entry.id === "claude")!.models[0]!.id,
  catalog: [
    ...curated.catalog,
    { ...curated.catalog.find((entry) => entry.id === "claude")!, id: "claude-work", name: "Claude (work)" },
  ],
  harnessFixed: true,
  fork: { targets: new Set(["codex"]), hold: () => undefined },
};

/// The same chat with a Codex model held for its next message: the chip names it with its effort
/// and the fork mark, and the menus mark what the chat ran in `used`'s look. `glyph` ships (the
/// undo glyph after the running model and its provider, a hairline ring on the chat's own tab);
/// `dot` and `caption` are the versions it was chosen over.
const heldCodex = curated.catalog.find((entry) => entry.id === "codex")!.models[0]!;
const startedHeld = (used: UsedLook): ModelPickerProps => ({
  ...startedFork,
  label: heldCodex.name ?? heldCodex.id,
  detail: "High",
  fork: {
    targets: new Set(["codex"]),
    hold: () => undefined,
    held: { harness: "codex", model: heldCodex.id, effort: "high", name: "Codex" },
    used,
  },
});

/// A short New Tab/chat pane with 48 installed accounts: the menu must cap to its window and
/// let the Account list scroll to its last row without an empty spacer.
const manyProfiles: ModelPickerProps = {
  ...quick,
  catalog: startedFork.catalog,
  quick: {
    ...quick.quick,
    account: {
      sessionId: "gallery-many-accounts",
      accounts: {
        list: async () => ({
          accounts: Array.from({ length: 48 }, (_, index) => ({
            id: "claude-account-" + (index + 1),
            name: "Claude account " + (index + 1),
            kind: "direct-subscription" as const,
          })),
          active: "claude-account-1",
        }),
        set: async () => undefined,
      },
    },
  },
};

/// The compact list menu: a menu with no rail (a started chat that cannot fork).
const openQuick: Play = async (ctx) => {
  await ctx.click({ selector: MODEL_PICKER });
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-quick-menu") !== null);
};

/// The columns menu: a menu with a harness rail.
const openColumns = async (ctx: Parameters<Play>[0], width?: number) => {
  // The menu's width is kept for every composer (modelMenuWidth.ts): each state opens at the
  // default unless it names a dragged width, so one state's drag never carries into the next.
  setModelMenuWidth(width);
  await ctx.click({ selector: MODEL_PICKER });
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-cols [role=listbox] [role=option]") !== null);
};

const openCloudConnection: Play = async (ctx) => {
  setModelMenuWidth(undefined);
  await ctx.click({ selector: MODEL_PICKER });
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-cols-tab[data-off][aria-selected=true]"));
};

/// Opens the columns at a dragged width on OpenCode's tab, whose provider-prefixed names are the longest.
const openOpenCodeAt = async (ctx: Parameters<Play>[0], width: number) => {
  await openColumns(ctx, width);
  await ctx.click({ selector: '.acpmux-cols-tab[aria-label="OpenCode"]' });
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-cols [role=listbox] [role=option]") !== null);
};

/// Opens the columns on the chat's own tab, where the "used here" marks show beside the hold.
const openOwnTab: Play = async (ctx) => {
  await openColumns(ctx);
  await ctx.click({ selector: '.acpmux-cols-tab[aria-label="Claude Code"]' });
  await ctx.waitFor(
    () =>
      ctx.document.querySelector(".acpmux-cols [role=listbox] :is(.acpmux-used-mark, .acpmux-used-caption)") !== null,
  );
};

/// The account card opens in the flow above the models (#63232), so the family tabs and the lists
/// under it move down by its height: an expand the avatar's click means (the card opens, what follows
/// it is pushed straight down; schemas/layout-motion/contract.json `expand`). The card is not drawn
/// before the click, so the declaration targets the avatar that opens it: what follows it moves down.
const declareCardOpens = (ctx: PlayContext) =>
  ctx.declare("expand", { targets: [{ selector: ".acpmux-cols-profile" }] });

/// The columns' account avatar opens its card, which lists the harness's other accounts.
const openAccountCard =
  (row: string): Play =>
  async (ctx) => {
    await openColumns(ctx);
    const opened = declareCardOpens(ctx);
    await ctx.click({ selector: ".acpmux-cols-profile" });
    await ctx.waitFor(() =>
      [...ctx.document.querySelectorAll(".acpmux-cols-card [role=button]")].some((item) =>
        item.textContent?.includes(row),
      ),
    );
    opened();
  };

/// A chat with no account route here, whose agent reports its own sign-in (cmux#63167): the card
/// names it, in the flow over the lists, the checked model shown. A launcher's (SR2) is not named:
/// the harness is its account (cmux#66547).
const reportedSignIn: ModelPickerProps = {
  ...quick,
  quick: {
    ...quick.quick!,
    signIn: "Claude subscription (keychain)",
    account: {
      sessionId: "gallery-chat",
      accounts: { list: async () => ({ accounts: [] }), set: async () => undefined },
    },
  },
};

const openSignInCard: Play = async (ctx) => {
  await openColumns(ctx);
  const opened = declareCardOpens(ctx);
  await ctx.click({ selector: ".acpmux-cols-profile" });
  await ctx.waitFor(
    () => ctx.document.querySelector(".acpmux-cols-card .acpmux-cols-card-name")?.textContent === "Claude subscription",
  );
  opened();
};

/// An Antigravity or Gemini CLI chat whose Google sign-in acpmux names by email (Leo, 2026-11-30: "i
/// have a couple google accounts so idk which one this is supposed to be"): the card names the
/// account and draws its initial, not a bare person ring.
const googleSignIn: ModelPickerProps = {
  ...reportedSignIn,
  quick: { ...reportedSignIn.quick!, signIn: "alex.rivera@example.com (Google account; 1 more on this machine)" },
};

const antigravityMultiAccount: ModelPickerProps = {
  ...quick,
  catalog: [
    {
      id: "antigravity",
      name: "Antigravity",
      family: "antigravity",
      models: [
        { id: "gemini-4-neon", name: "Gemini 4 Neon", efforts: ["low", "medium", "high", "xhigh"] },
        { id: "gemini-4-carbon", name: "Gemini 4 Carbon", efforts: ["low", "medium", "high"] },
      ],
    },
    ...quick.catalog,
  ],
  harness: "antigravity",
  model: "gemini-4-neon",
  label: "Gemini 4 Neon",
  quick: {
    ...quick.quick!,
    signIn: "work@example.com (Google account)",
    account: {
      sessionId: "gallery-antigravity",
      family: "antigravity",
      accounts: {
        list: async () => ({
          family: "antigravity",
          builtins: { antigravity: { email: "personal@example.com", signedIn: true, enabled: true } },
          accounts: [
            {
              id: "antigravity-2",
              name: "Antigravity 2",
              kind: "direct-subscription",
              email: "work@example.com",
              signedIn: true,
              enabled: true,
            },
          ],
          ids: ["antigravity-2"],
        }),
        listFamily: async () => ({
          family: "antigravity",
          builtins: { antigravity: { email: "personal@example.com", signedIn: true, enabled: true } },
          accounts: [
            {
              id: "antigravity-2",
              name: "Antigravity 2",
              kind: "direct-subscription",
              email: "work@example.com",
              signedIn: true,
              enabled: true,
            },
          ],
          ids: ["antigravity-2"],
        }),
        set: async () => undefined,
        setDefault: async () => undefined,
        add: async () => undefined,
      },
    },
  },
};

const openAntigravityMultiAccount: Play = async (ctx) => {
  await openColumns(ctx);
  await ctx.click({ selector: ".acpmux-cols-profile-bar" });
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-cols-accounts .acpmux-cols-add"));
};

const openGoogleSignInCard: Play = async (ctx) => {
  await openColumns(ctx);
  const opened = declareCardOpens(ctx);
  await ctx.click({ selector: ".acpmux-cols-profile" });
  await ctx.waitFor(
    () =>
      ctx.document.querySelector(".acpmux-cols-card .acpmux-cols-card-name")?.textContent === "alex.rivera@example.com",
  );
  opened();
};

/// An OpenCode chat as Lawrence's screenshot showed it (2026-10-22: "spacing + needs search"): one
/// model offered by several providers, each its own row.
const openCode: ModelPickerProps["catalog"] = [
  {
    id: "opencode",
    name: "OpenCode",
    models: [
      { id: "opencode/deepseek-v4-pro", name: "DeepSeek V4 Pro [New]" },
      { id: "opencode/deepseek-v4.1-flash", name: "DeepSeek V4.1 Flash" },
      { id: "openrouter/deepseek/deepseek-v4-pro", name: "OpenRouter/DeepSeek V4 Pro" },
      { id: "openrouter/deepseek/deepseek-v4.1-flash", name: "OpenRouter/DeepSeek V4.1 Flash" },
      { id: "openrouter/deepseek/deepseek-chat", name: "OpenRouter/DeepSeek Chat" },
      { id: "deepseek/deepseek-v4-pro", name: "DeepSeek/DeepSeek V4 Pro" },
      { id: "deepseek/deepseek-chat", name: "DeepSeek/DeepSeek Chat" },
      { id: "deepseek/deepseek-reasoner", name: "DeepSeek/DeepSeek Reasoner" },
      { id: "groq/deepseek-r2-distill", name: "Groq/DeepSeek R2 Distill" },
      { id: "anthropic/claude-sonnet-5-5", name: "Anthropic/Claude Sonnet 5.5" },
      { id: "openai/gpt-6.1-sol", name: "OpenAI/GPT-6.1-Sol" },
      { id: "zai/glm-5.3", name: "Z.ai/GLM 5.3" },
    ],
  },
];

const openCodeChat: ModelPickerProps = {
  ...quick,
  catalog: openCode,
  harness: "opencode",
  model: "opencode/deepseek-v4-pro",
  label: "DeepSeek V4 Pro",
  harnessFixed: true,
};

/// Harness menus have no fixed count. These fixture lists are supplied by the harness; an old
/// running or recent model stays under Legacy models rather than changing its menu.
const relevantFew: ModelPickerProps = {
  ...base,
  catalog: [
    {
      id: "small-harness",
      name: "Small harness",
      top: ["swift", "careful"],
      models: [
        { id: "swift", name: "Swift" },
        { id: "careful", name: "Careful" },
        { id: "legacy", name: "Legacy" },
      ],
    },
  ],
  harness: "small-harness",
  model: "swift",
  label: "Swift",
  quick: {},
};
const relevantMany: ModelPickerProps = {
  ...base,
  catalog: [
    {
      id: "many-models",
      name: "Many models",
      top: ["model-0", "model-1", "model-2", "model-3", "model-4", "model-5"],
      models: [
        "Fast",
        "Balanced",
        "Reasoning",
        "Vision",
        "Small",
        "Code",
        "Older fast",
        "Older balanced",
        "Legacy",
      ].map((name, index) => ({ id: `model-${index}`, name })),
    },
  ],
  harness: "many-models",
  model: "model-7",
  label: "Older balanced",
  quick: {},
  recents: [{ harness: "many-models", model: "model-8" }],
};

// Actual live-probe menu order observed 2026-10-27. This account's Codex menu still offers
// older releases: preserve the harness's picker rather than inventing models the account lacks.
const reportedMenu = (id: string, name: string, entries: [string, string][]): ModelPickerProps => ({
  ...base,
  harness: id,
  model: entries[0]![0],
  label: entries[0]![1],
  quick: {},
  catalog: [
    {
      id,
      name,
      top: entries.map(([model]) => model),
      models: [...entries.map(([model, label]) => ({ id: model, name: label })), { id: "legacy", name: "Legacy" }],
    },
  ],
});
const reportedClaude = reportedMenu("claude", "Claude Code", [
  ["opus", "Opus 5.5"],
  ["fable", "Fable 5.1"],
  ["sonnet", "Sonnet 5.5"],
  ["haiku", "Haiku 5.5"],
]);
const reportedCodex = reportedMenu("codex", "Codex", [
  ["gpt-6.1-sol", "GPT-6.1-Sol"],
  ["gpt-6-astra", "GPT-6-Astra"],
  ["gpt-6-sol", "GPT-6-Sol"],
  ["gpt-6-luna", "GPT-6-Luna"],
  ["gpt-5.6-sol", "GPT-5.6-Sol"],
  ["gpt-5.6-terra", "GPT-5.6-Terra"],
  ["gpt-5.6-luna", "GPT-5.6-Luna"],
  ["gpt-5.5", "GPT-5.5"],
]);

/// The search field's versions (Lawrence 2026-10-22: "spacing + needs search"): `always` ships.
const searchLook = (props: ModelPickerProps, searchField: "always" | "typed" | "long"): ModelPickerProps => ({
  ...props,
  quick: { ...props.quick, searchField },
});

/// A started Codex chat with no rail: the compact list menu the codex-app profile opens.
const codexChat: ModelPickerProps = {
  ...quick,
  catalog,
  harness: "codex",
  model: "gpt-6.1-sol",
  label: "GPT-6.1-Sol",
  harnessFixed: true,
};
/// The same chat under the codex-app profile, which draws no Account row (modelMenu.accountRow false).
const { account: _codexAccount, ...codexAppQuick } = codexChat.quick ?? {};
const codexAppChat: ModelPickerProps = { ...codexChat, quick: codexAppQuick };

const searchField = { selector: ".acpmux-quick-search input" };
/// A search in the list menu (a chat with no rail).
const typeQuickSearch =
  (text: string): Play =>
  async (ctx) => {
    await openQuick(ctx);
    await ctx.waitFor(() => ctx.document.querySelector(searchField.selector) !== null);
    await ctx.type(text, searchField);
    await ctx.waitFor(
      () =>
        ctx.document.querySelector<HTMLInputElement>(searchField.selector)?.value === text &&
        ctx.document.querySelector(".acpmux-quick-found, .acpmux-quick-note") !== null,
    );
  };

const colsField = { selector: ".acpmux-cols-search input" };
/// A search in the columns: the matches under their harness's name, or a note when none match.
const typeSearch =
  (text: string): Play =>
  async (ctx) => {
    await openColumns(ctx);
    await ctx.type(text, colsField);
    await ctx.waitFor(
      () =>
        ctx.document.querySelector<HTMLInputElement>(colsField.selector)?.value === text &&
        ctx.document.querySelector(".acpmux-cols-group, .acpmux-cols-note") !== null,
    );
  };

/// Lawrence's machine (via Leo 2026-10-28: "lawrence says search feels confusing here in the model
/// picker"), searched for "sol 6.1", in each search look: `harness` ships.
const solSearch = (searchGroups: "harness" | "flat", placement?: "left" | "top"): ModelPickerProps => ({
  ...quick,
  catalog: SOL_SEARCH_CATALOG,
  quick: { ...quick.quick, searchGroups, ...(placement ? { harnessPlacement: placement } : {}) },
});

export default componentEntry<GalleryProps>({
  id: "agent-pane.model-picker",
  title: "Model picker",
  area: "Agent pane",
  pane: true,
  height: 560,
  widths: { narrow: 360, normal: 560, wide: 760 },
  anchors: [{ selector: ".acpmux-model" }],
  covers: [
    "agent-session/acpmux/ModelPicker.tsx#ModelPicker",
    "agent-session/acpmux/QuickModelMenu.tsx#QuickModelMenu",
    "agent-session/acpmux/QuickModelColumns.tsx#QuickModelColumns",
    "ui/ScrollArea.tsx#ScrollArea",
  ],
  styles: () => Promise.all([import("./styles.css"), import("./modelPicker.css"), import("./composerControls.css")]),
  load: () =>
    import("./ModelPicker").then(
      ({ ModelPicker }) =>
        ({ update: offer, harnessUpdates, cloud, ...props }: GalleryProps) => (
          <UpdateOfferContext.Provider value={offer}>
            <HarnessUpdatesContext.Provider value={harnessUpdates}>
              <CloudServedContext.Provider value={cloud && { ...cloud, openSettings: () => undefined }}>
                <ModelPicker {...props} />
              </CloudServedContext.Provider>
            </HarnessUpdatesContext.Provider>
          </UpdateOfferContext.Provider>
        ),
    ),
  variants: {
    "reasoning-column": { props: { ...quick, reasoningMenu: "column", detail: "Medium" }, play: openPicker },
    "separate-reasoning": { props: { ...quick, reasoningMenu: "separate", detail: "Medium" }, play: openPicker },
    "model-only": { props: { ...curated, reasoningMenu: "column" }, play: openPicker },
    "cloud-partially-set-up": { props: { ...cloudPicker, cloud: partiallySetUp }, play: openColumns },
    "cloud-needs-connection": {
      props: { ...cloudPicker, cloud: cloudState({ claude: false, codex: false }) },
      play: openCloudConnection,
    },
    "cloud-runs-soon": {
      props: { ...cloudPicker, cloud: partiallySetUp, harness: "gemini", model: localModel.id },
      play: async (ctx) => {
        await openCloudConnection(ctx);
        await ctx.waitFor(() => ctx.document.querySelector("[data-cloud-coming-soon]"));
      },
    },
    "cloud-setup-unknown": { props: { ...cloudPicker, cloud: {} }, play: openColumns },
    "this-mac-models": { props: cloudPicker, play: openColumns },
    "cloud-disconnected-current": {
      props: {
        ...cloudPicker,
        cloud: partiallySetUp,
        harness: "codex",
        model: "gpt-6.1-sol",
        label: "GPT-6.1-Sol",
      },
      play: openCloudConnection,
    },
    "cloud-full-models": {
      props: { ...cloudPicker, quick: undefined, cloud: partiallySetUp },
      play: async (ctx) => {
        await ctx.click({ selector: MODEL_PICKER });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-mp [data-key^='model:']"));
      },
    },
    "cloud-full-needs-connection": {
      props: {
        ...cloudPicker,
        quick: undefined,
        cloud: partiallySetUp,
        harness: "codex",
        model: "gpt-6.1-sol",
        label: "GPT-6.1-Sol",
      },
      play: async (ctx) => {
        await ctx.click({ selector: MODEL_PICKER });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-mp-login"));
      },
    },
    idle: {
      props: { ...base, catalogRefresh: refresh("idle", "2026-10-07T10:00:00Z") },
      play: async (ctx) => {
        await ctx.click({ role: "button", name: "Model" });
        await ctx.click({ role: "button", name: "Refresh models" });
      },
    },
    fetching: { props: { ...base, catalogRefresh: refresh("fetching", "2026-10-07T10:00:00Z") } },
    updated: { props: { ...base, catalogRefresh: refresh("updated", "2026-10-07T12:30:00Z") } },
    error: { props: { ...base, catalogRefresh: refresh("error", "2026-10-07T10:00:00Z") } },
    // An agent that has reported no models yet: the list says so and points at Refresh models.
    empty: {
      props: {
        ...base,
        catalog: catalog.map((entry) => (entry.id === "claude" ? { ...entry, models: [] } : entry)),
        model: undefined,
        label: "Claude Code",
        catalogRefresh: refresh("idle", "2026-10-07T10:00:00Z"),
      },
      // An empty list never collapses the menu to its search field (Lawrence 2026-10-13).
      play: async (ctx) => {
        await ctx.click({ role: "button", name: "Model" });
        await ctx.waitFor(() => {
          const menu = ctx.document.querySelector<HTMLElement>(".acpmux-mp");
          return !!menu && menu.style.visibility === "visible" && menu.getBoundingClientRect().height >= 219;
        });
      },
    },
    curated: { props: curated, play: openModels },
    // Explicit harness order wins over the scrambled catalog and the current family.
    "family-recommendations-claude": {
      props: familyRecommendationsClaude,
      play: recommendationPlay(
        ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-fable-5-1"],
        ["claude-opus-4-6", "claude-haiku-4-5"],
      ),
    },
    "family-recommendations-codex": {
      props: familyRecommendationsCodex,
      play: recommendationPlay(["gpt-6.1-sol", "gpt-6.1-terra", "gpt-6.1-luna", "gpt-6-astra"], ["gpt-6-sol"]),
    },
    "live-list-new-release": {
      props: liveFable52,
      play: recommendationPlay(
        ["claude-opus-5-5", "claude-fable-5-2", "claude-sonnet-5-5", "claude-haiku-5-5"],
        ["claude-fable-5-1", "claude-fable-5", "claude-opus-5", "claude-sonnet-5", "claude-opus-4-8"],
      ),
    },
    // Without top, keep each family's newest release in source order, then older versions newest-first.
    "family-recommendations-claude-fallback": {
      props: { ...familyRecommendationsClaude, catalog: fallbackRecommendationCatalog },
      play: recommendationPlay(
        ["claude-fable-5-1", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-opus-5-5"],
        ["claude-opus-4-6", "claude-haiku-4-5"],
      ),
    },
    "family-recommendations-codex-fallback": {
      props: { ...familyRecommendationsCodex, catalog: fallbackRecommendationCatalog },
      play: recommendationPlay(["gpt-6-astra", "gpt-6.1-luna", "gpt-6.1-terra", "gpt-6.1-sol"], ["gpt-6-sol"]),
    },
    // A Codex chat with a message (Leo 2026-10-19): its harness is fixed, so the menu is search,
    // Codex's models and More models, with no harness rail and no Add harness….
    "started-chat": {
      props: {
        ...curated,
        harness: "codex",
        model: "gpt-6.1-sol",
        label: "GPT-6.1 Sol",
        harnessFixed: true,
        onAddAgent: () => undefined,
      },
      play: openModels,
    },
    // The same chat on the compact menu: Codex's numbered models with no rail.
    "started-chat-quick-menu": {
      props: {
        ...quick,
        harness: "codex",
        model: "gpt-6.1-sol",
        label: "GPT-6.1 Sol",
        harnessFixed: true,
        onAddAgent: () => undefined,
      },
      play: openQuick,
    },
    // A Codex model held for the next message: the chip names it with the fork mark, and the menu
    // opens on the Codex tab with the held row checked and its effort shown. Shipped look (`glyph`).
    "started-chat-held": { props: startedHeld("glyph"), play: openColumns },
    // The "used here" mark's versions, each on the chat's own tab beside the held Codex pick, the
    // rail listing every harness the chat can fork to (Leo 2026-11-06: "Everybody wants to see the
    // models").
    // C, shipped: the undo glyph after the running model, a hairline ring on its tab; hovering
    // the glyph says "In this chat".
    "started-chat-used-glyph": { props: startedHeld("glyph"), play: openOwnTab },
    // A: a dot after the running model's name and on its tab.
    "started-chat-used-dot": { props: startedHeld("dot"), play: openOwnTab },
    // B: "In this chat" after the running model's name; its tab a dot in the corner.
    "started-chat-used-caption": { props: startedHeld("caption"), play: openOwnTab },
    // D, shipped with nothing held (Leo 2026-11-09, relaying Lucas: "What's this new clock icon?"):
    // the chat's own tab with only the running row's check, no mark beside it and no ring.
    "started-chat-used-none": { props: startedFork, play: openColumns },
    // The full picker with the same hold: the rail's Claude tab carries the ring, Codex's row the check.
    "started-chat-held-full": {
      props: { ...startedHeld("glyph"), quick: undefined },
      play: async (ctx) => {
        await ctx.click({ role: "button", name: "Model" });
        await ctx.waitFor(() => ctx.document.querySelector('.acpmux-mp-harness[data-used="glyph"]') !== null);
      },
    },
    // Its account card lists the signed-in routes, separate from named launch harnesses.
    "started-chat-accounts": { props: startedFork, play: openAccountCard("Anthropic API key") },
    // The account card on a chat whose sign-in acpmux reports (cmux#63167): a strip above the lists.
    "quick-menu-reported-sign-in": { props: reportedSignIn, play: openSignInCard },
    // The same card on a Google sign-in (Antigravity, Gemini CLI): the email and its initial.
    "quick-menu-google-sign-in": { props: googleSignIn, play: openGoogleSignInCard },
    // Antigravity with multiple isolated Google accounts and inline Add account CTA (zero crossed streams).
    "antigravity-multi-account": { props: antigravityMultiAccount, play: openAntigravityMultiAccount },
    // The columns as the model button opens them, and the same on a short harness list.
    "quick-menu": { props: quick, play: openColumns },
    // Lawrence 2026-11-19 (clip 3.37.01 PM): "why does the model disappear briefly". "opus 5.5 m" is
    // "medium" half typed: the list keeps Opus 5.5 instead of flashing No matching models.
    "search-half-typed-effort": {
      props: quick,
      play: async (ctx) => {
        await openColumns(ctx);
        await ctx.type("opus 5.5 m", { selector: ".acpmux-cols-search input[type=search]" });
        await ctx.waitFor(() => {
          const list = ctx.document.querySelector(".acpmux-cols [role=listbox]");
          if (list?.querySelector(".acpmux-cols-note")) throw new Error("a half-typed effort word emptied the list");
          return list?.querySelector("[role=option]");
        });
      },
    },
    "relevant-few": { props: relevantFew, play: openColumns },
    "relevant-many": { props: relevantMany, play: openColumns },
    "reported-claude-menu": { props: reportedClaude, play: openColumns },
    "reported-codex-menu": { props: reportedCodex, play: openColumns },
    "long-model-name": {
      props: {
        ...reportedCodex,
        catalog: [
          {
            ...reportedCodex.catalog[0]!,
            top: ["long-name", ...(reportedCodex.catalog[0]!.top ?? [])],
            models: [
              { id: "long-name", name: "A model with a very long name that must stay inside the model column" },
              ...reportedCodex.catalog[0]!.models,
            ],
          },
        ],
      },
      play: openColumns,
    },
    // OpenCode's provider-prefixed names are the longest of any harness: the menu opens on Claude Code
    // already as wide as the longest of them, and keeps that width on every tab (Lucas 2026-11-10).
    "quick-menu-widest-name": {
      props: { ...quick, catalog: [...quick.catalog, ...openCode] },
      play: openColumns,
      note: "Fit width (ships): as wide as the longest name of every tab, up to 40em; each name on one line. At the narrow width the window caps it and a longer name wraps.",
    },
    // A width the person dragged to, narrower than OpenCode's longest names: they wrap onto a second
    // line instead of ending in an ellipsis (Lawrence 2026-11-05: "cant see full model name").
    "quick-menu-dragged-narrow": {
      props: { ...quick, catalog: [...quick.catalog, ...openCode] },
      play: (ctx) => openOpenCodeAt(ctx, 318),
      note: "Dragged to the narrowest (318px, ships): a name longer than the column wraps; nothing is clipped.",
    },
    "quick-menu-dragged-narrow-ellipsis": {
      props: { ...quick, catalog: [...quick.catalog, ...openCode] },
      play: async (ctx) => {
        await openOpenCodeAt(ctx, 318);
        for (const name of ctx.document.querySelectorAll<HTMLElement>(".acpmux-cols-body .acpmux-cols-name"))
          Object.assign(name.style, { whiteSpace: "nowrap", overflow: "hidden", textOverflow: "ellipsis" });
      },
      note: "Not shipped: the same width with #40103's ellipsis, where a long name's end is cut.",
    },
    // A short window with many accounts (Lawrence: "model picker too tall"): the account card
    // stays inside the window and its list scrolls to the final row.
    "quick-menu-many-profiles": {
      props: { ...manyProfiles, update },
      height: 360,
      play: openAccountCard("Claude account 48"),
    },
    // An agent CLI update on offer: a quiet footer below the columns.
    "quick-update-offer": { props: { ...quick, update }, play: openColumns },
    // Harness updates available under the columns (Lawrence 2026-11-23, msg 48182: "spacing here is
    // bad"): one menu row, its mark on the rows' inset, its Update as far from the divider, the
    // bottom and the end as a row highlight is from the popup's edges.
    "quick-harness-update": { props: { ...quick, harnessUpdates: oneHarnessUpdate }, play: openColumns },
    // The same footer on a started chat's menu, which has no rail.
    "started-chat-update-offer": {
      props: {
        ...quick,
        harness: "codex",
        model: "gpt-6.1-sol",
        label: "GPT-6.1 Sol",
        harnessFixed: true,
        update,
      },
      play: openQuick,
    },
    // The columns have no slider: the opt-in `slider` effort shows as the same level rows.
    "quick-menu-slider": {
      note: "The opt-in slider effort: the columns show its levels as rows, as without it.",
      props: quickSlider,
      play: async (ctx) => {
        await openColumns(ctx);
        await ctx.waitFor(() => ctx.document.querySelector('.acpmux-cols-tune [role=radio][aria-checked="true"]'));
      },
    },
    // A new chat with a named alternate launch harness and separate account routes.
    "quick-menu-accounts": {
      props: { ...quick, catalog: startedFork.catalog, onHarness: () => undefined },
      play: openAccountCard("Claude (work)"),
    },
    // The rail's Codex tab: Codex's models in place; the avatar shows Codex's account.
    "quick-menu-rail": {
      props: quick,
      play: async (ctx) => {
        await openColumns(ctx);
        await ctx.click({ selector: '.acpmux-cols-tab[aria-label="Codex"]' });
        await ctx.waitFor(
          () => ctx.document.querySelector('.acpmux-cols-tab[aria-label="Codex"][aria-selected="true"]') !== null,
        );
      },
    },
    // A rail with more harnesses than fit: it scrolls by wheel or trackpad and draws no scrollbar
    // (Lucas 2026-11-22: "remove this scrollbar when hovering over it").
    "quick-menu-rail-overflow": { props: { ...quick, catalog: manyHarnesses }, play: openColumns },
    // Search, version A (ships): a search field heads the list and has the keyboard as the menu
    // opens, so the menu says it can search (Lawrence: "needs search").
    "quick-search-field": {
      note: "Search version A (ships): the field heads the columns and has the keyboard when the menu opens.",
      props: searchLook(quick, "always"),
      play: openColumns,
    },
    "quick-search-field-typed": {
      note: "Search version A, typed: the full picker's matching, an effort word included; Enter lands the first row with it.",
      props: searchLook(quick, "always"),
      play: typeSearch("opus high"),
    },
    // A level and a mode typed with the model (user report 2026-12-06: "'neon xhigh' and 'opus ultracode' fail
    // to match the proper ones"): Claude Code's Opus 5.5 leads with Ultracode lit, ahead of a router's Opus
    // that lists no levels.
    "quick-search-level-mode": {
      note: "A typed level or mode: the harness whose catalog lists it leads, and Enter lands it (opus ultracode).",
      props: { ...searchLook(quick, "always"), catalog: levelModeCatalog },
      play: typeSearch("opus ultracode"),
    },
    "quick-search-field-opencode": {
      note: "Search version A on Lawrence's OpenCode chat (no rail, the list menu): typing narrows its long provider list.",
      props: searchLook(openCodeChat, "always"),
      play: typeQuickSearch("deepseek v4"),
    },
    // Versions B and C apply to the list menu only: the columns always show their field.
    "quick-search-typed-only": {
      note: "Search version B: the columns ignore it and show their field, as version A.",
      props: searchLook(quick, "typed"),
      play: openColumns,
    },
    "quick-search-typed-only-typing": {
      note: "Search version B after typing: the field has the keyboard, so the query types into it.",
      props: searchLook(quick, "typed"),
      play: async (ctx) => {
        await openColumns(ctx);
        await ctx.press("s");
        await ctx.type("on", colsField);
        await ctx.waitFor(
          () =>
            ctx.document.querySelector<HTMLInputElement>(colsField.selector)?.value === "son" &&
            ctx.document.querySelector(".acpmux-cols-group, .acpmux-cols-note") !== null,
        );
      },
    },
    // Version C: a field only on a long list (more than eight models), else as B.
    "quick-search-long-list": {
      note: "Search version C: OpenCode's twelve models get a field.",
      props: searchLook(openCodeChat, "long"),
      play: openQuick,
    },
    "quick-search-long-short-list": {
      note: "Search version C: a short model list gets none, so the same menu changes shape by harness.",
      props: searchLook({ ...quick, catalog, harnessFixed: true }, "long"),
      play: openQuick,
    },
    // The codex-app profile's model menu (customize-app-profiles): a started Codex chat's list
    // menu before (every profile's default: the field heads the list, an Account row) and after
    // (agentPane.display.modelMenu.searchField "typed", modelMenu.accountRow false).
    "codex-app-menu-default": {
      note: "Every profile's default list menu on a Codex chat: search field on top and an Account row.",
      props: searchLook(codexChat, "always"),
      play: openQuick,
    },
    "codex-app-menu": {
      note: "The codex-app profile: no search field until you type, and no Account row.",
      props: searchLook(codexAppChat, "typed"),
      play: openQuick,
    },
    // Typing filters every harness's models in place, under each harness's name.
    "quick-menu-filter": { props: quick, play: typeSearch("son") },
    // The search looks for Lawrence's "sol 6.1" (via Leo 2026-10-28). The columns always group by harness.
    "search-grouped": { props: solSearch("harness"), play: typeSearch(SOL_SEARCH_QUERY) },
    "search-grouped-top-rail": { props: solSearch("harness", "top"), play: typeSearch(SOL_SEARCH_QUERY) },
    "search-flat": { props: solSearch("flat"), play: typeSearch(SOL_SEARCH_QUERY) },
    // Lawrence's "fable" search (2026-12-03): each harness lists a line's bigger versions first.
    "search-fable": {
      note: 'Searching "fable": Fable 5.2, 5.1, 5 under each harness, newest first.',
      props: { ...quick, catalog: FABLE_SEARCH_CATALOG },
      play: typeSearch(FABLE_SEARCH_QUERY),
    },
    // A search that finds nothing says what to do next.
    "search-empty": { props: solSearch("harness"), play: typeSearch("sol 9.9") },
    "more-models": {
      props: curated,
      play: async (ctx) => {
        await openModels(ctx);
        await ctx.click({ selector: ".acpmux-mp-older" });
      },
    },
    // Narrow horizontal strip variants: the harness families keep even gaps and whole-item
    // snapping at both ends for the small, medium and crowded catalogs Leo asked to compare.
    "strip-3-harnesses": {
      note: "Horizontal strip, 3 harness families: all items fit without a scroll.",
      props: { ...base, catalog: manyHarnesses.slice(0, 3) },
      play: openPicker,
    },
    "strip-8-harnesses": {
      note: "Horizontal strip, 8 harness families: whole-item snapping with an edge fade.",
      props: { ...base, catalog: manyHarnesses.slice(0, 8) },
      play: openPicker,
    },
    "strip-15-harnesses": {
      note: "Horizontal strip, 15 harness families: whole-item snapping with an edge fade.",
      props: { ...base, catalog: manyHarnesses.slice(0, 15) },
      play: openPicker,
    },
    // Many installed agents on a tall stage: the menu is capped and the harness rail scrolls.
    "many-harnesses": {
      props: { ...base, catalog: manyHarnesses },
      height: 1000,
      play: manyHarnessesVisible,
    },
    // The agent CLI is outdated: no dot on the chip (Leo 2026-10-21), and Update and Skip This Version in the
    // picker, never a banner over the chat (hq#2569 #12).
    "update-offer": {
      props: { ...base, update },
      play: async (ctx) => {
        await ctx.click({ role: "button", name: "Model" });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-mp-update") !== null);
      },
    },
    "numeric-search": {
      props: { ...base },
      play: numericSearch,
    },
    // Codex is signed out on this Mac (cx-ae9eb): its rail tab dims, and its list offers Log In in
    // place of models, so a pick never starts a chat that fails its first turn.
    "signed-out": {
      props: { ...base, signedOut: { codex: "codex login" }, onLogIn: () => undefined },
      play: async (ctx) => {
        await ctx.click({ role: "button", name: "Model" });
        await ctx.click({ selector: ".acpmux-mp-harness[data-signed-out]" });
        await ctx.waitFor(() => ctx.document.querySelector(".acpmux-mp-login") !== null);
      },
    },
    // acpmux's discovered `cmux` profile (Claude Code on the cmux model router) is Claude's
    // automatic fallback, marked `pickerHidden`: the rail shows Claude Code and Codex only, no
    // "Cmux" (user 2026-10-28). The catalog comes from the daemon's reply shapes.
    "router-fallback-hidden": {
      props: {
        ...base,
        catalog: mergeModelCatalog(
          {
            defaultHarness: "claude",
            harnesses: {
              claude: { family: "claude", kind: "claude-stdio" },
              cmux: { family: "claude", kind: "claude-stdio", pickerHidden: true },
              codex: { family: "codex", kind: "acp" },
            },
          },
          {
            harnesses: [
              { harness: "claude", models: catalog[0]!.models },
              {
                harness: "cmux",
                pickerHidden: true,
                models: [
                  { id: "deepseek/deepseek-v4-flash", name: "DeepSeek V4 Flash" },
                  { id: "qwen/qwen3.7-flash", name: "Qwen3.7 Flash" },
                  { id: "z-ai/glm-5.3", name: "GLM-5.3" },
                ],
              },
              { harness: "codex", models: catalog[1]!.models },
            ],
          },
        ),
        harness: "claude",
        model: "claude-opus-5-5",
        label: "Opus 5.5",
      },
      play: openPicker,
    },
    // A folder profile is a machine choice, not a harness: it remains the selected model source,
    // while the rail contains only Claude/Codex harnesses.
    "profile-without-mark": {
      props: {
        ...base,
        catalog: [
          {
            id: "vercel-ai-gateway",
            name: "Vercel AI Gateway",
            icon: "/icons/vercel-ai-gateway.svg",
            folder: { folder: "/Users/me/app", state: "enabled" },
            models: [{ id: "apex", name: "Apex" }],
          },
          ...catalog,
        ],
        harness: "vercel-ai-gateway",
        model: "apex",
        label: "Apex",
      },
      play: async (ctx) => {
        await ctx.click({ role: "button", name: "Model" });
        await ctx.waitFor(() =>
          [...ctx.document.querySelectorAll<HTMLElement>(".acpmux-mp-harness")].every(
            (tab) => tab.getAttribute("title")?.split(" · ")[0] !== "Vercel AI Gateway",
          ),
        );
      },
    },
  },
});
