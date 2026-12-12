// l10n-allow-file: gallery captions, not shipped copy.
//
// The Where menu opened, as a still capture shows it: the main list (This Mac, AutoCloud, Cloud, Other
// devices), Other devices opening to its side with Agent machines last, the agent machines' list to the side of
// that, and a busy machine whose High load warning is a status on its own row. Leo, 2026-11-27: "just bring it back
// to this mac / autocloud / cloud / remote or whatever it was before". `live`: a long list of machines whose
// statuses, load warnings and Cloud stages change every 600 ms while the lists hold still (Leo, 2026-12-10: "it
// shuoldn't stretch the base menu after opening ... there's a few weird layout shifts taht jitter it"). The board
// opens the shipped picker itself on mount (the capture takes no clicks).
import { type ComponentProps, useEffect, useRef, useState } from "react";
import { componentEntry } from "../../gallery/format";
import { AutoIcon } from "./AutoWhere";
import { setCloudPlanForTest } from "./cloudMachines";
import { EnvironmentPicker } from "./EnvironmentPicker";
import { LocationFace } from "./ComposerContext";
import type { RunMode } from "./sandboxRun";

type Open = "main" | "devices" | "agents";
type Props = { open: Open; busy?: boolean; cloudLocked?: boolean; cloudSignedOut?: boolean; live?: boolean };

/// A long list of machines like Leo's menu showed (2026-12-10), at update `tick`: load warnings come and go, gpu-box
/// redials, a Cloud machine pauses and opens, and a new Mac joins and leaves, as the host's rereads bring them.
const liveEnvironments = (tick: number) => {
  const phase = tick % 2 === 1;
  return [
    { id: "local", label: "This Mac", kind: "local" as const, connected: true },
    { id: "mac-studio", label: "mac-studio", kind: "ssh" as const, connected: true },
    {
      id: "build-1",
      label: "build-1",
      kind: "ssh" as const,
      connected: true,
      ...(phase ? {} : { loadWarning: "High load: 24/8 cores busy" }),
    },
    { id: "build-2", label: "build-2", kind: "ssh" as const, connected: true },
    {
      id: "mini-0",
      label: "mini-0",
      kind: "ssh" as const,
      connected: true,
      ...(phase ? { loadWarning: "High load: 6/4 cores busy" } : {}),
    },
    { id: "mini-1", label: "mini-1", kind: "ssh" as const, connected: true },
    {
      id: "gpu-box",
      label: "gpu-box",
      kind: "ssh" as const,
      ...(phase ? { state: "connecting" } : { connected: true, state: "connected" }),
    },
    { id: "mac-mini", label: "mac-mini", kind: "ssh" as const, connected: true },
    { id: "studio", label: "studio", kind: "ssh" as const, connected: true },
    ...(tick % 4 >= 2 ? [{ id: "new-mac", label: "new-mac", kind: "ssh" as const, connected: true }] : []),
    {
      id: "cloud-machine:m-1",
      label: "machine-1",
      kind: "cloud" as const,
      connected: false,
      cloudMachine: { id: "m-1", name: "machine-1", stage: phase ? "paused" : "ready" },
    },
    {
      id: "cloud-machine:m-2",
      label: "machine-2",
      kind: "cloud" as const,
      connected: false,
      cloudMachine: { id: "m-2", name: "machine-2", stage: "ready" },
    },
    { id: "lane-1", label: "lane-1", kind: "ssh" as const, connected: true, group: "agent" as const },
    { id: "lane-2", label: "lane-2", kind: "ssh" as const, connected: !phase, group: "agent" as const },
  ];
};

/// How often the live board's machines change.
const LIVE_TICK_MS = 600;

const environments = (busy: boolean) => [
  { id: "local", label: "This Mac", kind: "local" as const, connected: true },
  {
    id: "studio",
    label: "studio",
    kind: "ssh" as const,
    connected: true,
    ...(busy ? { loadWarning: "High load: 4/4 cores busy" } : {}),
  },
  { id: "gpu-box", label: "gpu-box", kind: "ssh" as const, connected: true },
  { id: "lane-1", label: "lane-1", kind: "ssh" as const, connected: true, group: "agent" as const },
  { id: "lane-2", label: "lane-2", kind: "ssh" as const, connected: true, group: "agent" as const },
];

const click = (selector: string) =>
  document.querySelector<HTMLElement>(selector)?.closest<HTMLElement>('[role="option"], button')?.click();

function Board({ open, busy = false, cloudLocked = false, cloudSignedOut = false, live = false }: Props) {
  const [mode, setMode] = useState<RunMode>("persistent");
  const [tick, setTick] = useState(0);
  useEffect(() => {
    if (!live) return;
    // gallery-capture: the live board's machines change on a timer so a frame sequence shows the lists holding still.
    const timer = window.setInterval(() => setTick((value) => value + 1), LIVE_TICK_MS);
    return () => window.clearInterval(timer);
  }, [live]);
  const simple = cloudLocked || cloudSignedOut;
  const [auto, setAuto] = useState(!simple);
  const root = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (!cloudLocked) return;
    setCloudPlanForTest({ state: "none", id: null, maxSize: null });
    return () => setCloudPlanForTest();
  }, [cloudLocked]);
  useEffect(() => {
    const steps = [
      () => root.current?.querySelector<HTMLButtonElement>(".acpmux-location-button")?.click(),
      ...(open === "main" ? [] : [() => click('.acpmux-env-popover [data-action="otherDevices"]')]),
      ...(open === "agents" ? [() => click('.acpmux-env-popover [data-action="agentMachines"]')] : []),
    ];
    // gallery-capture: the steps click the menu open (60 ms apart) right after mount, ahead of the stage's quiet-DOM ready mark; the still is of the open menu.
    const timers = steps.map((step, index) => window.setTimeout(step, 60 + index * 120));
    return () => timers.forEach((timer) => window.clearTimeout(timer));
  }, [open]);
  const name = auto ? "AutoCloud" : "This Mac";
  return (
    <div ref={root} className="nt-composer where-menu-board" style={{ paddingTop: 360 }}>
      <EnvironmentPicker
        label="Environment"
        menu={`WhereMenu-${open}-${String(busy)}-${String(cloudLocked)}-${String(cloudSignedOut)}-${String(live)}`}
        value={name}
        face={<LocationFace icon={<AutoIcon look="split" />} value={name} chevron />}
        rows="where"
        environments={
          (live ? liveEnvironments(tick) : environments(busy)) as ComponentProps<
            typeof EnvironmentPicker
          >["environments"]
        }
        current="local"
        onPick={() => setMode("persistent")}
        digits={simple}
        setupMenu={false}
        otherDevices
        cloudDevices={live}
        cloudSignedIn={!cloudSignedOut}
        runMode={{
          mode,
          onMode: setMode,
          sandbox: false,
          ...(simple ? {} : { auto: { picked: auto, onPick: setAuto, look: "split", cloud: true } }),
        }}
      />
    </div>
  );
}

export default componentEntry<Props>({
  id: "agent-pane.where-menu",
  title: "Where menu: This Mac, AutoCloud, Cloud, Other devices",
  area: "Agent pane",
  pane: true,
  covers: ["agent-session/acpmux/EnvironmentPicker.tsx#EnvironmentPicker"],
  styles: () =>
    Promise.all([
      import("../../ui/ghost.css"),
      import("./styles.css"),
      import("./composerLocation.css"),
      import("./autoWhere.css"),
    ]),
  load: async () => Board,
  widths: { normal: 560, wide: 720 },
  height: 480,
  variants: {
    main: {
      note: "The main list: This Mac, AutoCloud (its chevron opens Auto, Cloud only, Machine…), Cloud, Other devices. No Hybrid start or Sandboxed rows.",
      props: { open: "main" },
    },
    devices: {
      note: "Other devices opens to the side of the main list, which keeps its size and place: the person's own machines, then Agent machines and Add machine.",
      props: { open: "devices" },
    },
    agents: {
      note: "Agent machines opens its searchable list to the side of Other devices; both lists before it stay open.",
      props: { open: "agents" },
    },
    live: {
      note: "A long list of machines, their load warnings, links and Cloud stages changing every 600 ms: no list resizes or moves, and no row moves on a status change.",
      props: { open: "devices", live: true },
    },
    "high-load": {
      note: "A busy machine: High load is a status on studio's row, and the name keeps its width.",
      props: { open: "devices", busy: true },
    },
    "cloud-locked": {
      note: "No Cloud plan: Cloud stays on one line with a compact lock Upgrade pill matching locked machine sizes.",
      props: { open: "main", cloudLocked: true },
    },
    "cloud-signed-out": {
      note: "Signed out: Cloud stays on one line with a compact lock Sign in pill; picking it signs in first.",
      props: { open: "main", cloudSignedOut: true },
    },
  },
});
