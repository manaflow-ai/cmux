// Screens and panels the pane draws only after the person opens them: History, the context
// and harness pages, the inspector, a sandboxed run, and the background tasks panel. Each loads
// from its own chunk on first render, so the pane's first graph (pane.js and the chunks it
// preloads) does not parse them. The wrappers take the screens' own props; a screen that has not
// loaded yet draws nothing for the few milliseconds the local file takes. The stylesheets are
// part of pane.css whichever way the code loads.
//
// History, Context and Harnesses take the pane body's slot above the composer (`flex: 1`). While
// their chunk loads, the slot is held by an empty box of the screen's own class, so the composer
// sits where the loaded screen leaves it: with no box there it drew at the top of the pane and
// dropped 406 px when the screen arrived (gallery health agent-pane.history#chats, shift 0.53).
import { lazy, Suspense, useEffect, useState, type ComponentProps } from "react";
import {
  loadArtifactPanel,
  loadedArtifactPanel,
  loadCloudOptionsMenu,
  loadedCloudOptionsMenu,
  loadComputerUsePreviewCard,
  loadedComputerUsePreviewCard,
  loadNewTabAppSlot,
  loadedNewTabAppSlot,
  loadPastChat,
  loadedPastChat,
  loadWorkflowSideTab,
  loadedWorkflowSideTab,
} from "./lazyAgentPaneChunks";

import type { AddAccountPanel as AddAccountPanelScreen } from "./AddAccountDialog";
import type { BackgroundTasksPanel as BackgroundTasksPanelScreen } from "./backgroundTasks/BackgroundTasksPanel";
import type { CloudStartView as CloudStartViewScreen } from "./CloudStartView";
import type { ShareDialogHost as ShareDialogHostScreen } from "./share/ShareControl";
import type { SubagentTray as SubagentTrayScreen } from "./subagents/SubagentTray";
import type { ContextScreen as ContextScreenScreen } from "./context/ContextScreen";
import type { HarnessesScreen as HarnessesScreenScreen } from "./harnesses/HarnessesScreen";
import type { Inspector as InspectorScreen } from "./Inspector";
import type { HistoryScreen as HistoryScreenScreen } from "./newtab/HistoryScreen";
import type { SandboxRunView as SandboxRunViewScreen } from "./SandboxRunView";
import type { WorkflowSideTab as WorkflowSideTabScreen } from "./summary/WorkflowSideTab";
import type { ArtifactPanel as ArtifactPanelScreen } from "./conversation/ArtifactPanel";
import type { NewTabAppSlot as NewTabAppSlotScreen } from "./newtab/NewTabAppSlot";
import type { ComputerUsePreviewCard as ComputerUsePreviewCardScreen } from "./computerUse/ComputerUsePreviewCard";
import type { PastChat as PastChatScreen } from "./PastChat";
import type { CloudOptionsMenu as CloudOptionsMenuScreen } from "./cloudOptions/CloudOptionsMenu";

/// The slot a body screen fills, held empty until its chunk arrives.
function BodySlot({ className }: { className: string }) {
  return <div className={className} aria-hidden="true" />;
}

const BackgroundTasksPanelLoaded = lazy(() =>
  import("./backgroundTasks/BackgroundTasksPanel").then((module) => ({ default: module.BackgroundTasksPanel })),
);
const ContextScreenLoaded = lazy(() =>
  import("./context/ContextScreen").then((module) => ({ default: module.ContextScreen })),
);
const HarnessesScreenLoaded = lazy(() =>
  import("./harnesses/HarnessesScreen").then((module) => ({ default: module.HarnessesScreen })),
);
const InspectorLoaded = lazy(() => import("./Inspector").then((module) => ({ default: module.Inspector })));
const HistoryScreenLoaded = lazy(() =>
  import("./newtab/HistoryScreen").then((module) => ({ default: module.HistoryScreen })),
);
const SandboxRunViewLoaded = lazy(() =>
  import("./SandboxRunView").then((module) => ({ default: module.SandboxRunView })),
);
const CloudStartViewLoaded = lazy(() =>
  import("./CloudStartView").then((module) => ({ default: module.CloudStartView })),
);
const ShareDialogHostLoaded = lazy(() =>
  import("./share/ShareControl").then((module) => ({ default: module.ShareDialogHost })),
);
const SubagentTrayLoaded = lazy(() =>
  import("./subagents/SubagentTray").then((module) => ({ default: module.SubagentTray })),
);
const AddAccountPanelLoaded = lazy(() =>
  import("./AddAccountDialog").then((module) => ({ default: module.AddAccountPanel })),
);

export function BackgroundTasksPanel(props: ComponentProps<typeof BackgroundTasksPanelScreen>) {
  return (
    <Suspense fallback={null}>
      <BackgroundTasksPanelLoaded {...props} />
    </Suspense>
  );
}

export function ContextScreen(props: ComponentProps<typeof ContextScreenScreen>) {
  return (
    <Suspense fallback={<BodySlot className="acpmux-context-screen" />}>
      <ContextScreenLoaded {...props} />
    </Suspense>
  );
}

export function HarnessesScreen(props: ComponentProps<typeof HarnessesScreenScreen>) {
  return (
    <Suspense fallback={<BodySlot className="acpmux-harnesses" />}>
      <HarnessesScreenLoaded {...props} />
    </Suspense>
  );
}

export function Inspector(props: ComponentProps<typeof InspectorScreen>) {
  return (
    <Suspense fallback={null}>
      <InspectorLoaded {...props} />
    </Suspense>
  );
}

export function HistoryScreen(props: ComponentProps<typeof HistoryScreenScreen>) {
  return (
    <Suspense fallback={<BodySlot className="nt-history" />}>
      <HistoryScreenLoaded {...props} />
    </Suspense>
  );
}

export function SandboxRunView(props: ComponentProps<typeof SandboxRunViewScreen>) {
  return (
    <Suspense fallback={null}>
      <SandboxRunViewLoaded {...props} />
    </Suspense>
  );
}

export function CloudStartView(props: ComponentProps<typeof CloudStartViewScreen>) {
  return (
    <Suspense fallback={null}>
      <CloudStartViewLoaded {...props} />
    </Suspense>
  );
}

export function ShareDialogHost(props: ComponentProps<typeof ShareDialogHostScreen>) {
  // Keep the Share dialog chunk unloaded until Share… is opened; once opened, keep it mounted so
  // post-close copy-link toasts still finish displaying.
  const [opened, setOpened] = useState(props.open);
  if (props.open && !opened) setOpened(true);
  if (!opened) return null;
  return (
    <Suspense fallback={null}>
      <ShareDialogHostLoaded {...props} />
    </Suspense>
  );
}

export function SubagentTray(props: ComponentProps<typeof SubagentTrayScreen>) {
  return (
    <Suspense fallback={null}>
      <SubagentTrayLoaded {...props} />
    </Suspense>
  );
}

export function AddAccountPanel(props: ComponentProps<typeof AddAccountPanelScreen>) {
  return (
    <Suspense fallback={null}>
      <AddAccountPanelLoaded {...props} />
    </Suspense>
  );
}

export function WorkflowSideTab(props: ComponentProps<typeof WorkflowSideTabScreen>) {
  const [mod, setMod] = useState(loadedWorkflowSideTab);
  useEffect(() => {
    if (mod) return;
    let live = true;
    void loadWorkflowSideTab().then(
      (loaded) => {
        if (live) setMod(() => loaded);
      },
      () => undefined,
    );
    return () => {
      live = false;
    };
  }, [mod]);
  if (!mod) return null;
  const Loaded = mod.WorkflowSideTab;
  return <Loaded {...props} />;
}

export function ArtifactPanel(props: ComponentProps<typeof ArtifactPanelScreen>) {
  const [mod, setMod] = useState(loadedArtifactPanel);
  useEffect(() => {
    if (mod) return;
    let live = true;
    void loadArtifactPanel().then(
      (loaded) => {
        if (live) setMod(() => loaded);
      },
      () => undefined,
    );
    return () => {
      live = false;
    };
  }, [mod]);
  if (!mod) return null;
  const Loaded = mod.ArtifactPanel;
  return <Loaded {...props} />;
}

export function NewTabAppSlot(props: ComponentProps<typeof NewTabAppSlotScreen>) {
  const [mod, setMod] = useState(loadedNewTabAppSlot);
  useEffect(() => {
    if (mod) return;
    let live = true;
    void loadNewTabAppSlot().then(
      (loaded) => {
        if (live) setMod(() => loaded);
      },
      () => undefined,
    );
    return () => {
      live = false;
    };
  }, [mod]);
  if (!mod) return null;
  const Loaded = mod.NewTabAppSlot;
  return <Loaded {...props} />;
}

export function ComputerUsePreviewCard(props: ComponentProps<typeof ComputerUsePreviewCardScreen>) {
  const [mod, setMod] = useState(loadedComputerUsePreviewCard);
  const wanted = props.preview !== null;
  useEffect(() => {
    if (mod || !wanted) return;
    let live = true;
    void loadComputerUsePreviewCard().then(
      (loaded) => {
        if (live) setMod(() => loaded);
      },
      () => undefined,
    );
    return () => {
      live = false;
    };
  }, [mod, wanted]);
  if (!mod) return null;
  const Loaded = mod.ComputerUsePreviewCard;
  return <Loaded {...props} />;
}

export function PastChat(props: ComponentProps<typeof PastChatScreen>) {
  const [mod, setMod] = useState(loadedPastChat);
  useEffect(() => {
    if (mod) return;
    let live = true;
    void loadPastChat().then(
      (loaded) => {
        if (live) setMod(() => loaded);
      },
      () => undefined,
    );
    return () => {
      live = false;
    };
  }, [mod]);
  if (!mod) return null;
  const Loaded = mod.PastChat;
  return <Loaded {...props} />;
}

export function CloudOptionsMenu(props: ComponentProps<typeof CloudOptionsMenuScreen>) {
  const [mod, setMod] = useState(loadedCloudOptionsMenu);
  useEffect(() => {
    if (mod) return;
    let live = true;
    void loadCloudOptionsMenu().then(
      (loaded) => {
        if (live) setMod(() => loaded);
      },
      () => undefined,
    );
    return () => {
      live = false;
    };
  }, [mod]);
  if (!mod) return null;
  const Loaded = mod.CloudOptionsMenu;
  return <Loaded {...props} />;
}
