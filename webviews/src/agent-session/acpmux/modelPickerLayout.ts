import type { ChipFace } from "./chipFace";
// The composer's model picker's props, the combos it lands, and its height bounds (ModelPicker.tsx).
import type { AcpmuxSnapshot } from "./model";
import type { Choice, Combo } from "./composerPickerModel";
import type { QuickMenuExtras } from "./QuickModelMenu";
import type { QuickSetup, UsedLook } from "./quickModelMenuModel";
import type { SetupPick } from "./harnessSetup";
import type { PickerProfile } from "./pickerProfiles";
import type { SessionAuth } from "./sessionAuth";
import type { ClaudeConnectRowProps } from "./claudeConnect";

/// What the picker gets from ComposerPickers. Picks go through `onLand` (model, then its effort
/// once the agent reports that model) and `onEffort`.
export type ModelPickerProps = {
  /// `top`: the harness's own model-menu order, when reported; other models fold under More models.
  /// `notInstalled`: a catalog harness this machine does not have; it lists, its models cannot start.
  catalog: (AcpmuxSnapshot["catalog"][number] & { top?: readonly string[]; notInstalled?: true })[];
  harness?: string;
  model?: string;
  /** The model the chip names before the session reports one (the harness default, or the last
   *  pick): the model menu checks it and its level as the running model. */
  predictedModel?: string;
  /// The chip's text: the current model's name, or its id when the catalog doesn't list it.
  label: string;
  /// The current chat or New Tab target's auth, never host-wide cached health.
  sessionAuth?: SessionAuth;
  onSessionLogin?(): void;
  onSessionAuthRefresh?(): void;
  /// What the composer's controls row draws in the chip (composerRowFit.ts): the name without its
  /// vendor ("Opus 5.5") and its family ("Opus") for a narrow row; `title` names the model in the
  /// tooltip of the row's mark-only chip. Away from the row the chip shows `label`.
  chip?: { short?: string; family?: string; title?: string };
  /// A harness switch in flight the chat does not run yet (`harness` names another): the chip draws
  /// this harness's mark and name until it starts; one `harness` already names draws its model.
  switching?: { harness: string; name: string; mark?: string };
  /// The chip's secondary text after the model: the chosen effort, when it is not the default.
  detail?: string;
  /// The chip's logo, name and effort as one value (chipFace.ts). When given, it is what the chip
  /// draws (a switch to a harness `harness` does not name yet still draws that harness); `label`, `detail` and
  /// `detailShort` then only feed the menu.
  face?: ChipFace;
  /// How much of the context window the chat has used ("42% of context used"), shown in the
  /// chip's tooltip: the controls row draws no context ring (hq#1957 item 15 compact row).
  usage?: string;
  /// The name of the model the agent's default resolves to, when known: the "Default" row draws
  /// as that model with a "Default" hint.
  resolvedDefault?: string;
  efforts: Choice[];
  effort?: string;
  /// The viewer's recent combos, newest first (any harness; the picker keeps this harness's).
  recents: Combo[];
  onLand(model: string, effort?: string): void;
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
  /// Starts a new chat in another harness; without it, other harnesses are not offered.
  onHarness?(harness: string): void;
  /// One pick of a model with the effort and fast mode a typed query named ("gpt medium fast"),
  /// in this harness or another (which starts a new chat there, then applies the rest).
  onCombo?(combo: ModelCombo): void;
  /// The pointer or keyboard rests on a harness row (undefined: the menu closed), for acpmux's
  /// prewarm hint (harnessSwitch.ts).
  onHarnessHint?(harness: string | undefined): void;
  /// Enables the chat folder's profile `id` from `folder` (a "needs Enable" row's pick). Called
  /// from the click or key handler itself: the host's confirmation needs the gesture.
  onHarnessEnable?(folder: string, id: string): void;
  /// Add harness…, the menu's last row: the pane's Harnesses page, in place (cx-uj5g8).
  onAddAgent?(): void;
  /// That row's text when it is not Add harness…: with Cloud picked it opens Settings > Cloud
  /// (cloudPickerEntries.ts), "Set up more for Cloud…".
  addAgentLabel?: string;
  /// A pick of a model whose harness needs setting up here (not installed, or signed out): the
  /// composer installs it in place, signs it in and then starts the chat on the model
  /// (harnessSetup.ts). With it, the search finds those harnesses' models too; without it their
  /// rows are inert and their tab offers Install… or Log In.
  onSetUpPick?(pick: SetupRequest): void;
  /// What that setup is doing: the compact menu's setup strip.
  setup?: QuickSetup;
  /// The chat has started, so its harness is fixed, as in Claude Code (Leo 2026-10-19): the menu
  /// lists `harness`'s models alone, with search and More models, and no harness rail, Starred tab
  /// or Add harness…; the compact menu draws no rail either. A New Tab or a chat with no message
  /// yet leaves it unset and keeps the whole rail.
  harnessFixed?: boolean;
  /// With `harnessFixed`, the started chat can fork to another harness (Leo 2026-10-22: "need to be
  /// able to switch to different harnesses, can expose as fork"). The menus then list the models of
  /// the chat's own harness and of each profile in `targets` (continueTargets), browsable and
  /// pickable as a New Tab's (Leo 2026-11-06: "it should only need to necessarily fork when you
  /// enter a message on that new model"): a pick of another harness's model goes through
  /// `onCombo`, which holds it for the next message (forkHold.ts), and a launch route (another
  /// account of any harness) through `hold`, with the acpmux profile id. `held`: the held pick,
  /// which the chip draws with a fork mark and the menus check, `harness` its acpmux id, `name` its
  /// harness's name. `used`: how the menus mark what the chat ran (QuickModelMenu UsedMark); the
  /// gallery compares versions, the composer draws `glyph`.
  fork?: {
    targets: ReadonlySet<string>;
    /// `name`: the launch route's label in the menu, for a profile with no catalog entry of its own.
    hold(harness: string, name?: string): void;
    held?: { harness: string; model?: string; effort?: string; fast?: boolean; name: string };
    used?: UsedLook;
  };
  /// The installed acpmux profiles each catalog entry stands for, by its id (pickerProfiles.ts): the
  /// launch configurations shown as named harness entries. An entry with none listed is its own profile.
  profiles?: Readonly<Record<string, readonly PickerProfile[]>>;
  /// A short note per harness in place of "New chat" (a harness that failed to start).
  harnessNotes?: Readonly<Record<string, string>>;
  /// The harnesses this Mac's acpmux found signed out, by acpmux id, with each one's login
  /// command (cx-ae9eb). Their rail tab dims and lists Log In in place of models; none of their
  /// models can be picked, so a pick never starts a chat that fails on its first turn.
  signedOut?: Readonly<Record<string, string>>;
  /// Runs a signed-out harness's login (its Log In row).
  onLogIn?(harness: string, login: string): void;
  /// With no Claude connection that serves Cloud, the Claude section's Connect row
  /// (ClaudeConnectRow.tsx, claudeConnect.ts); the composer holds its dialog.
  claudeConnect?: ClaudeConnectRowProps;
  /// The compact menu a click on the chip opens (QuickModelMenu). Every composer passes it (Leo
  /// 2026-10-20: one model button); the full picker is its More models row. Without it (a picker
  /// on its own) the chip opens the full picker at once. With it the chip draws `detail` (the
  /// effort) after the model and no chevron.
  quick?: QuickMenuExtras;
  /** A manifest contributes presentation only. All choices and picks still come from this session. */
  reasoningMenu?: "column" | "separate";
  /// The effort's short name ("Med") the compact chip shows in a narrow row (composerRowFit.ts).
  detailShort?: string;
  /// The room, in px, left of the open menu for its submenus (`menuRoom`). Tests pass a
  /// number in place of real layout.
  measureRoom?(menu: HTMLElement): number;
};

export type ModelCombo = { harness: string; model: string; effort?: string; fast?: boolean };

export type CatalogRefreshState = {
  status?: "idle" | "fetching" | "updated" | "error";
  /** ISO timestamp for the catalog copy shown by the picker. */
  date?: string;
  refresh(): void | Promise<void>;
};

/// A fallback while the anchor has not measured its available room yet. Once measured, the
/// picker uses all the available height, with no fixed cap.
const MODEL_PICKER_INITIAL_HEIGHT = 480;
/// The shortest the open picker gets: the search field and about six model rows. A chip with less
/// room than this, or a list that loads after the menu opened, never collapses the menu to its
/// search field (Lawrence 2026-10-13). The menu opens on the side of the chip that has this much
/// room (`useUiAnchor` `minHeight`; Leo: the menu stays inside the page). Only when neither side
/// has it does it open below and run past the room, where the page scrolls to it; above, it ran off
/// the top of the window (the New Tab chip's menu, 94 px).
export const MODEL_PICKER_MIN_HEIGHT = 220;

/// The agent pane's chat column: the model menus and their submenus stay inside it, never over the
/// session rail, summary column or sidebar beside it (a composer outside one keeps to the window).
export const CHAT_COLUMN = ".acpmux-main";

/// The open picker's height bounds: at most the anchor's room (`room`, when known); at least
/// MODEL_PICKER_MIN_HEIGHT when that fits, or its height when it
/// opened (`opened`), so a narrowing search does not shrink it, while a list that loads later can
/// still grow it.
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

/// The height the This Mac picker last opened at. The Cloud picker opens at least this tall, so a
/// family that shows only its Connect row keeps the local picker's default height; before any local
/// open it uses MODEL_PICKER_INITIAL_HEIGHT. Both stay inside the anchor's room (pickerHeightBounds).
export function cloudPickerFloor(): number {
  try {
    const saved = Number(localStorage.getItem(LOCAL_HEIGHT_KEY));
    return Number.isFinite(saved) && saved >= MODEL_PICKER_MIN_HEIGHT ? saved : MODEL_PICKER_INITIAL_HEIGHT;
  } catch {
    return MODEL_PICKER_INITIAL_HEIGHT;
  }
}

/// Records the This Mac picker's opened height for cloudPickerFloor.
export function rememberLocalPickerHeight(height: number): void {
  if (!Number.isFinite(height) || height < MODEL_PICKER_MIN_HEIGHT) return;
  try {
    localStorage.setItem(LOCAL_HEIGHT_KEY, String(Math.round(height)));
  } catch {
    // Blocked storage: the Cloud picker uses the initial height.
  }
}

/// A pick ``ModelPickerProps.onSetUpPick`` gets: the model and its harness, whether the harness is
/// installed here, and the login acpmux named for it when it found it signed out.
export type SetupRequest = SetupPick & { notInstalled: boolean; login?: string };
