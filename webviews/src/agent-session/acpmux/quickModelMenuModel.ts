import { type SessionAuth } from "./sessionAuth";
import type { HarnessUpdates } from "./harnessUpdateList";
import { useEffect, useRef, useState } from "react";
import { agentBrand, hasAgentMark } from "../shared/AgentMark";
import { AGENT_BRANDS } from "../shared/agentBrands.generated";
import { agentKey } from "../shared/agentKey";
import type { ChatAccountList, ChatAccounts } from "./chatAccounts";
import { type Choice } from "./composerPickerModel";
import { type ReasoningSliderStyle, type HarnessPlacement } from "./composerSettings";
import { harnessIcon } from "../shared/harnessIcons";
import type { ClaudeConnectRowProps } from "./claudeConnect";

/// The model button's menu (Leo 2026-10-20: every composer's one model control): the harness's top
/// models, numbered, then Effort, More models, Account submenus, then Fast mode.
export type QuickMenu = {
  models: readonly Omit<QuickModel, "family">[];
  current?: string;
  onModel(id: string): void;
  onModelEffort?(id: string, effort: string): void;
  /** Opt in to inline model/effort segments; default keeps the Effort submenu. */
  inlineEffort?: boolean;
  /// A model's effort is a vertical side dropdown at the row's trailing edge (Leo 2026-10-30: "we dont like horizontal text for effort. just make it vertical. hell,
  /// why not do a vertical slider?"). `list` (default): levels one per line, recommended one named; `plain`: levels alone;
  /// `slider`: vertical slider from Low to the model's highest.
  effortLook?: EffortLook;
  /// Reasoning levels; absent when the model offers no choice.
  effort?: {
    levels: Choice[];
    current?: string;
    onPick(value: string): void;
    /// Opt-in stepped slider; the Effort submenu is the default.
    slider?: boolean;
    sliderStyle?: ReasoningSliderStyle;
  };
  /// The chat's accounts (acpmux routes); absent with no session yet or off this Mac.
  account?: { sessionId: string; accounts: ChatAccounts };
  /// How the agent signs in per acpmux (session `authSource`, as `/status`): "SR2 account pool (sr2 claude)".
  /// The Account row and card show it while no route is bound, instead of a "CLI login" the harness may lack
  /// (cmux#63167). Absent when acpmux reports none.
  signIn?: string;
  /// The harness picks its own model (the Chief, `picksOwnModel`): the menu says so instead of a model
  /// list, with no More models, refresh or account.
  ownModel?: boolean;
  /// Account presentation alternatives for the gallery; compact submenu is default. All but inline list
  /// Cmux routers under a Provider heading.
  routeLayout?: "submenu" | "inline" | "grouped";
  /// Menu width for gallery versions; `fit` is default (Leo 2026-11-01: "i
  /// also don't like the way this composer has so much space between stuff surely we can get more
  /// compact horizontally" / "see claude code has that"). `fit`: as wide as the open tab's rows, effort column as wide as a level name.
  /// `stable`: widest rows of any tab. `snug`: `stable`, tighter columns, lower floor. These keep their widest width while open (#25796).
  /// `wide`: fixed 480px menu, 112px effort column.
  widthLook?: "fit" | "stable" | "snug" | "wide";
  /// Auth for the selected session/route only, as acpmux last verified it.
  auth?: { verdict: SessionAuth; onLogin?(): void; onRefresh?(): void };
  /// A picked model's harness being set up (harnessSetup.ts): a strip over the lists shows status
  /// (`busy`: spinner), the last installer line and actions (Sign In, Try Again, Cancel), on any tab or search.
  setup?: QuickSetup;
  /// Fast mode: the menu's last checkbox row. Absent where the running model has none.
  fast?: { checked: boolean; onChange(on: boolean): void };
  /// The rail beside the list: Starred (when any), then each harness. Without it the menu lists
  /// `models` alone and More models opens the full picker.
  families?: QuickFamilies;
  /// The agent CLI has an update (hq#2569 #12): a quiet footer under the list starts it.
  update?: { text: string; run(): void };
  /// Every agent CLI here with an update, the chat's first (harnessUpdateList.ts): replaces `update` as Harness updates available.
  updates?: HarnessUpdates;
  /// Search (Lawrence 2026-10-22: "spacing + needs search"): models a typed query finds, using the full picker's
  /// matching (`searchModels`); picking one lands the query's effort and fast mode. Without it typing opens the full picker.
  search?: {
    find(query: string): QuickModel[];
    /// Lands `model`; true when the pick instead sets its harness up, with progress shown in the columns menu, which stays open (QuickModelColumns.tsx).
    pick(model: QuickModel): boolean | void;
  };
  /// When the search field shows (gallery): `always` (default), `typed` (once a key is typed), `long` (list over LONG_LIST models, or once typed).
  searchField?: QuickSearchField;
  /// How a multi-provider model offers them (gallery; Lawrence 2026-10-22, OpenCode's DeepSeek rows):
  /// `row` (default) one row plus a Provider row for the running one, `submenu` a provider submenu, `expanded` providers listed under its name.
  providers?: QuickProviderLook;
  /// How a railed search lists matches (gallery; Lawrence, via Leo 2026-10-28:
  /// "search feels confusing here in the model picker"): `harness` (default) groups under harness names, keeping only those on the rail;
  /// `flat` one list, rows naming harness beside provider.
  searchGroups?: QuickSearchGroups;
  harnessPlacement?: HarnessPlacement;
};

export type QuickSearchGroups = "harness" | "flat";

/// How a model's effort dropdown draws levels (`QuickMenu.effortLook`).
export type EffortLook = "list" | "plain" | "slider";

/// Whether a rail tab draws its harness's own symbol: an AgentMark mark, never a monogram.
export function symbolOf(family: { mark?: string }): boolean {
  const mark = family.mark;
  if (!mark || !hasAgentMark(mark)) return false;
  // As AgentMark: a harness's own icon beats its brand, but a glyph draws the brand's mark, so a glyph with no brand draws nothing and the tab needs its name.
  const own = harnessIcon(mark);
  if (own && (own.source === "profile" || !agentBrand(mark)) && own.kind !== "glyph") return own.kind !== "monogram";
  return !!agentBrand(mark);
}

/// A harness without its own symbol draws its name's first letter as a mark, so every symbols-row tab is a mark.
export function initialOf(name: string): string {
  return (name.match(/\p{L}|\p{N}/u)?.[0] ?? "?").toLocaleUpperCase();
}

export type QuickSearchField = "always" | "typed" | "long";

export type QuickProviderLook = "row" | "submenu" | "expanded";

/// A model row of any harness; `family` is its rail tab. A searched row names provider, effort and fast mode in `hint` and lands
/// `effort`/`fast` when picked. A multi-provider model is one row (modelVariants.ts) landing its own `id`; `offers` holds each
/// provider's row; `tag` is a name note ("New").
export type QuickModel = {
  id: string;
  name: string;
  family: string;
  disabled?: boolean;
  /// A searched row's harness name: its matches' heading (or its detail with no rail).
  harness?: string;
  hint?: string;
  effort?: string;
  /** Levels advertised for this model; [] means no reasoning control. */
  efforts?: readonly string[];
  /** The catalog's recommended level, named in the effort column before a pick. */
  defaultEffort?: string;
  fast?: boolean;
  /// The catalog says the model honors Fast mode: on another tab than the chat's own, Fast mode lands it with Fast on.
  canFast?: boolean;
  tag?: string;
  /// The provider the row lands, shown at its trailing edge.
  provider?: string;
  /// Search order of the row's family: 0 (unset) harness set up here, 1 a pick sets it up first (install or sign-in), 2 the feed's models until it runs.
  rank?: number;
  /// Why a pick sets the harness up first ("Not installed", "Signed out"); its search heading says so.
  setupNote?: string;
  offers?: (QuickModel & { provider: string })[];
};

/// Setup strip text and buttons (QuickMenuProps `setup`).
export type QuickSetup = {
  text: string;
  detail?: string;
  busy: boolean;
  actions: { label: string; run(): void }[];
};

/// A rail tab: its harness's top models (numbered), the rest under More models, or a `note` instead (signed-out harness).
/// `mark` is the AgentMark brand; without one the tab draws the name's initial.
export type QuickFamily = {
  id: string;
  name: string;
  mark?: string;
  starred?: boolean;
  models: QuickModel[];
  more: QuickModel[];
  note?: string;
  /** Shows the Cloud availability hint below the Connect row. */
  cloudSoon?: boolean;
  /** A Cloud family with no connection: models and levels draw muted, unpickable, as the local picker's, so the menu keeps its size;
   *  its Connect row (`logIn`) leads. */
  locked?: boolean;
  cloudReason?: string;
  /// Runs a signed-out harness's login (its Log In row).
  logIn?(): void;
  logInLabel?: string;
  /// Sets up a harness this machine lacks (Install… row).
  setUp?(): void;
  /// True when the harness is not installed on this machine (hidden from "Other accounts" when
  /// another installed route already serves the tab).
  notInstalled?: boolean;
  /// The Claude Connect row that leads the tab (ClaudeConnectRow.tsx), while no Claude connection
  /// serves Cloud.
  connect?: ClaudeConnectRowProps;
  /// A distinctly named launch configuration; choosing it changes the harness.
  launch?: boolean;
  /// The harness's probe failed (catalog entry unavailable): its catalog rows are stale, so a launch entry keeps its one-click tab.
  unavailable?: boolean;
  /// The acpmux family an account added from this tab serves ("claude", "codex", "opencode").
  accountFamily?: string;
  /// Offers Claude Code's Ultracode on a model running Extra High (acpmux's Claude Code backend, CLAUDE_STDIO_KIND): Effort lists it before a chat runs the model.
  ultracode?: boolean;
  /// The model family the entry runs ("claude", "openai"): one tab per family, each entry a route (transport, login, launch setup)
  /// chosen by the Account row (Leo 2026-10-31: "FUCKING HELL WHY DO YOU GUYS STILLLLLLLLLLLLLLLLLLLLLL SHOW THESE AS
  /// SEPARATE HARNESSES" / "THE FUCKING APP SERVER THE FUCKING SR" / "WHERE IS THE FUCKING
  /// ACCOUNTS"). Absent: its own family.
  group?: string;
};

/// The tab a rail entry sits under: its model family (`group`, else its mark's brand: Claude Code, claude-sr2 and work login are Claude;
/// Codex and its app server are OpenAI), or itself.
export const groupKey = (family: Pick<QuickFamily, "id" | "group" | "starred" | "mark">) => {
  if (family.starred) return family.id;
  if (family.group) return family.group;
  const brand = agentBrand(family.mark ?? family.id);
  return tabOfAgent(family.id) ?? brand ?? family.id;
};

/// Harnesses that run another brand's models as a route of that brand's tab: Antigravity is
/// Google's agent for Gemini models, so it is a route of the Gemini tab beside Gemini CLI, never a
/// second tab (Lucas 2026-11-25: "we should probably just have the gemini symbol"). Keyed by the
/// harness's agent (`agy`, `antigravity`, `antigravity-acp`), not its mark: both draw Gemini's.
const TAB_OF_AGENT: Readonly<Record<string, string>> = { antigravity: "gemini", agy: "gemini" };

const tabOfAgent = (id: string | undefined) => {
  const agent = agentKey(id);
  return agent && Object.hasOwn(TAB_OF_AGENT, agent) ? TAB_OF_AGENT[agent] : undefined;
};

/// The brand whose tab the harness `id` is a route of, when that is another product's
/// (Antigravity: Gemini). Its menu then lists only that brand's models there: agy also serves
/// Claude Opus and Sonnet and GPT-OSS, which are no Gemini models (Lucas 2026-11-25: "no bleeding
/// through other harnesses").
export function hostTabBrand(id: string | undefined): string | undefined {
  return tabOfAgent(id);
}

/// One symbols-row tab: a model family and its routes (transports, logins, launch setups), not a tab per route.
export type QuickTab = {
  key: string;
  name: string;
  routes: QuickFamily[];
  /// The rail mark for a tab of other products' routes: its brand's (Gemini mark even while Antigravity shows). Absent: the shown route's own.
  mark?: string;
};

/// The rail's tabs: one per model family, ordered by first route. Its name is the first route's without a launch "(suffix)".
export function familyTabs(list: readonly QuickFamily[]): QuickTab[] {
  const tabs = new Map<string, QuickTab>();
  for (const family of list) {
    const key = groupKey(family);
    const tab = tabs.get(key);
    if (tab) tab.routes.push(family);
    else tabs.set(key, { key, name: family.name, routes: [family] });
  }
  for (const tab of tabs.values()) {
    if (tab.routes.length > 1) {
      const lead = tab.routes.find((route) => !route.launch) ?? tab.routes[0]!;
      tab.name = lead.name.replace(/\s*\([^)]*\)\s*$/, "") || lead.name;
    }
    // Routes of different products, or one product's routes in another brand's tab (Antigravity alone), take the brand's name and mark.
    const brands = new Set(tab.routes.map((route) => agentBrand(route.mark ?? route.id)));
    if ((brands.size > 1 || !brands.has(tab.key as never)) && Object.hasOwn(AGENT_BRANDS, tab.key)) {
      tab.name = AGENT_BRANDS[tab.key as keyof typeof AGENT_BRANDS].name;
      tab.mark = tab.key;
    }
    // The Gemini tab shows as Antigravity, Google's current name for its agent (Lawrence
    // 2026-11-27: "let's call it antigravity"), under the Gemini mark (cmux#57125: "use the gemini
    // logo everywhere instead of the antigravity logo").
    if (tab.key === GEMINI_TAB) {
      tab.name = "Antigravity";
      tab.mark = GEMINI_TAB;
    }
  }
  return geminiUnderCodex([...tabs.values()]);
}

const GEMINI_TAB = "gemini";
/// Codex's tab: its harnesses draw the OpenAI mark.
const CODEX_TAB = "openai";

/// The default rail puts Gemini (Antigravity) directly under Codex, above GitHub Copilot, OpenCode
/// and the rest, whatever order the catalog and this machine's installs gave (cmux#57125: "lets
/// move gemini above github copilot and on top of opencode as well.. under codex"). A person's own
/// drag order (modelPickerOrder.ts) still wins over this.
function geminiUnderCodex(tabs: QuickTab[]): QuickTab[] {
  const gemini = tabs.findIndex((tab) => tab.key === GEMINI_TAB);
  if (gemini < 0 || !tabs.some((tab) => tab.key === CODEX_TAB)) return tabs;
  const [tab] = tabs.splice(gemini, 1);
  tabs.splice(tabs.findIndex((other) => other.key === CODEX_TAB) + 1, 0, tab!);
  return tabs;
}

/// The route a family's tab opens on: the chat's own when it runs this family and can start, else
/// the first that lists models and can start (Antigravity in the Gemini tab while Gemini CLI fails
/// its probe, not signed in), else the route the tab is named for while the chat's own is missing here
/// (Antigravity in the Antigravity tab when neither it nor Gemini CLI is installed), else the chat's own,
/// else the first.
export function leadRoute(tab: QuickTab, running: string | undefined): QuickFamily {
  const listsModels = (route: QuickFamily) =>
    !route.launch &&
    !route.note &&
    !route.unavailable &&
    [...route.models, ...route.more].some((model) => !model.disabled);
  // A tab that lists nothing says "<tab name> not installed" over its shown route's Install…, so that
  // route is the one the tab names: the Antigravity tab installed Gemini CLI, its first route (Leo
  // 2026-11-30: "it says gemini cli instead of antigravity cli").
  const runningRoute = tab.routes.find((route) => route.id === running);
  const named =
    !runningRoute || runningRoute.notInstalled
      ? tab.routes.find((route) => !route.launch && route.name === tab.name)
      : undefined;
  return (
    tab.routes.find((route) => route.id === running && !route.unavailable && !route.notInstalled) ??
    tab.routes.find(listsModels) ??
    named ??
    runningRoute ??
    tab.routes.find((route) => !route.launch && !route.note) ??
    tab.routes[0]!
  );
}

/// Sibling routes of `tab` that can be switched to beside `ownerId`: excludes uninstalled,
/// unavailable, and signed-out sibling routes, and legacy Gemini CLI (`gemini`) when Antigravity
/// is available in the same tab.
export function otherTabRoutes(tab: QuickTab | undefined, ownerId: string | undefined): QuickFamily[] {
  if (!tab || tab.routes.length <= 1) return [];
  const hasWorkingAntigravity =
    tab.key === GEMINI_TAB &&
    tab.routes.some(
      (route) => route.id !== "gemini" && !route.unavailable && !route.notInstalled && !route.setUp && !route.logIn,
    );
  return tab.routes.filter(
    (route) =>
      route.id !== ownerId &&
      !route.notInstalled &&
      !route.setUp &&
      !route.unavailable &&
      !route.logIn &&
      !(hasWorkingAntigravity && route.id === "gemini"),
  );
}

/// How the menus mark what a started chat ran, beside a held pick of another harness's model
/// (UsedMark): `glyph` ships; `dot` and `caption` are the gallery's other versions.
export type UsedLook = "glyph" | "dot" | "caption";

export type QuickFamilies = {
  list: QuickFamily[];
  /// The chat's harness: its tab opens first, and only it shows Effort and Account.
  current?: string;
  /// Lands `model`; true when the pick instead sets its harness up, as `search.pick`.
  onPick(model: QuickModel): boolean | void;
  /// Add harness…, the last item in the harness strip.
  onAddHarness?(): void;
  onLaunch?(id: string): void;
  /// A started chat's pick of another harness's model (or launch route, `id` absent), held as the next message's target (forkHold.ts):
  /// its row is checked, its tab opens first, columns show its `effort` and `fast`.
  held?: { family: string; id?: string; effort?: string; fast?: boolean };
  /// With another harness's model held: the chat's own tab and running model (and provider) carry the "used here" mark (UsedMark) in this look.
  /// Absent while nothing is held; the running row's check says it.
  used?: UsedLook;
  /// Starred models: each row's trailing star shows and toggles it (Starred tab lists them). Absent: no stars.
  stars?: { has(model: QuickModel): boolean; toggle(model: QuickModel): void };
};

/// Every model name the models column can show (each tab's models and Legacy ones, tag ("New") included), unique and sorted: the default
/// width fits the widest. Sorted so starring never remeasures the menu (Lucas 2026-11-28: an unstar changed the menu's size).
export function menuSizeNames(list: readonly QuickFamily[]): string[] {
  const names = list.flatMap((family) =>
    [...family.models, ...family.more].map((model) => (model.tag ? `${model.name}  ${model.tag}` : model.name)),
  );
  return [...new Set(names)].sort();
}

/// The tab a held pick of another harness opens on, when the rail lists it.
export function heldTab(families: QuickFamilies | undefined): string | undefined {
  const held = families?.held;
  return held && families.list.some((family) => family.id === held.family) ? held.family : undefined;
}

/// One harness family's search matches under its name, in rail order; `note` says a pick sets it up first ("Not installed").
/// Starred is never a group: starred models also sit under their harness.
export type QuickSearchGroup = { id: string; name: string; note?: string; rows: QuickModel[] };

export function searchGroups(
  found: readonly QuickModel[],
  rail: readonly QuickFamily[],
  running?: string,
): QuickSearchGroup[] {
  // A family's routes share the tab's heading: a model several routes run is listed once, from the route its tab opens on, so search shows no transport as a harness.
  const tabs = familyTabs(rail.filter((family) => !family.starred));
  const tabOf = new Map(tabs.flatMap((tab) => tab.routes.map((route) => [route.id, tab] as const)));
  const groups = new Map<string, QuickSearchGroup & { lead?: string; seen: Map<string, number> }>();
  for (const tab of tabs)
    groups.set(tab.key, {
      id: tab.key,
      name: tab.name,
      rows: [],
      lead: leadRoute(tab, running).id,
      seen: new Map(),
    });
  for (const row of found) {
    const key = tabOf.get(row.family)?.key ?? row.family;
    let group = groups.get(key);
    if (!group) groups.set(key, (group = { id: key, name: row.harness ?? row.family, rows: [], seen: new Map() }));
    const at = group.seen.get(row.id);
    if (at === undefined) {
      group.seen.set(row.id, group.rows.length);
      group.rows.push(row);
    } else if (row.family === group.lead && group.rows[at]!.family !== group.lead) group.rows[at] = row;
  }
  // Families a pick must set up first come after ready ones (QuickModel `rank`), each in rail order.
  const rank = (group: QuickSearchGroup) => Math.min(...group.rows.map((row) => row.rank ?? 0));
  return [...groups.values()]
    .filter((group) => group.rows.length > 0)
    .map(({ id, name, rows }) => {
      const note = rows.find((row) => row.setupNote)?.setupNote;
      return { id, name, ...(note ? { note } : {}), rows };
    })
    .map((group, index) => ({ group, index, rank: rank(group) }))
    .sort((a, b) => a.rank - b.rank || a.index - b.index)
    .map(({ group }) => group);
}

/// Rows another row of the group reads the same as (name and detail); they also show
/// their model id, so duplicates like "GPT-6.1 Sol · OpenRouter" stay distinguishable.
export function twinRows(groups: readonly QuickSearchGroup[]): Set<QuickModel> {
  const twins = new Set<QuickModel>();
  for (const group of groups) {
    const seen = new Map<string, QuickModel>();
    for (const row of group.rows) {
      const key = [row.name, row.harness ?? row.family, row.hint ?? row.provider ?? ""].join("\u0000");
      const first = seen.get(key);
      if (first) twins.add(first).add(row);
      else seen.set(key, row);
    }
  }
  return twins;
}
/// The running model's row when several providers serve it; the running offer may differ
/// from the row's provider when the running one is unavailable.
export const runsOffers = (model: Pick<QuickModel, "id" | "offers">, current: string | undefined) =>
  !!model.offers?.some((offer) => offer.id === current);

/// The chat's accounts, read each time the menu opens (acpmux holds them; no polling), plus
/// a pick that switches the chat. A refused switch (route.unavailable, a route of another
/// family) stays named on the Account row until a switch succeeds or the chat changes.
export function useAccountList(open: boolean, account: QuickMenu["account"]) {
  const [list, setList] = useState<ChatAccountList>();
  const [failed, setFailed] = useState(false);
  const [switchFailed, setSwitchFailed] = useState(false);
  // Account picked here for this chat: until its agent restarts on the new one, the chat's
  // last reported `signIn` is the pre-switch one.
  const [picked, setPicked] = useState(false);
  const sessionId = account?.sessionId;
  const accounts = account?.accounts;
  useEffect(() => {
    if (!open || !sessionId || !accounts) return;
    let live = true;
    setFailed(false);
    accounts.list(sessionId).then(
      (next) => live && setList(next),
      () => live && setFailed(true),
    );
    return () => {
      live = false;
    };
  }, [open, sessionId, accounts]);
  // Chat the latest pick was for: a late answer for another chat is ignored.
  const pickFor = useRef(sessionId);
  // Another chat's accounts never show for this one.
  useEffect(() => {
    pickFor.current = sessionId;
    setList(undefined);
    setSwitchFailed(false);
    setPicked(false);
  }, [sessionId]);
  const pick = (routeId: string | null) => {
    if (!sessionId || !accounts) return;
    const forSession = sessionId;
    setPicked(true);
    setList((old) =>
      old
        ? {
            ...old,
            ...(routeId ? { active: routeId, scope: "chat" } : { active: undefined, scope: undefined }),
          }
        : old,
    );
    accounts.set(sessionId, routeId).then(
      () => pickFor.current === forSession && setSwitchFailed(false),
      () => {
        if (pickFor.current !== forSession) return;
        setSwitchFailed(true);
        // The next open reads where the chat really is.
        setList(undefined);
      },
    );
  };
  return { list, failed, switchFailed, picked, pick };
}
