// l10n-allow-file: gallery fixtures, synthetic host events only.
import { useEffect, useRef, useState } from "react";
import { componentEntry } from "../../../gallery/format";
import { setHeaderState } from "../header/headerState";
import { setNativeHost } from "../native";
import { MOVES } from "../place/fixtures";
import { EnvironmentSection } from "./EnvironmentSection";
import { SessionInfoPanel } from "./SessionInfo";
import { SourcesSection } from "./SourcesSection";
import { NativeSessionInfo } from "./native/NativeSessionInfo";
import { runNativeSessionInfoAction } from "./native/host";
import type { NativeSessionInfo as Model } from "./native/model";

const control = {
  background: "color-mix(in srgb, var(--agent-text) 14%, var(--agent-page-bg))",
  color: "var(--agent-text)",
};
const local = { sessionId: "atlas", hostKind: "local" as const, cwd: "/project" };
const sources = [{ kind: "file" as const, label: "notes.md" }];
const target = { id: "peer:studio", kind: "ssh", label: "Studio" };

// Show the actual rows sent to pane.sessionInfo and dispatch their registered actions.
// This is a model readout, not an imitation of the macOS panel.
function Readout({ model }: { model?: Model }) {
  const machine = model?.sections
    .find((section) => section.id === "environment")
    ?.rows.find((row) => row.id === "machine");
  const move = machine?.menu?.[0];
  const file = model?.sections.find((section) => section.id === "sources")?.rows[0];
  return (
    <section>
      <h3>Native Session Info model</h3>
      {move && (
        <button
          style={control}
          data-move
          data-working={Boolean(machine?.working)}
          disabled={move.disabled}
          onClick={() => runNativeSessionInfoAction(move.action)}
        >
          {move.label}
        </button>
      )}
      <p>{machine?.working ? "Working" : machine?.trailing}</p>
      {file && (
        <button
          style={control}
          data-file
          disabled={!file.action}
          data-tone={file.tone}
          onClick={() => runNativeSessionInfoAction(file.action)}
        >
          {file.title}
        </button>
      )}
      <p>{file?.subtitle}</p>
    </section>
  );
}

function Continuity({ native }: { native: boolean }) {
  const [ready, setReady] = useState(false);
  const [model, setModel] = useState<Model>();
  const [moves, setMoves] = useState(0);
  const earlyMove = useRef<() => void>(undefined);
  const [cancelled, setCancelled] = useState(false);
  const [finished, setFinished] = useState(false);
  const [opens, setOpens] = useState(0);
  const earlyOpen = useRef<(error: Error) => void>(undefined);
  const [away, setAway] = useState(false);
  const [refused, setRefused] = useState(false);
  useEffect(() => {
    setNativeHost(async (method, params) => {
      if (method === "pane.sessionInfo" && params.info) setModel(params.info as Model);
      if (method === "pane.moveToMachine" && params.session === local.sessionId && params.machine === target.id) {
        setMoves((count) => count + 1);
        // Leave the retry pending so its busy state can be inspected after the first reply.
        await new Promise<void>((resolve) => {
          earlyMove.current ??= resolve;
        });
        return { ran: true, completed: true };
      }
      return {};
    });
    setHeaderState({ moveTargets: [target], place: undefined });
    setReady(true);
    return () => {
      setNativeHost(undefined);
      setHeaderState({ moveTargets: [], place: undefined });
    };
  }, []);
  if (!ready) return null;
  const summary = away ? { ...local, peer: "studio" } : local;
  const openFile = away
    ? undefined
    : (path: string) => {
        if (path !== "/project/notes.md") throw new Error("Unexpected source path");
        setOpens((count) => count + 1);
        if (earlyOpen.current) return Promise.resolve();
        return new Promise<void>((_, reject) => {
          earlyOpen.current = reject;
        });
      };
  const report = (state: "moving" | "cancelled") => {
    setHeaderState({
      place: {
        mode: "local",
        at: "local",
        move: {
          ...MOVES.moving,
          session: local.sessionId,
          to: target.label,
          state,
          canCancel: state === "moving",
        },
      },
    });
    setCancelled(state === "cancelled");
  };
  return (
    <div className="acpmux-shell" style={{ display: "flex", gap: 24, padding: 20, height: "100%" }}>
      <section style={{ display: "grid", alignContent: "start", gap: 12, width: 230 }}>
        <h3>Fixture host</h3>
        <output data-moves={moves}>Move requests · {moves}</output>
        <button style={control} data-progress disabled={!moves || cancelled} onClick={() => report("moving")}>
          Report progress
        </button>
        <button style={control} data-cancel disabled={!moves || cancelled} onClick={() => report("cancelled")}>
          Report cancellation
        </button>
        <button
          style={control}
          data-finish
          disabled={moves !== 2 || finished}
          onClick={() => {
            earlyMove.current?.();
            setFinished(true);
          }}
        >
          {finished ? "First reply delivered" : "Deliver first reply"}
        </button>
        <output data-opens={opens}>File opens · {opens}</output>
        <button style={control} data-location disabled={!opens} onClick={() => setAway(!away)}>
          {away ? "Return to Mac" : "Observe remote"}
        </button>
        <button
          style={control}
          data-refuse
          disabled={!opens || refused}
          onClick={() => {
            earlyOpen.current?.(new Error("Old refusal"));
            setRefused(true);
          }}
        >
          {refused ? "Old refusal delivered" : "Refuse first open"}
        </button>
      </section>
      {native ? (
        <>
          <NativeSessionInfo
            shown
            width={320}
            top={0}
            side={0}
            label="Session Info"
            summary={summary}
            machineName="Studio Mac"
            peerKinds={{ studio: "ssh" }}
            made={{ outputs: [], pullRequests: [], scheduled: [], sources }}
            links={[]}
            artifacts={0}
            documents={[]}
            rows={[]}
            agents={[]}
            waiting={new Set()}
            statuses={{}}
            processes={[]}
            listed
            transcriptTasks={[]}
            sessions={[]}
            workflows={[]}
            onOpenSourceFile={openFile}
          />
          <Readout model={model} />
        </>
      ) : (
        <SessionInfoPanel width={320} placement="overlay">
          <EnvironmentSection summary={summary} machineName="Studio Mac" peerKinds={{ studio: "ssh" }} />
          <SourcesSection
            sources={sources}
            expanded
            onExpandedChange={() => undefined}
            cwd={local.cwd}
            onOpenFile={openFile}
          />
        </SessionInfoPanel>
      )}
    </div>
  );
}

export default componentEntry({
  id: "agent-pane.session-info-continuity",
  title: "Session Info across a move",
  area: "Agent pane",
  pane: true,
  height: 520,
  widths: { normal: 760 },
  covers: [
    "agent-session/acpmux/session-info/EnvironmentSection.tsx",
    "agent-session/acpmux/session-info/SourcesSection.tsx",
    "agent-session/acpmux/session-info/native/NativeSessionInfo.tsx",
  ],
  load: async () => Continuity,
  variants: {
    web: {
      note: "Open a source across a return or retry a cancelled move before its reply arrives.",
      props: { native: false },
    },
    "native-model": {
      note: "Inspect the actions published to the native host for the same sequence.",
      props: { native: true },
    },
  },
});
