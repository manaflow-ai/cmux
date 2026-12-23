import { useContext, useEffect, useEffectEvent, useLayoutEffect, useMemo, useState, useSyncExternalStore } from "react";
import { flushSync } from "react-dom";
import { useExperimentSwitch } from "../../../experiments/switches";
import { useSentAnnotationsVersion } from "../annotations/annotationModel";
import { subscribeChatDisplay } from "../chatDisplay";
import { CapacityWaitContext, waitsFor } from "../capacityWait";
import { PresentationContext } from "../conversation/presentationContextModel";
import { PreviewChipsContext } from "../conversation/previewChipModel";
import { subscribeDisclosure } from "../conversation/disclosureStore";
import { LiveLinePulseContext } from "../conversation/liveLinePulse";
import { useTranscriptReadOnly } from "../conversation/readOnly";
import { VideoViewer } from "../chips/ReplyMedia";
import { LiveReconnectingContext } from "../conversation/reconnectingLine";
import { KeepThoughtsContext } from "../conversation/transcriptDisclosureModel";
import { useTranscriptView } from "../conversation/transcriptView";
import { TurnActionsContext } from "../conversation/turnActions";
import { FOLD_COUNTS_SWITCH } from "../conversation/turns";
import { RenderPages } from "../conversation/renderCall";
import { WaitingOnContext } from "../conversation/waitingOn";
import { workingParts, WorkingCountsContext } from "../conversation/workingForModel";
import { usePaneLanguage, useT } from "../i18n";
import type { AcpmuxRow } from "../model";
import { postNative } from "../native";
import type { NativeRegistry, OpenDiff } from "../rows/rowProps";
import { SubagentClockContext } from "../subagents/subagentGroupModel";
import { PromptMarksSession } from "../threadMinimap/promptMarks";
import { drawnNow, drawnPulse, subscribeDrawnNow } from "../transcript/drawnNow";
import { SessionCwdContext } from "../turnChanges/sessionRows";
import { useAppKeys } from "./appKeys";
import { AppCards } from "./AppCards";
import { AppCharts } from "./AppCharts";
import { AppEdit, AppTimeline, AppReply } from "./AppEdit";
import { AppHover } from "./AppHover";
import { AppNotes } from "./AppNotes";
import { onMetalPress, onMetalInk, onMetalPics, onMetalMath, onMetalMenu } from "./asked";
import { CapturedRow, OwnRow, type Reads } from "./CapturedRow";
import { Cards } from "./cards";
import { Charts, isChartPic, type ChartView } from "./charts";
import { Clips, type Playing } from "./clips";
import { readPageColors, watchPageColors } from "./colors";
import "./colors.css";
import type { Capture, MetalEnv, MetalTurnEnv } from "./drawn";
import { useLooking } from "./find";
import { Stage } from "./face";
import type { Reveal } from "./go";
import { Ink } from "./ink";
import type { OwnMedia } from "./md/reading";
import { readLook, watchLook } from "./look";
import { useRightClick } from "./rightClick";
import { RowSource } from "./RowSource";
import { useOverTranscriptReport } from "./overTranscript";
import { useAppMoves } from "./useAppMoves";
import { useAppReader, type PlaceTranscript } from "./useAppReader";
import { Pictures } from "./pictures";
import { pressCaptured } from "./press";
import { METAL_ROWS_OP, type MetalBatch, type MetalReply, type MetalColors, type MetalLook } from "./schema";
import { subscribeAnswers, useMetalMarkdown } from "./metalMarkdown";
import { useWordPress } from "./useWordPress";
import { useEditing, type EditBox } from "./useEditing";
import { useMetalActions } from "./useMetalActions";
import { useUnread } from "./useUnread";
import { useWraps } from "./wraps";

export type SourceProps = {
  /// The pane's rows, which VirtualTranscript draws in their order.
  rows: readonly AcpmuxRow[];
  expanded: Pick<ReadonlySet<string>, "has">;
  sessionId: string | undefined;
  registry: NativeRegistry;
  onToggleActivity: (id: string) => void;
  onLoadFold?: (fold: number) => Promise<void>;
  onOpenDiff?: OpenDiff;
  githubRepository?: string;
  /// The prompts this pane sent to the chat (VirtualTranscript's `sends`).
  sends?: number;
  /// The chat goes on after `rows` (VirtualTranscript's `canLoadNewer`).
  goesOn?: boolean;
  /// The row the pane brings into view (VirtualTranscript's `reveal`).
  reveal?: Reveal;
  /// What a bare `#N` is of in a chat whose folder has no GitHub remote, until it names one.
  fallbackRepository?: string;
  /// The chat's client, which knows the record each row was made by.
  client?: { readonly current: { rowSeq(id: string): number | undefined } | undefined };
  /// Puts the page's own transcript at a row, or at its latest message (VirtualTranscript `placeNow`).
  place?: PlaceTranscript;
};

/// Half a character (a cut emoji in a tool's output) is `\\ud83d` in JSON, which the app's reader refuses.
const LONE = /(?<!\\)((?:\\\\)*)\\ud[89a-f][0-9a-f]{2}/gi;

const post = (batch: MetalBatch) => {
  const text = JSON.stringify(batch);
  return postNative<MetalReply | undefined>(METAL_ROWS_OP, {
    batch: text.includes("\\ud") ? text.replace(LONE, "$1\ufffd") : text,
  });
};

/// Runs work after the page's own: a message to itself, which no background timer rule holds back.
function laterPort(): (work: () => void) => void {
  const { port1, port2 } = new MessageChannel();
  const waiting: (() => void)[] = [];
  port1.onmessage = () => waiting.shift()?.();
  return (work) => {
    waiting.push(work);
    port2.postMessage(0);
  };
}

/// Where the theme's colours and the chat's code face are read (colors.ts, look.ts): an element in the transcript's tree,
/// so its rules' variables reach it, once it is mounted.
class Probe {
  private node: HTMLElement | null = null;
  place(node: HTMLElement | null): void {
    this.node = node;
  }
  readonly colors = (): MetalColors | undefined => (this.node ? readPageColors(this.node) : undefined);
  readonly look = (): MetalLook | undefined => (this.node ? readLook(this.node) : undefined);
}

/// Keeps the app's copy of the transcript's drawn rows (RowSource.ts) and draws the rows that are read
/// from their components, off the document.
export default function Source(props: SourceProps) {
  const { rows, expanded, sessionId, registry, onToggleActivity, onLoadFold, onOpenDiff, githubRepository } = props;
  const [wanted, setWanted] = useState<readonly Capture[]>([]);
  const [probe] = useState(() => new Probe());
  // Its element's callback ref, apart from it: the compiler takes what `ref` is given for a ref, and the row source reads
  // the probe while it is made.
  const [mount] = useState(() => (node: HTMLElement | null) => probe.place(node));
  const [stage] = useState(() => new Stage());
  const [column] = useState(() => (node: HTMLElement | null) => stage.place(node));
  const [source] = useState(
    () =>
      new RowSource(
        sessionId ?? "",
        {
          post,
          later: laterPort(),
          clock: () => performance.now(),
          capture: setWanted,
          gaveUp: () => void postNative(METAL_ROWS_OP, { gaveUp: true }),
          colors: probe.colors,
          look: probe.look,
          faces: stage,
        },
        Date.now(),
      ),
  );
  const [pictures] = useState(
    () =>
      new Pictures(
        { later: laterPort(), clock: () => performance.now() },
        (pic) => source.pictured(pic),
        () => source.answered(),
      ),
  );
  const [playing, setPlaying] = useState<Playing>();
  const [clips] = useState(() => new Clips(() => source.answered(), setPlaying));
  const [chart, setChart] = useState<ChartView>();
  const [charts] = useState(
    () =>
      new Charts(
        { later: laterPort(), clock: () => performance.now() },
        (pic) => source.pictured(pic),
        () => source.answered(),
        setChart,
      ),
  );
  const [cards] = useState(() => new Cards(() => source.answered()));
  const media = useMemo(() => ({ pictures, clips, charts, cards }), [pictures, clips, charts, cards]);
  const { promptImage } = useContext(TurnActionsContext);
  useLayoutEffect(() => pictures.readBy(promptImage), [pictures, promptImage]);
  const { lay, box, editing } = useEditing(rows);
  const env = useMetalEnv(props, media, lay, box);
  // The rows as the transcript shows them: it draws a chunk of the running turn that the pane does not.
  const update = useEffectEvent(() =>
    source.update(drawnNow(rows), {
      ...env,
      folds: expanded,
      turnOpen: (id) => expanded.has(id),
      toggleTurn: (id) => onToggleActivity(id),
    }),
  );
  // Before the rows it is of: they go in one batch.
  const { goesOn = false } = props;
  useLayoutEffect(() => source.endsEarly(goesOn), [source, goesOn]);
  useLayoutEffect(() => update(), [source, rows, env, expanded, onToggleActivity]);
  useLayoutEffect(() => subscribeDrawnNow(() => update()), []);
  const pulse = useSyncExternalStore(subscribeDrawnNow, drawnPulse);
  const { sends = 0, reveal } = props;
  const [opened] = useState({ sends });
  useLayoutEffect(() => {
    if (sends > opened.sends) source.promptSent();
  }, [source, sends, opened]);
  useLayoutEffect(() => source.go(reveal), [source, reveal]);
  const looking = useLooking(rows);
  useLayoutEffect(() => source.look(looking), [source, looking]);
  useOverTranscriptReport();
  useAppReader(props.place);
  useAppMoves(source);
  useAppKeys();
  useEffect(() => {
    source.resume();
    const quiet = subscribeDisclosure(() => source.disclosed());
    return () => {
      quiet();
      source.stop();
    };
  }, [source]);
  useEffect(
    () =>
      watchPageColors(document, () => {
        source.recolor();
        charts.recolor();
      }),
    [source, charts],
  );
  useEffect(() => stage.watch((all) => source.relaid(all)), [stage, source]);
  useEffect(() => watchLook(window, () => source.relook()), [source]);
  useEffect(() => subscribeChatDisplay(() => source.spread()), [source]);
  const { t } = env;
  const words = env.markdown?.env;
  const pressWords = useWordPress(pictures, clips, charts);
  const annotations = useSentAnnotationsVersion();
  useEffect(() => source.answered(), [source, annotations]);
  useEffect(() => (words ? subscribeAnswers(words.sessions, () => source.answered()) : undefined), [source, words]);

  const [hosts] = useState(() => new Map<string, HTMLElement>());
  const reads = useMemo<Reads>(
    () => ({
      last: (key) => source.lastOf(key),
      read: (capture, drawn, markdown) => source.captured(capture, drawn, markdown),
      markdown: words !== undefined,
      host: (key, host) => (host ? hosts.set(key, host) : hosts.delete(key)),
      stage,
      pictures,
    }),
    [source, hosts, words, stage, pictures],
  );
  useEffect(
    () =>
      onMetalPress(({ id, action, from }) => {
        const copied = () => void postNative(METAL_ROWS_OP, { copied: { id, action, word: t("code.copied") } });
        const did = (words && pressWords(action, source.words(id), source.drawn(id))) || source.press(id, action, from);
        if (did instanceof Promise) void did.then((took) => took && copied());
        else if (did && did !== true) {
          if (!hosts.has(did.capture)) flushSync(() => source.hold(did));
          const [host, row] = [hosts.get(did.capture), source.drawn(id)];
          pressCaptured({ capture: did, host, row, action, from, copied, lay });
        }
      }),
    [source, hosts, words, pressWords, lay, t],
  );
  const rightClick = useRightClick(source, pictures, stage);
  useEffect(() => onMetalMenu(rightClick), [rightClick]);
  useEffect(() => {
    const ink = new Ink({
      find: (id) => source.drawn(id),
      later: laterPort(),
      clock: () => performance.now(),
      send: (colours) => source.coloured(colours),
    });
    const quiet = onMetalInk((wanted) => ink.ask(wanted));
    return () => {
      quiet();
      ink.stop();
    };
  }, [source]);
  useEffect(() => {
    const quiet = onMetalPics((wanted) => {
      pictures.ask(wanted.filter((id) => !isChartPic(id)));
      charts.ask(wanted.filter(isChartPic));
    });
    return () => {
      quiet();
      pictures.stop();
      charts.stop();
    };
  }, [pictures, charts]);
  useEffect(() => onMetalMath((wanted) => source.equations.ask(wanted)), [source]);
  const own = (capture: Capture) => ({
    capture,
    registry,
    sessionId,
    onToggleActivity,
    onLoadFold,
    expanded: expanded.has(capture.row.id),
    onOpenDiff,
    githubRepository,
  });
  return (
    // A running line read here hears the chunks the transcript's own hears.
    <LiveLinePulseContext.Provider value={pulse}>
      <span ref={mount} aria-hidden="true" data-metal-colors="" style={{ display: "none" }} />
      <div className="metal-stage" aria-hidden="true" inert>
        <div className="acpmux-spacer">
          <div ref={column} className="acpmux-thread" />
        </div>
      </div>
      {/* As VirtualTranscript provides it: a row's pin and its senders are the chat's. */}
      <PromptMarksSession.Provider value={sessionId ?? ""}>
        {wanted.map((capture) => (
          <CapturedRow
            key={capture.capture}
            reads={reads}
            replyIn={editing?.of === capture.row.id ? editing.host : undefined}
            {...own(capture)}
          />
        ))}
        <AppHover source={source} stage={stage} pictures={pictures} row={(capture) => <OwnRow {...own(capture)} />} />
      </PromptMarksSession.Provider>
      <AppCards cards={cards} />
      {editing?.kind === "edit" && <AppEdit key={editing.id} {...editing} />}
      {editing?.kind === "reply" && <AppReply key={editing.id} {...editing} />}
      {editing?.kind === "timeline" && <AppTimeline key={editing.id} {...editing} />}
      <AppNotes source={source} sessionId={sessionId} />
      <AppCharts charts={charts} view={chart} onClose={() => setChart(undefined)} />
      {playing && (
        <VideoViewer
          src={playing.src}
          name={playing.name}
          autoPlay
          onError={() => {
            setPlaying(undefined);
            void clips.quickLook(playing.path);
          }}
          onClose={() => setPlaying(undefined)}
        />
      )}
    </LiveLinePulseContext.Provider>
  );
}

/// The record a row was made by, asked of the chat's client as it is then (outside the memo below: the React
/// Compiler skips a hook whose memo reads a ref).
const recordsOf = (client: SourceProps["client"]) => (id: string) => client?.current?.rowSeq(id);

/// What the rows' components read around them, for the rows drawn without one (projectRow.ts).
function useMetalEnv(
  props: SourceProps,
  media: OwnMedia,
  lay: MetalEnv["lay"],
  box: EditBox | undefined,
): Omit<MetalEnv, "folds" | "turnOpen" | "toggleTurn"> {
  const { sessionId, client } = props;
  const words = useMetalMarkdown(props, media);
  const t = useT();
  const language = usePaneLanguage();
  const view = useTranscriptView(sessionId);
  const keepThoughts = useContext(KeepThoughtsContext);
  const cwd = useContext(SessionCwdContext);
  const clockOffset = useContext(SubagentClockContext);
  const readOnly = useTranscriptReadOnly();
  const countsWork = useExperimentSwitch(FOLD_COUNTS_SWITCH);
  const { fork, forkSeq, forkAny, canSendPromptAgain } = useContext(TurnActionsContext);
  const messages = useContext(PresentationContext) === "messages";
  const renders = useContext(RenderPages);
  const waiting = useContext(WaitingOnContext);
  const reconnecting = useContext(LiveReconnectingContext);
  const counts = useContext(WorkingCountsContext);
  const capacityWait = useContext(CapacityWaitContext);
  const wraps = useWraps();
  const previews = useContext(PreviewChipsContext);
  const unread = useUnread();
  const forks = !fork ? undefined : forkAny ? ("any" as const) : (forkSeq ?? -1);
  const actions = useMetalActions(sessionId, forks, box);
  const interrupted = waiting !== undefined || reconnecting !== undefined;
  const sendsAgain = canSendPromptAgain === true;
  const workingLabels = counts
    ? workingParts(counts)
        .map((part) => ` · ${part.label}`)
        .join("")
    : "";
  const turn = useMemo<MetalTurnEnv>(
    () => ({
      forks,
      messages,
      sendsAgain,
      interrupted,
      workingLabels,
      renders,
      capacityTurn: capacityWait && ((turnId) => waitsFor(capacityWait, turnId)),
    }),
    [forks, messages, sendsAgain, interrupted, workingLabels, renders, capacityWait],
  );
  return useMemo(
    () => ({
      ...words,
      t,
      language,
      sessionId,
      view,
      keepThoughts,
      cwd,
      clockOffset,
      readOnly,
      countsWork,
      turn,
      actions,
      unread,
      wraps,
      previews,
      fork,
      lay,
      recordOf: recordsOf(client),
      now: Date.now,
    }),
    [
      words,
      t,
      language,
      sessionId,
      view,
      keepThoughts,
      cwd,
      clockOffset,
      readOnly,
      countsWork,
      turn,
      actions,
      unread,
      wraps,
      previews,
      fork,
      lay,
      client,
    ],
  );
}
