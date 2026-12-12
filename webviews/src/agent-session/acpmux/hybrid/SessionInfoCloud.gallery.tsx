// l10n-allow-file: gallery fixtures (sample machine, folder and chat names), not shipped UI.
//
// Session Info's cloud controls and the sidebar mark (RFD 0078). Leo, 2026-11-23: "especially in
// the session info. remote control LITERALLY DOES NOTHING ... we can replace that area with our
// cloud... paradigms", and "a slight mark or something sweet and unobtrusive but informative in the
// sidebar". The Environment list is the real one, with the cloud rows where Remote Control was.
// The sidebar's rows are native (CmuxNextSidebar), so the mark here is a sketch of them for
// choosing a look; the Swift row follows the pick.
import { useLayoutEffect, useState } from "react";
import { setCloudMachinesForTest, setCloudMachinesForTestAccount } from "../cloudMachines";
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

type Props =
  | {
      stage: "info";
      look: SessionInfoCloudLook;
      state: "off" | "on" | "waiting";
      toggleLook?: HybridLook;
      /// AutoCloud on: the machine row picks the place, in this look.
      machinePlace?: MachinePlaceLook;
      pin?: HybridView["pin"];
      /// No Keep Running row (no plan's slots): the machine row's choices alone.
      noKeep?: boolean;
      /// The plan's gate closed (Rust `priority::control`'s `blocked`).
      blocked?: "no-plan" | "signed-out";
      /// The chat's move, as the composer's chip reads it.
      move?: keyof typeof MOVES;
      /// A Cloud chat whose machine's name is a raw id: the row shows "Cloud", the id only in the tooltip.
      cloudRaw?: boolean;
      /// A Cloud v2 chat with a listed machine record (name, specs, Awake) for the deduplicated card.
      cloudV2?: boolean;
      /// The machine row menu's chooser look.
      chooser?: MachineChooserLook;
      /// The shipped row: no move offered (environmentSectionModel.ts `SESSION_INFO_MACHINE_MOVES`).
      fixed?: boolean;
    }
  | { stage: "sidebar"; mark: "cloud" | "dot" | "word"; look: HybridLook };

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
  cloudV2,
  fixed,
  chooser,
}: Extract<Props, { stage: "info" }>) {
  const [view, setView] = useState<HybridView>(pin ? { ...VIEWS[state], pin } : VIEWS[state]);
  // The app's chat state carries the move (`pane.tabState`'s `place`): the machine row's end word and menu read it.
  useLayoutEffect(() => {
    setHeaderState({
      place: move ? { mode: "local", at: "local", move: { ...MOVES[move], session: "hybrid-gallery" } } : undefined,
      // The move the app offers this chat now (`pane.tabState`'s `moves`), as it does in the app.
      moves: [cloudRaw || cloudV2 ? "cloudBringBack" : "cloudMove"],
    });
    if (cloudV2) {
      setCloudMachinesForTestAccount(true);
      setCloudMachinesForTest([
        {
          id: "m_31",
          name: "machine-31",
          stage: "ready",
          size: { cpu: 2, memoryMb: 4096, diskMb: 20480 },
        },
      ]);
    } else {
      setCloudMachinesForTest([]);
    }
    return () => setCloudMachinesForTest([]);
  }, [move, cloudRaw, cloudV2]);
  return (
    <div className="acpmux-shell" style={{ height: "100%" }}>
      <SessionInfoPanel width={300} placement="overlay">
        <EnvironmentSection
          machineMoves={!fixed}
          summary={{
            sessionId: "hybrid-gallery",
            ...(cloudV2
              ? {
                  harness: "cloud-v2",
                  hostKind: "cloud" as const,
                  host: "Cloud",
                  cwd: "/root/atlas",
                  cloudV2: {
                    machineId: "m_31",
                    status: "ready" as const,
                    size: { id: "sm", vcpu: 2, memGiB: 4, diskGiB: 20 },
                  },
                }
              : cloudRaw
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
  covers: ["agent-session/acpmux/hybrid/SessionInfoCloud.tsx"],
  load: async () => Stage,
  variants: {
    // https://github.com/manaflow-ai/cmux/issues/76198: moving a chat between this Mac and Cloud is off for now.
    "machine-fixed-local": {
      note: "Shipped: the row names this Mac and says This Mac at its end. No dropdown, no Runs On; Remote Control keeps its row.",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "local",
        noKeep: true,
        fixed: true,
      },
    },
    "machine-fixed-cloud": {
      note: "Shipped on a Cloud chat: the machine's name once on the row with Cloud at its end, specs and Awake directly under it without repeating the name.",
      props: {
        stage: "info",
        look: "where",
        state: "off",
        machinePlace: "menu",
        pin: "cloud",
        noKeep: true,
        cloudV2: true,
        fixed: true,
      },
    },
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
