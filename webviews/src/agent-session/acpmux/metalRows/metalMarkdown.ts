// What a reply's and a prompt's words are drawn from, for the rows that are drawn without a component: the state
// its chips take from context, kept as one object until any of it reads another way.
import { useContext, useMemo, useState, useSyncExternalStore } from "react";
import { ArtifactContext, InArtifactPanel } from "../conversation/artifactPreview";
import { turnOpener } from "../conversation/bareReferences";
import { NO_HELPER_LINKS, useHelperLinks, type HelperLinkIndex } from "../conversation/helperLinks";
import type { WordOptions } from "../conversation/markdownReads";
import { useTranscriptReadOnly } from "../conversation/readOnly";
import { subscribeSessionRefs } from "../conversation/sessionRefs";
import { SkillWordsContext } from "../conversation/skillWords";
import { useRowRepositories } from "../conversation/useRowRepositories";
import { subscribeCmuxLinks } from "../chips/cmuxLinkResolve";
import { FileKindIconArmContext } from "../chips/fileKindIconModel";
import { subscribeLinkStore } from "../chips/linkStore";
import { fileKindIcon } from "../chips/fileKindIcon.experiment";
import { useExperimentSwitch } from "../../../experiments/switches";
import { useExperimentArm } from "../../../experiments/useExperimentArm";
import { usePaneLanguage, useT } from "../i18n";
import type { AcpmuxRow } from "../model";
import { useComposerSettings } from "../composerSettings";
import { NO_MENTIONS, useStartedMentions, type StartedMentions } from "../started/startedSessionCardModel";
import { SessionHoverContext } from "../started/sessionHoverCardModel";
import { SubsessionContext } from "../subagents/subsessions";
import { drawnReferences } from "../transcript/drawnReferences";
import { metalMarkdownAsked, subscribeMetalRows } from "./asked";
import type { MetalEnv, MetalMarkdown } from "./drawn";
import type { Charts } from "./charts";
import type { Clips } from "./clips";
import type { Pictures } from "./pictures";
import { promptWords } from "./promptWords";

type Props = {
  rows: readonly AcpmuxRow[];
  sessionId: string | undefined;
  githubRepository?: string;
  fallbackRepository?: string;
};

/// The last value given for a key, so that one made again of the same parts is the same object.
class Kept<Value> {
  private held: { key: string; value: Value } | undefined;

  of(key: string, value: Value): Value {
    if (this.held?.key !== key) this.held = { key, value };
    return this.held.value;
  }
}

const mentionsKey = ({ mentions }: StartedMentions) =>
  JSON.stringify(mentions.map(({ sessionId, text }) => [sessionId, text]));
const helpersKey = (helpers: HelperLinkIndex) =>
  JSON.stringify([
    helpers.resolveConversation !== undefined,
    helpers.targets.map(({ id, kind, label, detail, harness, ids }) => [id, kind, label, detail, harness, ids]),
  ]);

/// The Markdown half of the rows' environment; `markdown` is undefined while the app asks for none.
export function useMetalMarkdown(
  props: Props,
  pictures: Pictures,
  clips: Clips,
  charts: Charts,
): Pick<MetalEnv, "markdown" | "scopeAt" | "references" | "repositoryAt"> {
  const { rows, sessionId, githubRepository, fallbackRepository } = props;
  const asked = useSyncExternalStore(subscribeMetalRows, metalMarkdownAsked, () => false);
  const t = useT();
  const readOnly = useTranscriptReadOnly();
  const subsessions = useContext(SubsessionContext);
  const sessions = useContext(SessionHoverContext)?.store;
  const openArtifact = useContext(ArtifactContext);
  const inPanel = useContext(InArtifactPanel);
  const opensPanel = openArtifact !== undefined && !inPanel;
  const iconArm = useExperimentArm(fileKindIcon);
  const fileIcon = useContext(FileKindIconArmContext) ?? iconArm;
  const skills = useContext(SkillWordsContext);
  const view = useComposerSettings().attachmentView;
  const language = usePaneLanguage();
  const added = useExperimentSwitch("transcriptWorkLog") ? t("worklog.addedToContext") : undefined;
  const mentions = useStartedMentions();
  const links = useHelperLinks();
  const [kept] = useState(() => ({ started: new Kept<StartedMentions>(), helpers: new Kept<HelperLinkIndex>() }));
  const started = useMemo(
    () => (mentions.mentions.length ? kept.started.of(mentionsKey(mentions), mentions) : NO_MENTIONS),
    [kept, mentions],
  );
  const helpers = useMemo(
    () =>
      links.targets.length || links.resolveConversation ? kept.helpers.of(helpersKey(links), links) : NO_HELPER_LINKS,
    [kept, links],
  );
  const markdown = useMemo<MetalMarkdown | undefined>(() => {
    if (!asked) return undefined;
    const reply: WordOptions = {
      started: started === NO_MENTIONS ? undefined : started,
      helpers: helpers === NO_HELPER_LINKS ? undefined : helpers,
    };
    return {
      env: { t, readOnly, subsessions, sessions, opensPanel, fileIcon, pictures, clips, charts },
      reply,
      prompt: (row) => promptWords(row, { t, language, added, skills, links: reply, view }),
    };
  }, [
    asked,
    t,
    language,
    added,
    readOnly,
    subsessions,
    sessions,
    opensPanel,
    fileIcon,
    pictures,
    clips,
    charts,
    started,
    helpers,
    skills,
    view,
  ]);
  const repositories = useRowRepositories(rows, githubRepository, fallbackRepository);
  return useMemo(
    () => ({
      markdown,
      references: () => drawnReferences(sessionId),
      scopeAt: (drawn, at) => {
        const references = drawnReferences(sessionId);
        return references ? references.scopeOf(turnOpener(references.cache, drawn, at)) : null;
      },
      repositoryAt: (at) => githubRepository ?? repositories?.(at),
    }),
    [markdown, sessionId, githubRepository, repositories],
  );
}

/// Runs `listener` when an answer a reply's chips wait for may have come.
export function subscribeAnswers(
  sessions: { subscribe(listener: () => void): () => void } | undefined,
  listener: () => void,
): () => void {
  const quiet = [
    subscribeLinkStore(listener),
    subscribeSessionRefs(listener),
    subscribeCmuxLinks(listener),
    sessions?.subscribe(listener),
  ];
  return () => {
    for (const one of quiet) one?.();
  };
}
