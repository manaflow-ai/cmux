import type { ChipFace } from "./chipFace";
// The composer model picker's props, combos and height bounds (ModelPicker.tsx).
import type { AcpmuxSnapshot } from "./model";
import type { Choice, Combo } from "./composerPickerModel";
import type { QuickMenuExtras } from "./QuickModelMenu";
import type { QuickFamily, QuickSetup, UsedLook } from "./quickModelMenuModel";
import type { SetupPick } from "./harnessSetup";
import type { PickerProfile } from "./pickerProfiles";
import type { SessionAuth } from "./sessionAuth";
import type { ClaudeConnectRowProps } from "./claudeConnect";
import type { SearchWords } from "./modelQuery";
import type { InferenceDraftTarget } from "./cloudV2Inference";

/// From ComposerPickers. Picks go through `onLand` (model, then effort once the agent reports it) and `onEffort`.
export type ModelPickerProps = {
  /// `top`: the harness's own model-menu order; other models fold under More models.
  /// `notInstalled`: a catalog harness missing here; it lists, but its models cannot start.
  /// `mark`: the brand an entry's tab and account corner draw when it is not its id's (a Cloud v2 chat's entry is
  /// the bridge harness under its agent's mark, cloudV2.ts `cloudV2PickerEntries`).
  catalog: (AcpmuxSnapshot["catalog"][number] & {
    top?: readonly string[];
    notInstalled?: true;
    mark?: string;
    /// What the entry's models run on when that is no login of the harness's ("Included with your plan").
    accountName?: string;
  })[];
  /// A status and an action for the cmux tab when there is no runnable entry.
  cmuxAccess?: QuickFamily;
  harness?: string;
  model?: string;
  /** The model the chip names before the session reports one (harness default or last pick); the menu checks it and its level as running. */
  predictedModel?: string;
  label: string;
  /// The current chat or New Tab target's auth, never host-wide cached health.
  sessionAuth?: SessionAuth;
  onSessionLogin?(): void;
  onSessionAuthRefresh?(): void;
  /// The chip's row variants (composerRowFit.ts): `short` is the name without vendor ("Opus 5.5"), `family` ("Opus") for a narrow row, `title` the tooltip of the mark-only chip. Off the row the chip shows `label`.
  chip?: { short?: string; family?: string; title?: string };
  /// A harness switch in flight (`harness` names another): the chip draws this harness's mark and name until it starts.
  switching?: { harness: string; name: string; mark?: string };
  detail?: string;
  /// The chip's logo, name and effort as one value (chipFace.ts). When given, the chip draws it; `label`, `detail` and `detailShort` then only feed the menu.
  face?: ChipFace;
  /// Context used ("42% of context used"), shown in the chip tooltip: the compact controls row has no context ring (hq#1957 item 15).
  usage?: string;
  /// The model the agent's default resolves to, when known: the "Default" row draws as that model with a "Default" hint.
  resolvedDefault?: string;
  efforts: Choice[];
  effort?: string;
  /// The viewer's recent combos, newest first (any harness; the picker keeps this harness's).
  recents: Combo[];
  /// The delivered catalog's search words (modelQuery.ts `SearchWords`): other spellings of efforts and
  /// modes, and models' other names, added to the built-in ones.
  searchWords?: SearchWords;
  /** Both the compact menu and the full picker may open from a shortcut. */
  onPickerOpen?(): void;
  onLand(model: string, effort?: string, inferenceMode?: "free" | "free_zdr" | "zdr", useCredits?: true): void;
  /** Exact unsent inference route for this picker. Paid ZDR is selected only for this route. */
  inferenceTarget?: InferenceDraftTarget;
  /** Picker entry that owns the target route, used to avoid model-id collisions across families. */
  inferenceEntry?: string;
  onEffort(value: string): void;
  fastMode?: {
    name: string;
    currentValue?: string;
    onValue: string;
    offValue: string;
    onLabel: string;
    offLabel: string;
    lastOnValue?: string;
    values?: readonly string[];
    choices?: readonly { value: string; name?: string }[];
    onPick(value: string): void;
  };
  /** Refreshes the host-backed model catalog; the host owns transport and live events. */
  catalogRefresh?: CatalogRefreshState;
  onHarness?(harness: string): void;
  /// One pick of a model with the effort and fast mode a typed query named ("gpt medium fast"); another harness starts a new chat there, then applies the rest.
  onCombo?(combo: ModelCombo): void;
  /// Pointer or keyboard rests on a harness row (undefined: menu closed), for acpmux's prewarm hint (harnessSwitch.ts).
  onHarnessHint?(harness: string | undefined): void;
  /// Enables the chat folder's profile `id` from `folder` (a "needs Enable" row). Called from the click or key handler itself: the host's confirmation needs the gesture.
  onHarnessEnable?(folder: string, id: string): void;
  /// Add harness…, the menu's last row: the pane's Harnesses page, in place (cx-uj5g8).
  onAddAgent?(): void;
  /// That row's text when not Add harness…: with Cloud picked, "Set up more for Cloud…" opens Settings > Cloud (cloudPickerEntries.ts).
  addAgentLabel?: string;
  /// A pick of a model whose harness needs setup here (not installed or signed out): the composer installs, signs in, then starts the chat (harnessSetup.ts). With it, search finds those models too; without it their rows are inert and the tab offers Install… or Log In.
  onSetUpPick?(pick: SetupRequest): void;
  /// Each harness being set up (harnessSetup.ts), keyed by acpmux harness id: its progress shows
  /// under its own tab only, so another tab shows its own state while it installs.
  setups?: Readonly<Record<string, QuickSetup>>;
  /// The chat has started, so its harness is fixed, as in Claude Code (Leo 2026-10-19): the menu lists `harness`'s models only, with search and More models, no rail, Starred tab or Add harness…. A New Tab or a chat with no message yet leaves it unset.
  harnessFixed?: boolean;
  /// With `harnessFixed`, a started chat can fork to another harness (Leo 2026-10-22: "need to be
  /// able to switch to different harnesses, can expose as fork"). Menus list models of the chat's harness and each profile in `targets` (continueTargets), pickable as in a New Tab (Leo 2026-11-06: "it should only need to necessarily fork when you
  /// enter a message on that new model"): another harness's model goes through `onCombo`, held for the next message (forkHold.ts); a launch route (another account) goes through `hold` with the acpmux profile id. `held`: the held pick, drawn with a fork mark and checked in menus; `harness` is its acpmux id, `name` its harness's name. `used`: how menus mark what the chat ran (QuickModelMenu UsedMark); the gallery compares versions, the composer draws `glyph`.
  fork?: {
    targets: ReadonlySet<string>;
    /// `name`: the launch route's menu label, for a profile with no catalog entry.
    hold(harness: string, name?: string): void;
    held?: { harness: string; model?: string; effort?: string; fast?: boolean; name: string };
    used?: UsedLook;
  };
  /// Installed acpmux profiles per catalog entry id (pickerProfiles.ts), shown as named harness entries. An entry with none is its own profile.
  profiles?: Readonly<Record<string, readonly PickerProfile[]>>;
  /// A short note per harness in place of "New chat" (one that failed to start).
  harnessNotes?: Readonly<Record<string, string>>;
  /// Harnesses this Mac's acpmux found signed out, by acpmux id, with each login command (cx-ae9eb). Their tab dims and lists Log In instead of models, so no pick starts a chat that fails on its first turn.
  signedOut?: Readonly<Record<string, string>>;
  /// Runs a signed-out harness's login (its Log In row).
  onLogIn?(harness: string, login: string): void;
  /// With no Claude connection serving Cloud, the Claude section's Connect row (ClaudeConnectRow.tsx, claudeConnect.ts); the composer holds its dialog.
  claudeConnect?: ClaudeConnectRowProps;
  /// The compact menu a chip click opens (QuickModelMenu). Every composer passes it (Leo
  /// 2026-10-20: one model button); the full picker is its More models row. Without it the chip opens the full picker directly. With it the chip draws `detail` after the model, no chevron.
  quick?: QuickMenuExtras;
  /** A manifest contributes presentation only; choices and picks still come from this session. */
  reasoningMenu?: "column" | "separate";
  /// The effort's short name ("Med") for the compact chip in a narrow row (composerRowFit.ts).
  detailShort?: string;
  /// Room in px left of the open menu for its submenus (`menuRoom`). Tests pass a number instead of real layout.
  measureRoom?(menu: HTMLElement): number;
};

export type ModelCombo = {
  harness: string;
  model: string;
  effort?: string;
  fast?: boolean;
  inferenceMode?: "free" | "free_zdr" | "zdr";
  useCredits?: true;
};

export type CatalogRefreshState = {
  status?: "idle" | "fetching" | "updated" | "error";
  date?: string;
  refresh(): void | Promise<void>;
  /** How long a Refresh models may run before the button reads failed and can be pressed again
   *  (default `CATALOG_REFRESH_BOUND_MS`). */
  boundMs?: number;
};

/** Refresh models re-probes every agent (each probe is bounded at 60 s by acpmux, after its
 *  start waits): an answer later than this reads as failed, so Refresh is never stuck disabled. */
export const CATALOG_REFRESH_BOUND_MS = 120_000;

/// Fallback until the anchor measures its room; once measured, the picker uses all available height.
const MODEL_PICKER_INITIAL_HEIGHT = 480;
/// Shortest open picker: the search field and about six rows. Less room, or a list loading after open, never collapses it (Lawrence 2026-10-13). It opens on the chip side with this much room (`useUiAnchor` `minHeight`; Leo: the menu stays inside the page). If neither side has it, it opens below and the page scrolls; above, it ran off the window top (New Tab chip, 94 px).
export const MODEL_PICKER_MIN_HEIGHT = 220;

/// The agent pane's chat column: menus and submenus stay inside it, never over the session rail, summary column or sidebar (a composer outside one keeps to the window).
export const CHAT_COLUMN = ".acpmux-main";

/// Open picker height bounds: at most the anchor's `room` (when known); at least MODEL_PICKER_MIN_HEIGHT when it fits, or its height at open (`opened`), so a narrowing search doesn't shrink it but a later-loading list can grow it.
export function pickerHeightBounds(
  room: unknown,
  opened: number | undefined,
  floor = 0,
): { maxHeight: number; minHeight: number } {
  const maxHeight = typeof room === "number" && Number.isFinite(room) ? Math.max(0, room) : MODEL_PICKER_INITIAL_HEIGHT;
  const minHeight = Math.min(maxHeight, Math.max(MODEL_PICKER_MIN_HEIGHT, opened ?? 0, floor));
  return { maxHeight, minHeight };
}

const LOCAL_HEIGHT_KEY = "cmux.acpmux.localPickerHeight";
let cachedLocalHeight: { raw: string | null; height: number } | undefined;

/// The height the This Mac picker last opened at. The Cloud picker opens at least this tall, so a Connect-only family keeps the local height; before any local open, MODEL_PICKER_INITIAL_HEIGHT. Both stay within the anchor's room (pickerHeightBounds).
export function cloudPickerFloor(): number {
  try {
    const raw = localStorage.getItem(LOCAL_HEIGHT_KEY);
    if (cachedLocalHeight && cachedLocalHeight.raw === raw) return cachedLocalHeight.height;
    const saved = Number(raw);
    const height = Number.isFinite(saved) && saved >= MODEL_PICKER_MIN_HEIGHT ? saved : MODEL_PICKER_INITIAL_HEIGHT;
    cachedLocalHeight = { raw, height };
    return height;
  } catch {
    return MODEL_PICKER_INITIAL_HEIGHT;
  }
}

export function rememberLocalPickerHeight(height: number): void {
  if (!Number.isFinite(height) || height < MODEL_PICKER_MIN_HEIGHT) return;
  const rounded = Math.round(height);
  const raw = String(rounded);
  try {
    if (localStorage.getItem(LOCAL_HEIGHT_KEY) === raw) {
      cachedLocalHeight = { raw, height: rounded };
      return;
    }
    localStorage.setItem(LOCAL_HEIGHT_KEY, raw);
    cachedLocalHeight = { raw, height: rounded };
  } catch {
    // Blocked storage: the Cloud picker uses the initial height.
  }
}

/// What `ModelPickerProps.onSetUpPick` gets: the model and harness, whether it's installed here, and the login acpmux named if signed out.
export type SetupRequest = SetupPick & { notInstalled: boolean; login?: string };
