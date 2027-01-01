import { lastHarnessOf } from "./lastPick";
import { type SessionAuth } from "./sessionAuth";
import type { HarnessUpdates } from "./harnessUpdateList";
import { useEffect, useRef, useState } from "react";
import { useSessionScopedState } from "./useSessionScopedState";
import { agentBrand, hasAgentMark } from "../shared/AgentMark";
import { AGENT_BRANDS } from "../shared/agentBrands.generated";
import { agentKey } from "../shared/agentKey";
import type { ChatAccountList, ChatAccounts } from "./chatAccounts";
import { type Choice } from "./composerPickerModel";
import { type ReasoningSliderStyle, type HarnessPlacement } from "./composerSettings";
import { harnessIcon } from "../shared/harnessIcons";
import { newestFirst } from "./modelRank";
import type { ClaudeConnectRowProps } from "./claudeConnect";

function allocArray<T>(length: number): T[] {
  const arr: T[] = [];
  arr.length = length;
  return arr;
}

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
  /// The chat's or family's accounts (acpmux routes); absent off this Mac or on Cloud.
  account?: { sessionId?: string; family?: string; accounts: ChatAccounts };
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
  /// A harness being set up (harnessSetup.ts) with no tab to show it under (a menu with no rail): a
  /// strip over the lists says what it is doing (`busy`: a spinner), with the last installer line
  /// under it and its actions (Sign In, Try Again, Cancel). With a rail, each tab's `setup` shows.
  setup?: QuickSetup;
  /// Fast mode: the menu's last checkbox row, its one place. Absent where the running model has
  /// none; the model button owns it for every harness.
  fast?: { checked: boolean; onChange(on: boolean): void };
  /// The rail beside the list: Starred (when any), then each harness. Without it the menu lists
  /// `models` alone and More models opens the full picker.
  families?: QuickFamilies;
  /// The chat's agent CLI has an update (hq#2569 #12): a quiet footer under the list starts it, apart
  /// from the model choices and their held height.
  update?: { text: string; run(): void; skip?(): void };
  /// Every agent CLI on this Mac with an update, the chat's own first (harnessUpdateList.ts): drawn
  /// in `update`'s place as Harness updates available.
  updates?: HarnessUpdates;
  /// Search (Lawrence 2026-10-22: "spacing + needs search"): the models a typed query finds, with
  /// the full picker's matching (ModelPicker's `searchModels`), and the pick of one, which lands
  /// the effort and fast mode the query named. Without it typing opens the full picker.
  search?: {
    find(query: string): QuickModel[];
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
  /// The tag in full, its tooltip (a short note's long form: "Included · ZDR").
  tagTitle?: string;
  /// The provider the row lands, named at its trailing edge (a harness that routes to several).
  provider?: string;
  /// Where a search lists the row's family: 0 (unset) its harness is set up here, 1 a pick sets it
  /// up first (installs or signs it in) or it is legacy Gemini CLI beside a working Antigravity, 2 that
  /// harness lists the feed's models until it runs.
  rank?: number;
  /// Where a search lists the row's family among those of one `rank` (modelSearch.ts `searchTier`, 0
  /// first): a harness the query names, then one whose catalog lists the level, mode and Fast the query
  /// named. A family's place is its best row's.
  tier?: number;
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
  /// What its models run on when that is no login of the harness's ("Included with your plan", the Cloud plan's
  /// included models): the account corner names it in place of the harness's own login.
  accountName?: string;
  /** Shows the Cloud availability hint below the Connect row. */
  cloudSoon?: boolean;
  /** A Cloud family with no connection yet: its models and levels draw as the local picker's, muted and
   *  not pickable, so the menu keeps its size, and its Connect row (`logIn`) leads the list. */
  locked?: boolean;
  cloudReason?: string;
  /// Runs a signed-out harness's login (its Log In row).
  logIn?(): void;
  /// The terminal login command resolved from the full catalog (including ACP Registry agents).
  loginCommand?: string;
  logInLabel?: string;
  /// The row runs in place and keeps the menu open (Refresh models: its result shows in the same tab).
  logInKeepsOpen?: true;
  /// Its models have not come (check pending or never answered): showing its tab runs `logIn`
  /// (Refresh models) once per opening, so the check runs as a person's ask, not in the queue.
  checksOnShow?: true;
  /// Sets up a harness this machine does not have (its Install… row); it runs in place, so the
  /// menu stays open and shows its progress (`setup`).
  setUp?(): void;
  /// This harness's own setup (harnessSetup.ts): its strip shows only under this tab.
  setup?: QuickSetup;
  /// Its Install… row installs in place (harnessSetup.ts), not on the Harnesses page.
  setUpInPlace?: boolean;
  setUpLabel?: string;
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
  const mappedBrand = brand && Object.hasOwn(TAB_OF_AGENT, brand) ? TAB_OF_AGENT[brand] : brand;
  return tabOfAgent(family.id) ?? mappedBrand ?? family.id;
};

/// Harnesses that share the Antigravity rail tab (`GEMINI_TAB`): Antigravity and legacy Gemini CLI
/// stay routes of one family tab, never a second tab. Keyed by agent (`agy`, `antigravity`,
/// `antigravity-acp`) or brand (`antigravity`). Each route still lists every model its harness
/// reports (including Claude and GPT-OSS models offered by `agy`).
const TAB_OF_AGENT: Readonly<Record<string, string>> = { antigravity: "gemini", agy: "gemini" };

const tabOfAgent = (id: string | undefined) => {
  const agent = agentKey(id);
  return agent && Object.hasOwn(TAB_OF_AGENT, agent) ? TAB_OF_AGENT[agent] : undefined;
};

/// Whether harness `id` is an Antigravity route: a route of the Gemini tab other than legacy Gemini CLI
/// (`gemini`), the route the tab prefers (`leadRoute`).
export const isAntigravityRoute = (id: string): boolean => id !== "gemini" && tabOfAgent(id) === GEMINI_TAB;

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
const TRAILING_PAREN = /\s*\([^)]*\)\s*$/;

export function familyTabs(list: readonly QuickFamily[]): QuickTab[] {
  const tabs = new Map<string, QuickTab>();
  for (let i = 0; i < list.length; i += 1) {
    const family = list[i]!;
    const key = groupKey(family);
    const tab = tabs.get(key);
    if (tab) tab.routes.push(family);
    else tabs.set(key, { key, name: family.name, routes: [family] });
  }
  const out: QuickTab[] = [];
  for (const tab of tabs.values()) {
    const routes = tab.routes;
    const routeCount = routes.length;
    if (routeCount > 1) {
      let lead = routes[0]!;
      for (let i = 0; i < routeCount; i += 1) {
        if (!routes[i]!.launch) {
          lead = routes[i]!;
          break;
        }
      }
      tab.name = lead.name.replace(TRAILING_PAREN, "") || lead.name;
    }
    // Routes of other products (Gemini CLI and Antigravity), or one product's routes in another
    // brand's tab (Antigravity alone), take the brand's name and mark, not one product's.
    if (Object.hasOwn(AGENT_BRANDS, tab.key)) {
      let mismatch = false;
      if (routeCount === 1) {
        const r0 = routes[0]!;
        mismatch = agentBrand(r0.mark ?? r0.id) !== tab.key;
      } else {
        const firstBrand = agentBrand(routes[0]!.mark ?? routes[0]!.id);
        let hasKey = firstBrand === tab.key;
        for (let i = 1; i < routeCount; i += 1) {
          const b = agentBrand(routes[i]!.mark ?? routes[i]!.id);
          if (b !== firstBrand) {
            mismatch = true;
            break;
          }
          if (b === tab.key) hasKey = true;
        }
        if (!hasKey) mismatch = true;
      }
      if (mismatch) {
        tab.name = AGENT_BRANDS[tab.key as keyof typeof AGENT_BRANDS].name;
        tab.mark = tab.key;
      }
    }
    // The Gemini/Antigravity family tab shows as Antigravity under the Antigravity mark, while
    // Gemini models themselves (chipFace.ts) and Gemini CLI keep the Gemini icon.
    if (tab.key === GEMINI_TAB) {
      tab.name = "Antigravity";
      tab.mark = "antigravity";
    }
    out.push(tab);
  }
  return cmuxUnderAgents(geminiUnderCodex(out));
}

/// cmux's own models (the plan's included ones, on this Mac the "cmux models" endpoint): their tab's key is the
/// cmux mark's brand.
const CMUX_TAB = "cmux";
const OPENCODE_TAB = "opencode";
const CLAUDE_TAB = "claude";

/// The cmux tab sits directly under Gemini (Antigravity) and over OpenCode in the default rail (Austin 2026-12-08:
/// "let's put it under antigravity harness but over opencode"). With no Gemini tab it goes directly over OpenCode,
/// else under Codex or Claude; with none of them, where the rail put it. A person's own drag order
/// (modelPickerOrder.ts) still wins over this.
function cmuxUnderAgents(tabs: QuickTab[]): QuickTab[] {
  let cmux = -1;
  let gemini = -1;
  let opencode = -1;
  let codex = -1;
  let claude = -1;
  for (let i = 0; i < tabs.length; i += 1) {
    const key = tabs[i]!.key;
    if (key === CMUX_TAB && cmux < 0) cmux = i;
    else if (key === GEMINI_TAB && gemini < 0) gemini = i;
    else if (key === OPENCODE_TAB && opencode < 0) opencode = i;
    else if (key === CODEX_TAB && codex < 0) codex = i;
    else if (key === CLAUDE_TAB && claude < 0) claude = i;
  }
  if (cmux < 0) return tabs;
  let targetIdx = -1;
  let after = true;
  if (gemini >= 0) targetIdx = gemini;
  else if (opencode >= 0) {
    targetIdx = opencode;
    after = false;
  } else if (codex >= 0) targetIdx = codex;
  else if (claude >= 0) targetIdx = claude;
  else return tabs;
  const [tab] = tabs.splice(cmux, 1);
  if (cmux < targetIdx) targetIdx -= 1;
  tabs.splice(targetIdx + (after ? 1 : 0), 0, tab!);
  return tabs;
}

const GEMINI_TAB = "gemini";
/// Codex's tab: its harnesses draw the OpenAI mark.
const CODEX_TAB = "openai";

/// The default rail puts Gemini (Antigravity) directly under Codex, above GitHub Copilot, OpenCode
/// and the rest, whatever order the catalog and this machine's installs gave (cmux#57125: "lets
/// move gemini above github copilot and on top of opencode as well.. under codex"). A person's own
/// drag order (modelPickerOrder.ts) still wins over this.
function geminiUnderCodex(tabs: QuickTab[]): QuickTab[] {
  let gemini = -1;
  let codex = -1;
  for (let i = 0; i < tabs.length; i += 1) {
    const key = tabs[i]!.key;
    if (key === GEMINI_TAB && gemini < 0) gemini = i;
    else if (key === CODEX_TAB && codex < 0) codex = i;
  }
  if (gemini < 0 || codex < 0) return tabs;
  const [tab] = tabs.splice(gemini, 1);
  if (gemini < codex) codex -= 1;
  tabs.splice(codex + 1, 0, tab!);
  return tabs;
}

/// The route a family's tab opens on: the chat's own when it runs this family and can start, else
/// the one picked last in it that lists models and can start (lastPick.ts, preferring working
/// Antigravity over legacy Gemini CLI in the Gemini/Antigravity tab even before Gemini CLI's probe
/// fails), else the first preferred route that lists models, else the first route that lists models,
/// else the route the tab is named for while the chat's own is missing here (Antigravity in the
/// Antigravity tab when neither it nor Gemini CLI is installed), else the chat's own, else the first.
function routeListsModels(route: QuickFamily): boolean {
  if (route.launch || route.note || route.unavailable) return false;
  const models = route.models;
  for (let i = 0; i < models.length; i += 1) {
    if (!models[i]!.disabled) return true;
  }
  const more = route.more;
  for (let i = 0; i < more.length; i += 1) {
    if (!more[i]!.disabled) return true;
  }
  return false;
}

export function leadRoute(tab: QuickTab, running: string | undefined): QuickFamily {
  const routes = tab.routes;
  const count = routes.length;
  if (count === 1) return routes[0]!;

  let runningRoute: QuickFamily | undefined;
  let runningReady: QuickFamily | undefined;
  for (let i = 0; i < count; i += 1) {
    const route = routes[i]!;
    if (route.id === running) {
      runningRoute ??= route;
      if (!runningReady && !route.unavailable && !route.notInstalled && !(route.id === "gemini" && route.note)) {
        runningReady = route;
      }
    }
  }
  if (runningReady) return runningReady;

  const isGeminiTab = tab.key === GEMINI_TAB;
  const lists = allocArray<boolean>(count);
  let hasWorkingAntigravity = false;
  let firstListed: QuickFamily | undefined;
  for (let i = 0; i < count; i += 1) {
    const route = routes[i]!;
    const ok = routeListsModels(route);
    lists[i] = ok;
    if (ok) {
      firstListed ??= route;
      if (isGeminiTab && route.id !== "gemini") hasWorkingAntigravity = true;
    }
  }

  const recentCandidates: string[] = [];
  let firstPreferredListed: QuickFamily | undefined;
  for (let i = 0; i < count; i += 1) {
    const route = routes[i]!;
    if (hasWorkingAntigravity && route.id === "gemini") continue;
    if (lists[i]) {
      firstPreferredListed ??= route;
      recentCandidates.push(route.id);
    }
  }

  // Coming back to a family opens on the route last picked in it (after a turn on OpenCode, the
  // Claude Code route the person ran before, not the tab's first), while that route still lists models.
  const recent = recentCandidates.length > 0 ? lastHarnessOf(recentCandidates) : undefined;
  if (recent !== undefined) {
    for (let i = 0; i < count; i += 1) {
      const route = routes[i]!;
      if (hasWorkingAntigravity && route.id === "gemini") continue;
      if (route.id === recent) return route;
    }
  }
  if (firstPreferredListed) return firstPreferredListed;
  if (firstListed) return firstListed;

  // A tab that lists nothing says "<tab name> not installed" or "Signed out" over its shown route's
  // Install…/Log In, so that route must be the one the tab represents: in the Antigravity tab both
  // `gemini` and `antigravity` display the name "Antigravity", so matching by `route.name === tab.name`
  // falsely selected legacy `gemini` whenever Antigravity was signed out, checking, or uninstalled.
  let named: QuickFamily | undefined;
  if (isGeminiTab) {
    let installedAntigravity: QuickFamily | undefined;
    let firstAntigravity: QuickFamily | undefined;
    for (let i = 0; i < count; i += 1) {
      const route = routes[i]!;
      if (!route.launch && route.id !== "gemini") {
        firstAntigravity ??= route;
        if (!route.notInstalled) {
          installedAntigravity = route;
          break;
        }
      }
    }
    if (!runningRoute || runningRoute.notInstalled) {
      named = installedAntigravity ?? firstAntigravity;
    } else if (runningRoute.id === "gemini" && (runningRoute.note || runningRoute.unavailable)) {
      named = installedAntigravity;
    }
  } else if (!runningRoute || runningRoute.notInstalled) {
    for (let i = 0; i < count; i += 1) {
      const route = routes[i]!;
      if (!route.launch && route.name === tab.name) {
        named = route;
        break;
      }
    }
  }

  if (named) return named;
  if (runningRoute) return runningRoute;
  for (let i = 0; i < count; i += 1) {
    const route = routes[i]!;
    if (!route.launch && !route.note) return route;
  }
  return routes[0]!;
}

const INTERNAL_TRANSPORT_ROUTE = /(?:^|[-_])(?:acp|app-server|stdio)$|\((?:acp|app-server|stdio)\)\s*$/i;
const SR2_ROUTE = /(?:^|[-_])sr2(?:$|[-_])|\bsr2\b/i;

const isInternalTransportRoute = (route: QuickFamily): boolean =>
  INTERNAL_TRANSPORT_ROUTE.test(route.id) || INTERNAL_TRANSPORT_ROUTE.test(route.name);

const isSr2Route = (route: QuickFamily): boolean => SR2_ROUTE.test(route.id) || SR2_ROUTE.test(route.name);

/// Sibling routes of `tab` that can be switched to beside `ownerId`: only exposed for SR2 setups
/// (hiding internal protocol transports such as `(acp)` and `(app-server)` and non-SR2 sibling
/// harnesses so the accounts view stays focused on accounts). A named launch entry whose probe
/// failed stays: it keeps its one-click launch (review of #27692), only its stale rows are hidden.
export function otherTabRoutes(tab: QuickTab | undefined, ownerId: string | undefined): QuickFamily[] {
  if (!tab || tab.routes.length <= 1) return [];
  const owner = tab.routes.find((route) => route.id === ownerId);
  const hasWorkingAntigravity =
    tab.key === GEMINI_TAB &&
    tab.routes.some(
      (route) => route.id !== "gemini" && !route.unavailable && !route.notInstalled && !route.setUp && !route.logIn,
    );
  const candidates = tab.routes.filter(
    (route) =>
      route.id !== ownerId &&
      !route.notInstalled &&
      !route.setUp &&
      (!route.unavailable || route.launch) &&
      !route.logIn &&
      !(hasWorkingAntigravity && route.id === "gemini") &&
      !isInternalTransportRoute(route),
  );
  const hasSr2 = (owner ? isSr2Route(owner) : false) || candidates.some(isSr2Route);
  if (!hasSr2) return [];
  return candidates;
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
  /// False when the harness refused the launch (signed out, needs setup): the menu stays open.
  onLaunch?(id: string): boolean | void;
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

/// Every model name the models column can show (each tab's models and its Legacy ones), a short tag
/// ("New") with its name, once each and sorted: the menu's default width fits the widest. Longer row
/// notes (the Cloud plan's "Included · Non-ZDR (1.5x)", which carry `tagTitle` or run longer than a
/// short badge) never widen the menu: they take the room left in the row and end in an ellipsis
/// (`quickModelColumns.css`). Sorted, so a star on or off (a name in or out of Starred, the rail's
/// first tab) never measures the menu again (Lucas 2026-11-28: an unstar changed the menu's size).
export function menuSizeNames(list: readonly QuickFamily[]): string[] {
  const seen = new Set<string>();
  for (let i = 0; i < list.length; i += 1) {
    const family = list[i]!;
    const models = family.models;
    for (let j = 0; j < models.length; j += 1) {
      const model = models[j]!;
      seen.add(model.tag && !model.tagTitle && model.tag.length <= 8 ? `${model.name}  ${model.tag}` : model.name);
    }
    const more = family.more;
    for (let j = 0; j < more.length; j += 1) {
      const model = more[j]!;
      seen.add(model.tag && !model.tagTitle && model.tag.length <= 8 ? `${model.name}  ${model.tag}` : model.name);
    }
  }
  return Array.from(seen).sort();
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
  if (found.length === 0) return [];
  // A model family's routes share one heading, the tab's: a model several routes run is listed
  // once, from the route its tab opens on, so search shows no transport as a harness either.
  const nonStarred: QuickFamily[] = [];
  for (let i = 0; i < rail.length; i += 1) {
    const family = rail[i]!;
    if (!family.starred) nonStarred.push(family);
  }
  const tabs = familyTabs(nonStarred);
  const tabKeyOf = new Map<string, string>();
  type GroupBucket = {
    id: string;
    name: string;
    tab?: QuickTab;
    lead?: string;
    leadResolved: boolean;
    rows?: QuickModel[];
    seen?: Map<string, number>;
  };
  const groups = new Map<string, GroupBucket>();
  for (let i = 0; i < tabs.length; i += 1) {
    const tab = tabs[i]!;
    for (let j = 0; j < tab.routes.length; j += 1) {
      tabKeyOf.set(tab.routes[j]!.id, tab.key);
    }
    groups.set(tab.key, {
      id: tab.key,
      name: tab.name,
      tab,
      leadResolved: false,
    });
  }
  for (let i = 0; i < found.length; i += 1) {
    const row = found[i]!;
    const key = tabKeyOf.get(row.family) ?? row.family;
    let group = groups.get(key);
    if (!group) {
      group = { id: key, name: row.harness ?? row.family, leadResolved: true };
      groups.set(key, group);
    }
    if (!group.rows) {
      group.rows = [row];
      group.seen = new Map([[row.id, 0]]);
      continue;
    }
    const at = group.seen!.get(row.id);
    if (at === undefined) {
      group.seen!.set(row.id, group.rows.length);
      group.rows.push(row);
    } else {
      if (!group.leadResolved) {
        group.lead = leadRoute(group.tab!, running).id;
        group.leadResolved = true;
      }
      if (row.family === group.lead && group.rows[at]!.family !== group.lead) {
        group.rows[at] = row;
      }
    }
  }
  // A family whose harness a pick must set up first comes after the ready ones (QuickModel `rank`);
  // among those, a family the query names or whose catalog lists what it named first (`tier`), each
  // in rail order.
  const ranked: Array<{ group: QuickSearchGroup; index: number; rank: number }> = [];
  let index = 0;
  for (const bucket of groups.values()) {
    const rows = bucket.rows;
    if (!rows || rows.length === 0) continue;
    let note: string | undefined;
    let minRank = Infinity;
    let minTier = Infinity;
    for (let i = 0; i < rows.length; i += 1) {
      const row = rows[i]!;
      if (note === undefined && row.setupNote) note = row.setupNote;
      const r = row.rank ?? 0;
      if (r < minRank) minRank = r;
      const t = row.tier ?? 0;
      if (t < minTier) minTier = t;
    }
    // A tab's routes' matches merged: ordered as one harness's are (modelRank.ts).
    const ordered =
      rows.length > 1
        ? (newestFirst(
            rows,
            (row) => row.name,
            (row) => row.match ?? 0,
          ) as QuickModel[])
        : rows;
    const out: QuickSearchGroup = note
      ? { id: bucket.id, name: bucket.name, note, rows: ordered }
      : { id: bucket.id, name: bucket.name, rows: ordered };
    ranked.push({ group: out, index, rank: minRank * 32 + minTier });
    index += 1;
  }
  if (ranked.length > 1) {
    ranked.sort((a, b) => a.rank - b.rank || a.index - b.index);
  }
  const result = allocArray<QuickSearchGroup>(ranked.length);
  for (let i = 0; i < ranked.length; i += 1) result[i] = ranked[i]!.group;
  return result;
}

/// The rows of a group that another row of it would read the same as (name and detail): they also
/// show their model id, so "GPT-6.1 Sol · OpenRouter" twice is two tellable rows.
export function twinRows(groups: readonly QuickSearchGroup[]): Set<QuickModel> {
  const twins = new Set<QuickModel>();
  for (let i = 0; i < groups.length; i += 1) {
    const rows = groups[i]!.rows;
    if (rows.length <= 1) continue;
    const seen = new Map<string, QuickModel>();
    for (let j = 0; j < rows.length; j += 1) {
      const row = rows[j]!;
      const key = `${row.name}\u0000${row.harness ?? row.family}\u0000${row.hint ?? row.provider ?? ""}`;
      const first = seen.get(key);
      if (first) twins.add(first).add(row);
      else seen.set(key, row);
    }
  }
  return twins;
}
/// The running model's row when several providers serve it: the running offer may be another
/// provider's than the row lands, when the running one is unavailable.
export const runsOffers = (model: Pick<QuickModel, "id" | "offers">, current: string | undefined) =>
  !!model.offers?.some((offer) => offer.id === current);

export async function applySessionAccountPick(
  accounts: ChatAccounts,
  sessionId: string,
  routeId: string | null,
  targetFamily: string | undefined,
): Promise<boolean> {
  try {
    await accounts.set(sessionId, routeId);
    if (targetFamily && accounts.setDefault) {
      await accounts.setDefault(targetFamily, routeId).catch(() => undefined);
    }
    return true;
  } catch (error) {
    console.warn("account menu: switching the chat's account failed", error);
    // The chat may run on it already: an account just signed in becomes its family's default
    // (acpmux account_sign_in.rs), so a chat with no route of its own is on it. Not a failure then.
    const now = await accounts.list(sessionId).catch(() => undefined);
    return routeId !== null && now?.active === routeId;
  }
}

// Only these stable labels go to diagnostics, never account names, paths, or RPC messages.
function familyAccountSwitchFailure(error: unknown): string {
  const { code, reason } =
    typeof error === "object" && error !== null ? (error as { code?: unknown; reason?: unknown }) : {};
  if (reason === "route.not_found" || reason === "route.unavailable" || reason === "route.invalid")
    return reason;
  switch (code) {
    case "transport.method_refused":
    case -32601:
      return "method_unavailable";
    case "transport.intent_invalid":
    case -32602:
      return "request_refused";
    case "native.timed_out":
    case "transport.timed_out":
      return "timed_out";
    case -32603:
      return "daemon_error";
    default:
      return "unknown";
  }
}

export async function applyFamilyAccountPick(
  accounts: ChatAccounts,
  targetFamily: string,
  routeId: string | null,
): Promise<boolean> {
  if (!accounts.setDefault) return false;
  try {
    await accounts.setDefault(targetFamily, routeId);
    return true;
  } catch (error) {
    // The daemon may have saved the family default before the response failed. An inherited global
    // route or another family's binding is not proof. A clear cannot be proven by this list.
    if (routeId !== null && accounts.listFamily) {
      const current = await accounts.listFamily(targetFamily).catch(() => undefined);
      if (current?.family === targetFamily && current.scope === "family" && current.active === routeId) return true;
    }
    console.warn("account menu: setting the family default failed", familyAccountSwitchFailure(error));
    return false;
  }
}

/// The chat's (or family's) accounts, read each time the menu opens (acpmux holds them; nothing
/// polls), and a pick that switches the chat or family default. A refused switch (acpmux's
/// route.unavailable, a route of another family) stays named on the Account row until a switch
/// succeeds or the chat/family changes.
export function useAccountList(open: boolean, account: QuickMenu["account"], requestedFamily?: string) {
  const sessionId = account?.sessionId;
  const accounts = account?.accounts;
  const family = sessionId ? undefined : (requestedFamily ?? account?.family);
  const scopeKey = sessionId ? `s:${sessionId}` : family ? `f:${family}` : undefined;
  const [list, setList] = useSessionScopedState<ChatAccountList | undefined>(scopeKey, undefined);
  const [failed, setFailed] = useSessionScopedState(scopeKey, false);
  const [switchFailed, setSwitchFailed] = useSessionScopedState(scopeKey, false);
  const [reloadTick, setReloadTick] = useState(0);
  // An account was picked here for this chat: the sign-in the chat last reported (`signIn`) is the
  // one before the switch until its agent restarts on the new one.
  const [picked, setPicked] = useSessionScopedState(scopeKey, false);
  useEffect(() => {
    if (!open || !accounts) return;
    if (sessionId) {
      let live = true;
      setFailed(false);
      accounts.list(sessionId).then(
        (next) => live && setList(next),
        () => live && setFailed(true),
      );
      return () => {
        live = false;
      };
    }
    if (family && accounts.listFamily) {
      let live = true;
      setFailed(false);
      accounts.listFamily(family).then(
        (next) => live && setList(next),
        () => live && setFailed(true),
      );
      return () => {
        live = false;
      };
    }
    return undefined;
  }, [open, sessionId, family, accounts, reloadTick, setFailed, setList]);
  const reload = () => setReloadTick((tick) => tick + 1);
  // The chat/family the latest pick was for: a late answer for another chat changes nothing here.
  const pickFor = useRef(scopeKey);
  // Another chat's or family's accounts never show for this one (state above is scoped to scopeKey).
  useEffect(() => {
    pickFor.current = scopeKey;
  }, [scopeKey]);
  const pick = async (routeId: string | null): Promise<boolean> => {
    if (!accounts) return false;
    const forScope = scopeKey;
    if (sessionId) {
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
      // Tab, a switch back from another harness, a relaunch): acpmux's family binding, once this
      // chat moved. Returning to built-in (`null`) also clears the family binding so it does not
      // override the built-in CLI login.
      const targetFamily = list?.family ?? requestedFamily ?? account?.family;
      const ok = await applySessionAccountPick(accounts, sessionId, routeId, targetFamily);
      if (pickFor.current === forScope) {
        if (ok) {
          setSwitchFailed(false);
        } else {
          setSwitchFailed(true);
          // Read where the chat really is at once, so the rows never fall back to the CLI login alone.
          setReloadTick((tick) => tick + 1);
        }
      }
      return ok;
    }
    const targetFamily = list?.family ?? family;
    if (!targetFamily || !accounts.setDefault) return false;
    setPicked(true);
    // Shown as picked at once; a failed switch reads the list again below.
    setList((old) =>
      old
        ? {
            ...old,
            ...(routeId ? { active: routeId, scope: "family" } : { active: undefined, scope: undefined }),
          }
        : old,
    );
    const ok = await applyFamilyAccountPick(accounts, targetFamily, routeId);
    if (pickFor.current === forScope) {
      if (ok) {
        setSwitchFailed(false);
        // Again after the switch: a list read that was running when the person picked can land in
        // between with the old account active.
        setList((old) =>
          old
            ? {
                ...old,
                ...(routeId ? { active: routeId, scope: "family" } : { active: undefined, scope: undefined }),
              }
            : old,
        );
      } else {
        setSwitchFailed(true);
        setReloadTick((tick) => tick + 1);
      }
    }
    return ok;
  };
  return { list, failed, switchFailed, picked, pick, reload };
}
