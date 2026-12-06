// l10n-allow-file: gallery fixtures (sample machine, folder and chat names), not shipped UI.
//
// Session Info's cloud controls and the sidebar mark (RFD 0078). Leo, 2026-11-23: "especially in
// the session info. remote control LITERALLY DOES NOTHING ... we can replace that area with our
// cloud... paradigms", and "a slight mark or something sweet and unobtrusive but informative in the
// sidebar". The Environment list is the real one, with the cloud rows where Remote Control was.
// The sidebar's rows are native (CmuxNextSidebar), so the mark here is a sketch of them for
// choosing a look; the Swift row follows the pick.
import { useLayoutEffect, useState } from "react";
import { setChatDisplay } from "../chatDisplay";
import { setHeaderState } from "../header/headerState";
import { componentEntry } from "../../../gallery/format";
import { EnvironmentSection } from "../session-info/EnvironmentSection";
import { SessionInfoPanel } from "../session-info/SessionInfo";
import { CloudToggle } from "./CloudToggle";
import { clicked, type HybridLook, type HybridView } from "./hybridModel";
import type { MachinePlaceLook } from "./machinePlace";
import type { MachineChooserLook } from "../machine/MachineChip";
import type { SessionInfoCloudLook } from "./SessionInfoCloud";
import { MOVES } from "../place/fixtures";
import type { PlaceReserve } from "../place/placeModel";

type Props =
  | {
      stage: "info";
      look: SessionInfoCloudLook;
      state: "off" | "on" | "waiting";
      toggleLook?: HybridLook;
      /// AutoCloud on: the machine row picks the place, in this look.
      machinePlace?: MachinePlaceLook;
      pin?: HybridView["pin"];
      /// `labs.autoCloud` (default off in the app); the variants draw it on unless they say false.
      lab?: boolean;
      /// No Keep Running row (no plan's slots): the machine row's choices alone.
      noKeep?: boolean;
      /// The plan's gate closed (Rust `priority::control`'s `blocked`).
      blocked?: "no-plan" | "signed-out";
      /// The chat's move, as the composer's chip reads it.
      move?: keyof typeof MOVES;
      /// A Cloud chat whose machine's name is a raw id: the row shows "Cloud", the id only in the tooltip.
      cloudRaw?: boolean;
      /// AutoCloud's reserve row, as Rust's `reserve_row::row` reads it.
      reserve?: keyof typeof RESERVES;
      /// The machine row menu's chooser look.
      chooser?: MachineChooserLook;
    }
  | { stage: "sidebar"; mark: "cloud" | "dot" | "word"; look: HybridLook };

// Rust's `reserve_row::row` for: half kept and the agents well under; a quarter kept and over (CPU at 38%);
// the rule holding this chat out on RAM; and a daemon too old to publish its reading.
const STOPS = [0, 25, 50, 75];
const RESERVES = {
  calm: { keep: 50, stops: STOPS, index: 2, limit: 50, used: 18, over: false },
  over: { keep: 75, stops: STOPS, index: 3, limit: 25, used: 38, over: true },
  out: { keep: 50, stops: STOPS, index: 2, limit: 50, used: 61, over: true, out: "memory" },
  unmeasured: { keep: 50, stops: STOPS, index: 2, limit: 50, over: false },
} satisfies Record<string, PlaceReserve>;

const VIEWS: Record<"off" | "on" | "waiting", HybridView> = {
  off: { lit: false, pin: "auto", at: "local", used: 1, total: 3 },
  on: { lit: true, pin: "auto", at: "local", used: 2, total: 3 },
  waiting: { lit: false, waiting: true, pin: "auto", at: "local", used: 3, total: 3 },
};

function Info({
  look,
  state,
  toggleLook,
  machinePlace,
  pin,
  noKeep,
  blocked,
  move,
  cloudRaw,
  reserve,
  chooser,
  lab = true,
}: Extract<Props, { stage: "info" }>) {
  // The flag is set before the rows draw: the gallery has no settings stream to carry it.
  setChatDisplay({ "labs.autoCloud": lab });
  const [view, setView] = useState<HybridView>(pin ? { ...VIEWS[state], pin } : VIEWS[state]);
  const [kept, setKept] = useState<PlaceReserve | undefined>(reserve ? RESERVES[reserve] : undefined);
  // The app's chat state carries the move (`pane.tabState`'s `place`): the machine row's end word and menu read it.
  useLayoutEffect(() => {
    setHeaderState({
      place: move ? { mode: "local", at: "local", move: { ...MOVES[move], session: "hybrid-gallery" } } : undefined,
      // The move the app offers this chat now (`pane.tabState`'s `moves`), as it does in the app.
      moves: [cloudRaw ? "cloudBringBack" : "cloudMove"],
    });
  }, [move, cloudRaw]);
  return (
    <div className="acpmux-shell" style={{ height: "100%" }}>
      <SessionInfoPanel width={300} placement="overlay">
        <EnvironmentSection
          summary={{
            sessionId: "hybrid-gallery",
            ...(cloudRaw
              ? { hostKind: "cloud" as const, host: "chat-9e1847ba4db343bc", cwd: "/root/atlas" }
              : { hostKind: "local" as const, cwd: "/Users/demo/Projects/atlas" }),
            branch: "feat/live-view",
          }}
          machineName="Studio Mac"
          repository="demo/atlas"
          edits={{ additions: 42, deletions: 7 }}
          onOpenChanges={() => undefined}
          cloud={{
            view,
            ...(noKeep ? {} : { setLit: () => setView(clicked) }),
            setPin: (pin) => setView((now) => ({ ...now, pin })),
            ...(machinePlace ? { modes: ["local", "cloud", "auto"] as const } : {}),
            ...(blocked ? { blocked: { why: blocked } } : {}),
            ...(move ? { move: MOVES[move], cancel: () => undefined, retry: () => undefined } : {}),
            ...(kept
              ? {
                  reserve: kept,
                  setReserve: (keep: number) =>
                    setKept(
                      (now) =>
                        now && {
                          ...now,
                          keep,
                          index: STOPS.indexOf(keep),
                          limit: 100 - keep,
                          over: now.used !== undefined && now.used > 100 - keep,
                        },
                    ),
                }
              : {}),
          }}
          remoteControl={{ on: false, set: () => undefined }}
          machinePlaceLook={machinePlace}
          {...(chooser ? { machineChooserLook: chooser } : {})}
          cloudLook={look}
          cloudToggleLook={toggleLook}
        />
      </SessionInfoPanel>
    </div>
  );
}

const ROWS = [
  { title: "Fix the flaky login test", kept: true },
  { title: "Draft the release notes", kept: false },
  { title: "Migrate billing tables", kept: true },
  { title: "Rename the settings keys", kept: false },
];

function Sidebar({ mark, look }: Extract<Props, { stage: "sidebar" }>) {
  const lit: HybridView = { lit: true, pin: "auto", at: "cloud", used: 2, total: 3 };
  return (
    <ul style={{ listStyle: "none", margin: 0, padding: 8, width: 240, display: "grid", gap: 4 }}>
      {ROWS.map((row) => (
        <li
          key={row.title}
          style={{ display: "flex", alignItems: "center", gap: 8, height: 28, padding: "0 8px", borderRadius: 6 }}
        >
          <span
            style={{
              flex: "1 1 auto",
              minWidth: 0,
              overflow: "hidden",
              textOverflow: "ellipsis",
              whiteSpace: "nowrap",
            }}
          >
            {row.title}
          </span>
          {row.kept && mark === "cloud" && (
            <span className="acpmux-hybrid-mark">
              <CloudToggle view={lit} look={look} form="icon" onChange={() => undefined} />
            </span>
          )}
          {row.kept && mark === "dot" && <span className="acpmux-hybrid-dot" data-look={look} aria-hidden="true" />}
          {row.kept && mark === "word" && <span className="acpmux-hybrid-word">Kept running</span>}
        </li>
      ))}
    </ul>
  );
}

function Stage(props: Props) {
  return props.stage === "info" ? <Info {...props} /> : <Sidebar {...props} />;
}

export default componentEntry<Props>({
  id: "agent-pane.hybrid-session-info-cloud",
  title: "Hybrid chats: Session Info and the sidebar mark",
  area: "Agent pane",
  pane: true,
  height: 300,
  widths: { narrow: 320, normal: 420 },
  covers: ["agent-session/acpmux/hybrid/SessionInfoCloud.tsx", "agent-session/acpmux/hybrid/AutoCloudReserveRow.tsx"],
  load: async () => Stage,
  variants: {
    // Leo, 2026-12-01: "cuz this area could also have the move to cloud/local we just have to make sure we have the state".
    "machine-moving": {
      note: "A move to Cloud under way: the row's end word says it (the chip's state), Cancel is in the row's menu, and no step line or card is drawn.",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "cloud",
        noKeep: true,
        move: "moving",
      },
    },
    "machine-move-failed": {
      note: "A failed move: the row's end word says Failed, Retry and the plain failure are in the row's menu; no line under the row.",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "cloud",
        noKeep: true,
        move: "failed",
      },
    },
    "machine-no-plan": {
      note: "No plan: the choices show, Cloud and AutoCloud greyed in the menu, one line under the row with Subscribe. Remote Control stays.",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "local",
        noKeep: true,
        blocked: "no-plan",
      },
    },
    // Leo, 2026-11-29: "the toggle for moving chats from local to autocloud/forced cloud should be near
    // the top in session info. we can either add some stuff to the local top bit and say you can toggle
    // between autocloud and cloud as well there". AutoCloud on: the machine row is the place control.
    "machine-menu": {
      note: "Chosen: the machine row keeps its name; its end word is the place (Local, AutoCloud, Cloud) and opens the composer machine chip's menu (moves, devices by name), the three places with a hint under each at its foot. One row, reads as before at a glance.",
      props: { stage: "info", look: "where", state: "off", machinePlace: "menu", pin: "local" },
    },
    // Leo, 2026-12-01: "the device name section can be like either context menu where it's like the bottom center
    // composer thing". The row opens the composer machine chip's own menu, and never shows a raw machine id.
    "machine-cloud-raw-id": {
      note: "A Cloud chat whose machine name is a raw id: the row reads Cloud (or the machine's name or size when known); the id is in the tooltip only. Opens the composer's machine menu with Bring back.",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "cloud",
        noKeep: true,
        cloudRaw: true,
      },
    },
    // Leo, 2026-12-04: "just get rid of the pickers in the composer and put the good refined one in session info".
    // One choice list: picking Cloud is the move, no separate Move to Cloud, no name head repeating the row.
    "machine-chooser-list": {
      note: "Chosen: the row names the machine and where the chat runs; its menu is one list, Local and Cloud with a one-line hint each and a check on the current one. Picking Cloud is the move.",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "local",
        noKeep: true,
        chooser: "list",
      },
    },
    "machine-chooser-this-mac": {
      note: "Alternative: the same list, Local named This Mac. Reads as a place, but the row already names this Mac.",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "local",
        noKeep: true,
        chooser: "thisMac",
      },
    },
    "machine-chooser-compact": {
      note: "Alternative: names only, no hints. Tightest, but loses what Cloud buys (keeps running when this Mac sleeps).",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "local",
        noKeep: true,
        chooser: "compact",
      },
    },
    "machine-chooser-on-cloud": {
      note: "The chosen list on a Cloud chat: the machine card (size, Awake) heads it, Cloud is checked, Local brings it back.",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "cloud",
        noKeep: true,
        cloudRaw: true,
        chooser: "list",
      },
    },
    // Leo, 2026-12-01: "the remote control row i was thinking about it being the autocloud slider for how many
    // resources it'd be until auto moving to cloud and back and whatnot". Remote Control stays under it.
    "autocloud-reserve": {
      note: "Chosen: AutoCloud's row in Remote Control's old slot. The slider picks how much of this Mac AutoCloud keeps free (0, 25, 50, 75%); the line under it is the agents' use against what that leaves. Above it, chats move to Cloud; under it, back.",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "auto",
        noKeep: true,
        reserve: "calm",
      },
    },
    "autocloud-reserve-over": {
      note: "Three quarters kept, the agents at 38% of a 25% limit: the line turns warning and says AutoCloud moves chats to Cloud.",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "auto",
        noKeep: true,
        reserve: "over",
      },
    },
    "autocloud-reserve-out": {
      note: "The rule holds this chat on Cloud (its agents over on memory): the line says it stays there until this computer frees up.",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "auto",
        noKeep: true,
        reserve: "out",
      },
    },
    "autocloud-reserve-off": {
      note: "The chat on Local: the slider is readable but set aside, one line says to pick AutoCloud from the machine row.",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "local",
        noKeep: true,
        reserve: "calm",
      },
    },
    "autocloud-flag-off": {
      note: "labs.autoCloud off (the default): Session Info is as on base. Remote Control stays in its place; no AutoCloud row or choice.",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "local",
        noKeep: true,
        reserve: "calm",
        lab: false,
      },
    },
    "autocloud-flag-on": {
      note: "labs.autoCloud on: the AutoCloud slider sits in Remote Control's old slot and Remote Control stays one row below it.",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "auto",
        noKeep: true,
        reserve: "calm",
        lab: true,
      },
    },
    "autocloud-reserve-unmeasured": {
      note: "A daemon too old to publish its reading: the slider still sets the share, the line says it is not measured yet.",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "auto",
        noKeep: true,
        reserve: "unmeasured",
      },
    },
    "machine-menu-auto": {
      note: "The chosen look with AutoCloud picked.",
      props: { stage: "info", look: "where", state: "off", machinePlace: "menu", pin: "auto" },
    },
    "machine-segmented": {
      note: "Alternative: the three side by side at the row's end. Every choice visible, one click; tight beside a long machine name at 320 px.",
      props: { stage: "info", look: "where", state: "off", machinePlace: "segmented", pin: "auto" },
    },
    "machine-stacked": {
      note: "Alternative: the row as before, the three as a full-width segmented line under it. Roomy, costs a row.",
      props: { stage: "info", look: "where", state: "off", machinePlace: "stacked", pin: "cloud" },
    },
    "info-where": {
      note: "Chosen: Keep Running as a switch where Remote Control was, with the plan's slots, and Runs On under it for the two pins (Only in Cloud, Only on This Mac).",
      props: { stage: "info", look: "where", state: "off" },
    },
    "info-where-on": { note: "The chosen look, on.", props: { stage: "info", look: "where", state: "on" } },
    "info-where-waiting": {
      note: "The chosen look with every slot taken: the switch is on, the tooltip says it waits.",
      props: { stage: "info", look: "where", state: "waiting" },
    },
    "info-switch": {
      note: "Alternative: the switch alone. One row, as Remote Control was; the pins live only in the chat menu.",
      props: { stage: "info", look: "switch", state: "on" },
    },
    "info-button": {
      note: "Alternative: the composer's own cloud button as the row's control, so both places show the same object.",
      props: { stage: "info", look: "button", state: "on", toggleLook: "rainbow" },
    },
    "info-button-sky": {
      note: "The button alternative in the Sky look.",
      props: { stage: "info", look: "button", state: "on", toggleLook: "sky" },
    },
    "sidebar-cloud": {
      note: "Chosen: the lit cloud at the end of kept-running rows only. Rows that are off draw nothing, so it never says where a chat runs (design/sidebar.md: no machine glyph).",
      props: { stage: "sidebar", mark: "cloud", look: "rainbow" },
    },
    "sidebar-cloud-sky": {
      note: "The cloud mark in the Sky look.",
      props: { stage: "sidebar", mark: "cloud", look: "sky" },
    },
    "sidebar-dot": {
      note: "Alternative: a 6 px rainbow dot. Quieter, but it reads as unread or status, which the row already has.",
      props: { stage: "sidebar", mark: "dot", look: "rainbow" },
    },
    "sidebar-word": {
      note: "Alternative: the words. Clear to a new person, heavy on every row at 240 px.",
      props: { stage: "sidebar", mark: "word", look: "rainbow" },
    },
  },
});
