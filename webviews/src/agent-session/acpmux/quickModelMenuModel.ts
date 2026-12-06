import { lastHarnessOf } from "./lastPick";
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
import { newestFirst } from "./modelRank";
import type { ClaudeConnectRowProps } from "./claudeConnect";

/// What the model button's menu lists (Leo 2026-10-20: every composer's one model control): the
/// harness's top models, numbered, then Effort, More models and Account submenus, then Fast mode.
export type QuickMenu = {
  /// The numbered rows: this harness's top models, with the running one among them.
  models: readonly Omit<QuickModel, "family">[];
  current?: string;
  onModel(id: string): void;
  onModelEffort?(id: string, effort: string): void;
  /** Opt in to inline model/effort segments; omitted or false keeps the Effort submenu. */
  inlineEffort?: boolean;
  /// A model's effort is a side dropdown at the row's trailing edge, its levels in a vertical
  /// column (Leo 2026-10-30: "we dont like horizontal text for effort. just make it vertical. hell,
  /// why not do a vertical slider?"), never a row of effort words. `list` (the default) the levels
  /// one per line with the model's recommended one named; `plain` the levels alone; `slider` a
  /// vertical slider from Low to the model's highest.
  effortLook?: EffortLook;
  /// The reasoning levels; absent when the model offers no choice.
  effort?: {
    levels: Choice[];
    current?: string;
    onPick(value: string): void;
    /// The optional stepped slider is opt-in; the Effort submenu remains the default.
    slider?: boolean;
    sliderStyle?: ReasoningSliderStyle;
  };
  /// The chat's accounts (acpmux routes); absent for a chat with no session yet or off this Mac.
  account?: { sessionId: string; accounts: ChatAccounts };
  /// How the chat's agent signs in, as acpmux reports it (the session's `authSource`, as `/status`
  /// shows it): "SR2 account pool (sr2 claude)", "Claude subscription (keychain)". The Account row and card
  /// name it while no account route is bound, in place of a "CLI login" the harness may not have
  /// (cmux#63167: a chat on SR2 showed "CLI login · Claude Code"). Absent when acpmux reports none.
  signIn?: string;
  /// The chat's harness picks its own model (the Chief, `picksOwnModel`): the menu says so in place
  /// of its model list, and offers no More models, refresh or account.
  ownModel?: boolean;
  /// Account presentation alternatives for the gallery; the compact submenu is the default. Every
  /// layout but inline lists Cmux routers under a Provider heading inside the Account choices.
  routeLayout?: "submenu" | "inline" | "grouped";
  /// How wide the menu is, for the gallery's versions; `fit` is the default (Leo 2026-11-01: "i
  /// also don't like the way this composer has so much space between stuff surely we can get more
  /// compact horizontally" / "see claude code has that"). `fit`: as wide as the open tab's rows, as
  /// Claude Code's menu is, with an effort column as wide as a level's name. `stable`: as wide as the
  /// rows every tab shows. `snug`: `stable` with tighter columns and a lower floor. Each of these
  /// keeps its widest width while open, so a tab switch never narrows it (#25796). `wide`: the fixed
  /// 480px menu with the 112px effort column (before).
  widthLook?: "fit" | "stable" | "snug" | "wide";
  /// Auth for the selected session/route only, as acpmux last verified it.
  auth?: { verdict: SessionAuth; onLogin?(): void; onRefresh?(): void };
  /// A picked model's harness being set up (harnessSetup.ts): a strip over the lists says what it is
  /// doing (`busy`: a spinner), with the last installer line under it and its actions (Sign In,
  /// Try Again, Cancel). It shows whatever tab or search the menu shows.
  setup?: QuickSetup;
  /// Fast mode: the menu's last checkbox row, its one place. Absent where the running model has
  /// none; the model button owns it for every harness.
  fast?: { checked: boolean; onChange(on: boolean): void };
  /// The rail beside the list: Starred (when any), then each harness. Without it the menu lists
  /// `models` alone and More models opens the full picker.
  families?: QuickFamilies;
  /// The chat's agent CLI has an update (hq#2569 #12): a quiet footer under the list starts it, apart
  /// from the model choices and their held height.
  update?: { text: string; run(): void };
  /// Every agent CLI on this Mac with an update, the chat's own first (harnessUpdateList.ts): drawn
  /// in `update`'s place as Harness updates available.
  updates?: HarnessUpdates;
  /// Search (Lawrence 2026-10-22: "spacing + needs search"): the models a typed query finds, with
  /// the full picker's matching (ModelPicker's `quickSearch`), and the pick of one, which lands
  /// the effort and fast mode the query named. Without it typing opens the full picker. `find` gives
  /// the same array for the same query while the catalog holds, so the menu reads a query's matches once.
  /// Each harness's matches come in the picker's order (modelRank.ts newestFirst, stronger matches first).
  search?: {
    find: (query: string) => QuickModel[];
    /// `find`'s matches by harness, each harness's rows made only when read (QuickSearchSection): the
    /// columns menu reads these when given. The same array for the same query, as `find`.
    sections?: (query: string) => readonly QuickSearchSection[];
    /// Lands `model`; true when the pick instead sets its harness up (installs it or signs it in), whose
    /// progress the columns menu shows, so it stays open (QuickModelColumns.tsx).
    pick(model: QuickModel): boolean | void;
  };
  /// When the search field shows (gallery versions): `always` (the default), `typed` (only once
  /// a key is typed), or `long` (when the list holds more than LONG_LIST models, or once typed).
  searchField?: QuickSearchField;
  /// How a model several providers serve offers them (gallery versions; Lawrence 2026-10-22,
  /// OpenCode's DeepSeek rows): `row` (the default) lists it once and adds a Provider row for the
  /// running one, `submenu` makes its row a submenu of providers, `expanded` lists its providers
  /// under its name.
  providers?: QuickProviderLook;
  /// How a search with a rail lists its matches (gallery versions; Lawrence, via Leo 2026-10-28:
  /// "search feels confusing here in the model picker"): `harness` (the default) heads each
  /// harness's matches with its name and keeps only those harnesses on the rail, `flat` is one list
  /// whose rows name their harness beside the provider.
  searchGroups?: QuickSearchGroups;
  harnessPlacement?: HarnessPlacement;
};

export type QuickSearchGroups = "harness" | "flat";

/// How a model's effort side dropdown draws its levels (`QuickMenu.effortLook`).
export type EffortLook = "list" | "plain" | "slider";

/// Whether a rail tab draws its harness's own symbol: a mark the AgentMark set has, never a
/// monogram (a machine or session initial says nothing about the harness).
export function symbolOf(family: { mark?: string }): boolean {
  const mark = family.mark;
  if (!mark || !hasAgentMark(mark)) return false;
  // As AgentMark picks: a harness's own icon wins over its brand, but a glyph draws the brand's
  // mark, so a glyph with no brand behind it draws nothing and the tab needs its name.
  const own = harnessIcon(mark);
  if (own && (own.source === "profile" || !agentBrand(mark)) && own.kind !== "glyph") return own.kind !== "monogram";
  return !!agentBrand(mark);
}

/// A harness with no symbol of its own draws its name's first letter as a mark in the symbols row,
/// so every tab there is a mark and none is text.
export function initialOf(name: string): string {
  return (name.match(/\p{L}|\p{N}/u)?.[0] ?? "?").toLocaleUpperCase();
}

export type QuickSearchField = "always" | "typed" | "long";

export type QuickProviderLook = "row" | "submenu" | "expanded";

/// A model row of any harness: `family` is the rail tab (harness) it belongs to. A searched row
/// names its provider, effort and fast mode in `hint`, and lands `effort` and `fast` when picked. A
/// model several providers serve is one row (modelVariants.ts): it lands its own `id`, and `offers`
/// holds every provider's row; `tag` is a note its name carried ("New").
export type QuickModel = {
  id: string;
  name: string;
  family: string;
  disabled?: boolean;
  /// A searched row's harness name: the heading its matches sit under (or, with no rail, its detail).
  harness?: string;
  hint?: string;
  effort?: string;
  /** Only levels advertised for this model; [] means no reasoning control. */
  efforts?: readonly string[];
  /** The catalog's recommended level, which the row's effort column names before a pick. */
  defaultEffort?: string;
  fast?: boolean;
  /// The model honors Fast mode (its catalog entry says so): on a tab other than the chat's own,
  /// the menu's Fast mode row lands it with Fast on.
  canFast?: boolean;
  tag?: string;
  /// The provider the row lands, named at its trailing edge (a harness that routes to several).
  provider?: string;
  /// Where a search lists the row's family: 0 (unset) its harness is set up here, 1 a pick sets it
  /// up first (installs or signs it in), 2 that harness lists the feed's models until it runs.
  rank?: number;
  /// A search row's match strength (modelRank.ts `matchStrength`, 0 strongest): a family's
  /// matches list stronger ones first, then each line's higher versions.
  match?: number;
  /// Why a pick sets the row's harness up first ("Not installed", "Signed out"): its search
  /// heading says so.
  setupNote?: string;
  offers?: (QuickModel & { provider: string })[];
};

/// The setup strip's text and its buttons (QuickMenuProps `setup`).
export type QuickSetup = {
  text: string;
  detail?: string;
  busy: boolean;
  actions: { label: string; run(): void }[];
};

/// A rail tab: its harness's top models (numbered), the rest under More models, or a `note` in
/// their place (a signed-out harness). `mark` is the AgentMark brand; without one the tab draws
/// the name's initial.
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
  /** A Cloud family with no connection yet: its models and levels draw as the local picker's, muted and
   *  not pickable, so the menu keeps its size, and its Connect row (`logIn`) leads the list. */
  locked?: boolean;
  cloudReason?: string;
  /// Runs a signed-out harness's login (its Log In row).
  logIn?(): void;
  logInLabel?: string;
  /// Sets up a harness this machine does not have (its Install… row).
  setUp?(): void;
  /// True when the harness is not installed on this machine (hidden from "Other accounts" when
  /// another installed route already serves the tab).
  notInstalled?: boolean;
  /// The Claude Connect row that leads the tab (ClaudeConnectRow.tsx), while no Claude connection
  /// serves Cloud.
  connect?: ClaudeConnectRowProps;
  /// The level a new chat of this harness starts on (`_acpmux/harnesses` `start.effort`: the one
  /// picked last on it, else the catalog's): a pick of its model from another harness lands it,
  /// never the other harness's level (cmux#74125).
  startEffort?: string;
  /// A distinctly named launch configuration; choosing it changes the harness.
  launch?: boolean;
  /// The harness's probe failed (its catalog entry is unavailable): its catalog rows are stale, so
  /// a launch entry keeps its one-click launch tab instead of listing them.
  unavailable?: boolean;
  /// The acpmux family an account added from this tab serves ("claude", "codex", "opencode").
  accountFamily?: string;
  /// Its harness offers Claude Code's Ultracode on a model that runs Extra High (acpmux's own Claude
  /// Code backend, CLAUDE_STDIO_KIND): the Effort column lists it before a chat runs the model.
  ultracode?: boolean;
  /// The model family the entry runs ("claude", "openai"): entries of one family share one tab,
  /// and each is a route of it (its transport, login or launch setup) the Account row chooses
  /// (Leo 2026-10-31: "Hell why do you guys stillllllllllllllllllllll show these as
  /// SEPARATE HARNESSES" / "The app server the sr" / "Where is the
  /// ACCOUNTS"). Absent: the entry is its own family.
  group?: string;
};

/// The tab a rail entry sits under: its model family (its `group`, else the brand its mark draws:
/// Claude Code, claude-sr2 and a work login are all Claude; Codex and its app server are OpenAI),
/// or itself when it has neither.
export const groupKey = (family: Pick<QuickFamily, "id" | "group" | "starred" | "mark">) => {
  if (family.starred) return family.id;
  if (family.group) return family.group;
  const brand = agentBrand(family.mark ?? family.id);
  return tabOfAgent(family.id) ?? brand ?? family.id;
};

/// Harnesses that share another brand's rail tab: Antigravity is a route of the Gemini tab beside
/// Gemini CLI, never a second tab (Lucas 2026-11-25: "we should probably just have the gemini
/// symbol"). Keyed by the harness's agent (`agy`, `antigravity`, `antigravity-acp`), not its mark:
/// both draw Gemini's. Each route still lists every model its harness reports (including Claude
/// and GPT-OSS models offered by `agy`).
const TAB_OF_AGENT: Readonly<Record<string, string>> = { antigravity: "gemini", agy: "gemini" };

const tabOfAgent = (id: string | undefined) => {
  const agent = agentKey(id);
  return agent && Object.hasOwn(TAB_OF_AGENT, agent) ? TAB_OF_AGENT[agent] : undefined;
};

/// One tab of the symbols row: a model family and its routes (transports, logins, launch setups),
/// never a tab per route.
export type QuickTab = {
  key: string;
  name: string;
  routes: QuickFamily[];
  /// The mark the rail draws for a tab whose routes are other products: its brand's (the Gemini
  /// mark also while the Antigravity route is shown). Absent: the shown route's own.
  mark?: string;
};

/// The rail's tabs: one per model family, in the order its first route comes. A family's name is
/// its first route's without a launch setup's "(suffix)".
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
    // Routes of other products (Gemini CLI and Antigravity), or one product's routes in another
    // brand's tab (Antigravity alone), take the brand's name and mark, not one product's.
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
/// the one picked last in it that lists models and can start (lastPick.ts, preferring working
/// Antigravity over legacy Gemini CLI in the Gemini/Antigravity tab even before Gemini CLI's probe
/// fails), else the first preferred route that lists models, else the first route that lists models,
/// else the route the tab is named for while the chat's own is missing here (Antigravity in the
/// Antigravity tab when neither it nor Gemini CLI is installed), else the chat's own, else the first.
export function leadRoute(tab: QuickTab, running: string | undefined): QuickFamily {
  // Read in place: a router's route lists thousands of models, and a copy of them on each render of the
  // rail (each tab's lead route) was most of what a key of a search allocated (cmux#74194).
  const enabled = (model: { disabled?: boolean }) => !model.disabled;
  const listsModels = (route: QuickFamily) =>
    !route.launch && !route.note && !route.unavailable && (route.models.some(enabled) || route.more.some(enabled));
  // A tab that lists nothing says "<tab name> not installed" over its shown route's Install…, so that
  // route is the one the tab names: the Antigravity tab installed Gemini CLI, its first route (Leo
  // 2026-11-30: "it says gemini cli instead of antigravity cli").
  const runningRoute = tab.routes.find((route) => route.id === running);
  const named =
    !runningRoute || runningRoute.notInstalled
      ? tab.routes.find((route) => !route.launch && route.name === tab.name)
      : undefined;
  // In the Gemini/Antigravity tab, Antigravity is the preferred route over legacy Gemini CLI
  // (`gemini`). Even before Gemini CLI's background probe finishes failing (while its bundled
  // catalog models are still listed), a working Antigravity route takes precedence unless the
  // current chat is already running on Gemini CLI.
  const hasWorkingAntigravity =
    tab.key === GEMINI_TAB && tab.routes.some((route) => route.id !== "gemini" && listsModels(route));
  const preferredRoutes = hasWorkingAntigravity ? tab.routes.filter((route) => route.id !== "gemini") : tab.routes;
  // Coming back to a family opens on the route last picked in it (after a turn on OpenCode, the
  // Claude Code route the person ran before, not the tab's first), while that route still lists models.
  const recent = lastHarnessOf(preferredRoutes.filter(listsModels).map((route) => route.id));
  return (
    tab.routes.find((route) => route.id === running && !route.unavailable && !route.notInstalled) ??
    (recent !== undefined ? preferredRoutes.find((route) => route.id === recent) : undefined) ??
    preferredRoutes.find(listsModels) ??
    tab.routes.find(listsModels) ??
    named ??
    runningRoute ??
    tab.routes.find((route) => !route.launch && !route.note) ??
    tab.routes[0]!
  );
}

/// Sibling routes of `tab` that can be switched to beside `ownerId`: excludes uninstalled and
/// unavailable sibling routes, and legacy Gemini CLI (`gemini`) when Antigravity is available in
/// the same tab. Installed signed-out sibling routes stay visible so the person can switch to or
/// sign in to them from the account card.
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
  /// A started chat's pick of another harness's model (or launch route, `id` absent), held as its
  /// next message's target (forkHold.ts): its row is the checked one and its tab opens first, and
  /// the columns' settings show its `effort` and `fast`.
  held?: { family: string; id?: string; effort?: string; fast?: boolean };
  /// A started chat with another harness's model held: the chat's own tab and running model (and
  /// its provider) carry the "used here" mark (UsedMark) in this look. Absent while nothing is
  /// held, where the running row's check already says it.
  used?: UsedLook;
  /// Starred models: each row's star at its trailing edge shows and toggles it (the Starred tab
  /// lists them). Absent: no stars on the rows.
  stars?: { has(model: QuickModel): boolean; toggle(model: QuickModel): void };
};

/// Every model name the models column can show (each tab's models and its Legacy ones), a tag ("New")
/// with its name, once each and sorted: the menu's default width fits the widest. Sorted, so a star on
/// or off (a name in or out of Starred, the rail's first tab) never measures the menu again (Lucas
/// 2026-11-28: an unstar changed the menu's size).
export function menuSizeNames(list: readonly QuickFamily[]): string[] {
  const names = list.flatMap((family) =>
    [...family.models, ...family.more].map((model) => (model.tag ? `${model.name}  ${model.tag}` : model.name)),
  );
  return [...new Set(names)].sort();
}

/// A short key for `names`' content (menuSizeNames): equal lists give one key, a changed name another. The
/// menu measures its default width again only when the key changes; it read every name joined into one
/// string on each render, about 0.1 MB a copy over a router's 11,000 models, and kept several (cmux#74194).
/// Two 32-bit hashes and the count: lists that differ share a key about once in 2^64.
export function namesKeyOf(names: readonly string[]): string {
  let a = 0x811c9dc5;
  let b = 0x9e3779b9;
  for (const name of names) {
    for (let at = 0; at < name.length; at++) {
      const code = name.charCodeAt(at);
      a = Math.imul(a ^ code, 0x01000193);
      b = Math.imul(b ^ code, 0x5bd1e995) ^ (b >>> 15);
    }
    // A separator, so ["ab", "c"] and ["a", "bc"] differ.
    a = Math.imul(a ^ 0x1f, 0x01000193);
    b = Math.imul(b ^ 0x1f, 0x5bd1e995) ^ (b >>> 15);
  }
  return `${names.length}.${(a >>> 0).toString(36)}.${(b >>> 0).toString(36)}`;
}

/// The tab a held pick of another harness opens the menu on, when the rail lists it.
export function heldTab(families: QuickFamilies | undefined): string | undefined {
  const held = families?.held;
  return held && families.list.some((family) => family.id === held.family) ? held.family : undefined;
}

/// One harness's search matches under its name. Groups keep the rail's order; Starred is never one,
/// since every starred model also sits under its own harness.
/// One harness family's matches; `note` says a pick sets the harness up first ("Not installed").
export type QuickSearchGroup = { id: string; name: string; note?: string; rows: QuickModel[] };

export function searchGroups(
  found: readonly QuickModel[],
  rail: readonly QuickFamily[],
  running?: string,
): QuickSearchGroup[] {
  // A model family's routes share one heading, the tab's: a model several routes run is listed
  // once, from the route its tab opens on, so search shows no transport as a harness either.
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
  // A family whose harness a pick must set up first comes after the ready ones (QuickModel `rank`),
  // each in rail order.
  const rank = (group: QuickSearchGroup) => Math.min(...group.rows.map((row) => row.rank ?? 0));
  return [...groups.values()]
    .filter((group) => group.rows.length > 0)
    .map(({ id, name, rows }) => {
      const note = rows.find((row) => row.setupNote)?.setupNote;
      // A tab's routes' matches merged: ordered as one harness's are (modelRank.ts). One route's
      // matches came ordered (QuickMenu `search.find`), so a group of one route keeps their order.
      const ordered = rows.some((row) => row.family !== rows[0]!.family)
        ? [
            ...newestFirst(
              rows,
              (row) => row.name,
              (row) => row.match ?? 0,
            ),
          ]
        : rows;
      return { id, name, ...(note ? { note } : {}), rows: ordered };
    })
    .map((group, index) => ({ group, index, rank: rank(group) }))
    .sort((a, b) => a.rank - b.rank || a.index - b.index)
    .map(({ group }) => group);
}

/// The rows of a group that another row of it would read the same as (name and detail): they also
/// show their model id, so "GPT-6.1 Sol · OpenRouter" twice is two tellable rows.
export function twinRows(groups: readonly QuickSearchGroup[]): Set<QuickModel> {
  const twins = new Set<QuickModel>();
  for (const group of groups) {
    const seen = new Map<string, QuickModel>();
    for (const row of group.rows) {
      const key = `${row.name}\u0000${row.harness ?? row.family}\u0000${row.hint ?? row.provider ?? ""}`;
      const first = seen.get(key);
      if (first) twins.add(first).add(row);
      else seen.set(key, row);
    }
  }
  return twins;
}
/// One harness's search matches, as the compact menu lists them: what they are is known at once (`ids`, one per
/// row, in catalog order), and their rows are made and ordered (modelRank.ts newestFirst) only when `rows` is
/// first read. "o" matches most of a router's catalog, about a thousand models, and the menu draws a dozen
/// (ListWindow): a key makes the rows of the harnesses the menu draws, not every match.
export type QuickSearchSection = {
  /** The route the rows land on (QuickModel `family`). */
  family: string;
  /** Its name, the heading of a family the rail does not list. */
  harness: string;
  rank?: number;
  setupNote?: string;
  /** How many rows it lists. */
  size: number;
  ids: readonly string[];
  /** No two of its rows share an id (a harness whose models' ids are all its own). */
  uniqueIds?: boolean;
  /** The rows, made and ordered on the first read, then the same array. */
  rows(): readonly QuickModel[];
  /** The row at `index` in `rows`' order, made when first read: a window of a router's thousands of
   * matches makes the dozen it draws (cmux#74194). */
  row(index: number): QuickModel;
  /** The row at `index` when made already, else undefined (nothing is made). */
  made(index: number): QuickModel | undefined;
  /** Optional: the indices of the rows made so far, in order. */
  madeIndices?(): readonly number[];
  /** Optional: whether a model it lists passes `test`, read from its models (no row made). */
  holds?(test: (model: ModelProbe) => boolean): boolean;
  /** Whether the row at `index` reads the same as another of its rows (`twinRows`), told without making
   * rows. */
  twin(index: number): boolean;
};

/// What a row's model is, read without making the row: its id, and its providers' ids (a row's `id` and
/// `offers`).
export type ModelProbe = { id: string; offers?: readonly { id: string }[] };

/// Sections of rows already made (a `search.find` without `sections`): each run of one family's rows.
const sectionsKept = new WeakMap<readonly QuickModel[], QuickSearchSection[]>();
export function sectionsOfRows(found: readonly QuickModel[]): QuickSearchSection[] {
  const kept = sectionsKept.get(found);
  if (kept) return kept;
  const sections: QuickSearchSection[] = [];
  for (let start = 0; start < found.length;) {
    const first = found[start]!;
    let end = start + 1;
    while (end < found.length && found[end]!.family === first.family) end += 1;
    const run = found.slice(start, end);
    const rank = Math.min(...run.map((row) => row.rank ?? 0));
    const setupNote = run.find((row) => row.setupNote)?.setupNote;
    let twins: Set<QuickModel> | undefined;
    sections.push({
      family: first.family,
      harness: first.harness ?? first.family,
      ...(rank ? { rank } : {}),
      ...(setupNote ? { setupNote } : {}),
      size: run.length,
      ids: run.map((row) => row.id),
      rows: () => run,
      row: (index) => run[index]!,
      made: (index) => run[index],
      twin: (index) => (twins ??= twinRows([{ id: "", name: "", rows: run }])).has(run[index]!),
    });
    start = end;
  }
  sectionsKept.set(found, sections);
  return sections;
}

/// One tab's search matches under its heading (`searchGroups`, from sections): its size and heading
/// are known at once, its rows are made on the first read of `rows`.
export type QuickSearchListGroup = {
  id: string;
  name: string;
  note?: string;
  /** The routes whose rows it lists. */
  families: ReadonlySet<string>;
  size: number;
  rows(): readonly QuickModel[];
  /** The row at `index` in `rows`' order: a group of one harness makes that row alone. */
  row(index: number): QuickModel;
  /** The row at `index` when made already, else undefined (nothing is made). */
  made(index: number): QuickModel | undefined;
  /** Optional: the indices of the rows made so far, in order. */
  madeIndices?(): readonly number[];
  /** Optional: whether a row it lists is of a model `test` passes (QuickSearchSection `holds`). */
  holds?(test: (model: ModelProbe) => boolean): boolean;
  /** Whether the row at `index` reads the same as another row of the group (`twinRows`). */
  twin(index: number): boolean;
};

/// A rail's tabs, each route's tab, and each tab's lead route, by rail and running route: read the same on
/// every key of a search (cmux#74194: a lead route read every route's models again, thousands of a router's).
const railTabsKept = new WeakMap<
  readonly QuickFamily[],
  Map<string | undefined, { tabs: QuickTab[]; tabOf: Map<string, QuickTab>; leads: Map<string, string> }>
>();
function railTabs(rail: readonly QuickFamily[], running: string | undefined) {
  let byRunning = railTabsKept.get(rail);
  if (!byRunning) railTabsKept.set(rail, (byRunning = new Map()));
  let kept = byRunning.get(running);
  if (!kept) {
    const tabs = familyTabs(rail.filter((family) => !family.starred));
    kept = {
      tabs,
      tabOf: new Map(tabs.flatMap((tab) => tab.routes.map((route) => [route.id, tab] as const))),
      leads: new Map(tabs.map((tab) => [tab.key, leadRoute(tab, running).id])),
    };
    byRunning.set(running, kept);
  }
  return kept;
}

/// `searchGroups` over sections: the same groups, headings, sizes and order, with each group's rows
/// made only when read.
export function searchSectionGroups(
  sections: readonly QuickSearchSection[],
  rail: readonly QuickFamily[],
  running?: string,
): QuickSearchListGroup[] {
  const { tabs, tabOf, leads } = railTabs(rail, running);
  type Building = { id: string; name: string; lead?: string; sections: QuickSearchSection[] };
  const building = new Map<string, Building>();
  for (const tab of tabs)
    building.set(tab.key, { id: tab.key, name: tab.name, lead: leads.get(tab.key), sections: [] });
  for (const section of sections) {
    if (section.size === 0) continue;
    const key = tabOf.get(section.family)?.key ?? section.family;
    let group = building.get(key);
    if (!group) building.set(key, (group = { id: key, name: section.harness, sections: [] }));
    group.sections.push(section);
  }
  const groups = [...building.values()]
    .filter((group) => group.sections.length > 0)
    .map(({ id, name, lead, sections: listed }) => {
      // One harness whose rows' ids are its own: the group is that harness's rows, each made when read
      // (cmux#74194: listing every match's id again took 1 ms of a key over 10,000 router models).
      const only = listed.length === 1 && listed[0]!.uniqueIds ? listed[0]! : undefined;
      if (only) {
        const group: QuickSearchListGroup = {
          id,
          name,
          ...(only.setupNote ? { note: only.setupNote } : {}),
          families: new Set([only.family]),
          size: only.size,
          rows: () => only.rows(),
          row: (index) => only.row(index),
          made: (index) => only.made(index),
          ...(only.madeIndices ? { madeIndices: only.madeIndices } : {}),
          ...(only.holds ? { holds: only.holds } : {}),
          twin: (index) => only.twin(index),
        };
        return { group, rank: only.rank ?? 0 };
      }
      // Each row's section, as `searchGroups` keeps them: one row per id, the tab's lead route's
      // where it lists the id too, in the place the id was first listed.
      const holder = new Map<string, QuickSearchSection>();
      for (const section of listed)
        for (const rowId of section.ids) {
          const held = holder.get(rowId);
          if (!held || (section.family === lead && held.family !== lead)) holder.set(rowId, section);
        }
      const holders = [...holder.values()];
      const note = holders.find((section) => section.setupNote)?.setupNote;
      const rank = Math.min(...holders.map((section) => section.rank ?? 0));
      let made: readonly QuickModel[] | undefined;
      let twins: Set<QuickModel> | undefined;
      const group: QuickSearchListGroup = {
        id,
        name,
        ...(note ? { note } : {}),
        families: new Set(holders.map((section) => section.family)),
        size: holder.size,
        made: (index) => made?.[index],
        // Its rows are made all at once, on the first read.
        madeIndices: () => (made ? Array.from({ length: made.length }, (_, index) => index) : []),
        row: (index) => group.rows()[index]!,
        twin: (index) => (twins ??= twinRows([{ id, name, rows: [...group.rows()] }])).has(group.rows()[index]!),
        rows() {
          if (made) return made;
          const rows: QuickModel[] = [];
          const seen = new Map<string, number>();
          for (const section of listed)
            for (const row of section.rows()) {
              const at = seen.get(row.id);
              if (at === undefined) {
                seen.set(row.id, rows.length);
                rows.push(row);
              } else if (row.family === lead && rows[at]!.family !== lead) rows[at] = row;
            }
          // A tab's routes' matches merged: ordered as one harness's are (modelRank.ts). One route's
          // matches came ordered, so a group of one route keeps their order.
          made = rows.some((row) => row.family !== rows[0]!.family)
            ? [
                ...newestFirst(
                  rows,
                  (row) => row.name,
                  (row) => row.match ?? 0,
                ),
              ]
            : rows;
          return made;
        },
      };
      return { group, rank };
    });
  return groups
    .map((entry, index) => ({ ...entry, index }))
    .sort((a, b) => a.rank - b.rank || a.index - b.index)
    .map(({ group }) => group);
}

/// A models column's entries: a search's headings and their rows, else a tab's rows. Each entry and
/// row is read by its place; a search group's rows are made only when one of them is read (`entry`,
/// `key`, `row`, `findRow`), never by `count`, `heading` or `known`.
export type ModelListEntry = { group: QuickSearchListGroup } | { model: QuickModel; row: number };
export type ModelList = {
  /** Headings and rows. */
  count: number;
  rowCount: number;
  heading(index: number): boolean;
  entry(index: number): ModelListEntry;
  key(index: number): string;
  /** The entry's key when its rows were made, else undefined: nothing is made. */
  known(index: number): string | undefined;
  /** Every entry `known` gives a key for, in order (ListWindow `knownIndices`). */
  knownIndices(): readonly number[];
  /** Where an entry's kind can change (ListWindow `estimateBreaks`): each heading and the row after it. */
  estimateBreaks(): readonly number[];
  row(row: number): QuickModel | undefined;
  entryOfRow(row: number): number;
  /** The first row `test` passes; with `family`, only groups that list that route are read. With `holds` (true
   * for every model of a row `test` passes), a group that lists no such model is passed by with no row made. */
  findRow(test: (row: QuickModel) => boolean, family?: string, holds?: (model: ModelProbe) => boolean): number;
  /** Whether row `row` reads the same as another row of its group (`twinRows`): it shows its model id. */
  twin(row: number): boolean;
};

const rowKey = (model: QuickModel) => `${model.family}\u0000${model.id}`;

/// A models-column entry's height before it is drawn and measured (px), by kind (ListWindow `estimate`). The
/// list's first heading is its own kind (quickModelColumns.css `.acpmux-cols-group:first-child` pads it
/// less): counted as the first heading measured, each later heading was taller than counted and drew the
/// list again on the key that showed it (cmux#74194).
export const MODEL_LIST_ESTIMATES = { firstHeading: 23, heading: 27, row: 28 } as const;

/// A tab's rows: one kind, from the first.
const ONE_KIND: readonly number[] = [0];

/// A tab's rows, made already.
export function plainModelList(rows: readonly QuickModel[]): ModelList {
  let twins: Set<QuickModel> | undefined;
  let all: number[] | undefined;
  return {
    count: rows.length,
    rowCount: rows.length,
    heading: () => false,
    entry: (index) => ({ model: rows[index]!, row: index }),
    key: (index) => rowKey(rows[index]!),
    known: (index) => rowKey(rows[index]!),
    knownIndices: () => (all ??= Array.from({ length: rows.length }, (_, index) => index)),
    estimateBreaks: () => ONE_KIND,
    row: (row) => rows[row],
    entryOfRow: (row) => row,
    findRow: (test) => rows.findIndex(test),
    twin(row) {
      if (!twins) twins = twinRows([{ id: "", name: "", rows: [...rows] }]);
      return twins.has(rows[row]!);
    },
  };
}

/// A search's groups, each made when one of its entries is read.
export function searchModelList(groups: readonly QuickSearchListGroup[]): ModelList {
  // Where each group's heading is among the entries, and its first row among the rows.
  const headingAt: number[] = [];
  const rowStart: number[] = [];
  let entries = 0;
  let rowCount = 0;
  for (const group of groups) {
    headingAt.push(entries);
    rowStart.push(rowCount);
    entries += 1 + group.size;
    rowCount += group.size;
  }
  // The group an entry or row is in, searched from the last one found: a list reads its entries in order
  // (ListWindow places every entry on each key), so most reads are of the same group.
  let lastEntryGroup = 0;
  const groupAtEntry = (index: number) => {
    let at = headingAt[lastEntryGroup]! <= index ? lastEntryGroup : 0;
    while (at < groups.length - 1 && headingAt[at + 1]! <= index) at += 1;
    lastEntryGroup = at;
    return at;
  };
  let lastRowGroup = 0;
  const groupAtRow = (row: number) => {
    let at = rowStart[lastRowGroup]! <= row ? lastRowGroup : 0;
    while (at < groups.length - 1 && rowStart[at + 1]! <= row) at += 1;
    lastRowGroup = at;
    return at;
  };
  const entry = (index: number): ModelListEntry => {
    const at = groupAtEntry(index);
    const group = groups[at]!;
    if (index === headingAt[at]) return { group };
    const inGroup = index - headingAt[at]! - 1;
    return { model: group.row(inGroup), row: rowStart[at]! + inGroup };
  };
  const headingKey = (group: QuickSearchListGroup) => `group\u0000${group.id}`;
  let breaks: number[] | undefined;
  return {
    count: entries,
    rowCount,
    heading: (index) => headingAt[groupAtEntry(index)] === index,
    entry,
    key(index) {
      const at = entry(index);
      return "group" in at ? headingKey(at.group) : rowKey(at.model);
    },
    known(index) {
      const at = groupAtEntry(index);
      if (headingAt[at] === index) return headingKey(groups[at]!);
      const model = groups[at]!.made(index - headingAt[at]! - 1);
      return model && rowKey(model);
    },
    estimateBreaks: () => (breaks ??= headingAt.flatMap((heading) => [heading, heading + 1])),
    knownIndices() {
      // Each heading, and each group's rows made so far (a group without `madeIndices` is read row by row).
      const out: number[] = [];
      for (let at = 0; at < groups.length; at++) {
        const group = groups[at]!;
        const heading = headingAt[at]!;
        out.push(heading);
        const made = group.madeIndices?.();
        if (made) for (const index of made) out.push(heading + 1 + index);
        else for (let index = 0; index < group.size; index++) if (group.made(index)) out.push(heading + 1 + index);
      }
      return out;
    },
    row(row) {
      if (row < 0 || row >= rowCount) return undefined;
      const at = groupAtRow(row);
      return groups[at]!.row(row - rowStart[at]!);
    },
    entryOfRow(row) {
      if (row < 0 || row >= rowCount) return -1;
      const at = groupAtRow(row);
      return headingAt[at]! + 1 + row - rowStart[at]!;
    },
    findRow(test, family, holds) {
      for (let at = 0; at < groups.length; at++) {
        const group = groups[at]!;
        if (family !== undefined && !group.families.has(family)) continue;
        // A router's thousands of matches are not made to learn that none is the running model.
        if (holds && group.holds && !group.holds(holds)) continue;
        // One row at a time: the first row that passes ends the search, and the rows after it are not made.
        for (let index = 0; index < group.size; index++) if (test(group.row(index))) return rowStart[at]! + index;
      }
      return -1;
    },
    twin(row) {
      if (row < 0 || row >= rowCount) return false;
      const at = groupAtRow(row);
      return groups[at]!.twin(row - rowStart[at]!);
    },
  };
}

/// The running model's row when several providers serve it: the running offer may be another
/// provider's than the row lands, when the running one is unavailable.
export const runsOffers = (model: Pick<QuickModel, "id" | "offers">, current: string | undefined) =>
  !!model.offers?.some((offer) => offer.id === current);

/// The chat's accounts, read each time the menu opens (acpmux holds them; nothing polls), and a
/// pick that switches the chat. A refused switch (acpmux's route.unavailable, a route of another
/// family) stays named on the Account row until a switch succeeds or the chat changes.
export function useAccountList(open: boolean, account: QuickMenu["account"]) {
  const [list, setList] = useState<ChatAccountList>();
  const [failed, setFailed] = useState(false);
  const [switchFailed, setSwitchFailed] = useState(false);
  // An account was picked here for this chat: the sign-in the chat last reported (`signIn`) is the
  // one before the switch until its agent restarts on the new one.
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
  // The chat the latest pick was for: a late answer for another chat changes nothing here.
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
    // The account picked last on a harness is the one its next chat starts on (cmux#74125: a New
    // Tab, a switch back from another harness, a relaunch): acpmux's family binding, once this chat
    // moved. Back on the default needs no binding.
    const family = list?.family;
    accounts.set(sessionId, routeId).then(
      () => {
        if (routeId && family) void accounts.setDefault?.(family, routeId).catch(() => undefined);
        if (pickFor.current === forSession) setSwitchFailed(false);
      },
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
