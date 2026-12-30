// The side panel beside the chat (cx-ncc.63, Claude parity): a document a reply carries in a fence
// (artifactPreview.ts) drawn as it renders, with its source on the Code tab. HTML and SVG draw in the
// offline artifact frame, an origin of its own that allows no connection, so a document cannot
// reach the pane, its bridge, acpmux or the network. Passive markup (no script, artifactNeedsRun) draws
// as the inline preview does (InlinePreview.tsx, leo-workspace design/artifacts.md): made inert first
// (previewDocument.ts: no refresh, no resource hint, no outbound link) and sent to the native artifact
// frame, whose host refuses every navigation but its own first request; markup with script waits for
// Run. Markdown draws as the transcript draws it. The gallery, which has no native frame, draws
// passive markup in srcdoc with the nonce'd frame script that refuses link clicks, and a frame that
// leaves its document anyway shows the source. Other dev pages show their source only.
import { useContext, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { SplitEdge, useSplitOpenResize } from "../../../ui/SplitEdge";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useT } from "../i18n";
import {
  artifactFileName,
  documentName,
  previewHtml,
  type Artifact,
  type ArtifactKind,
  InArtifactPanel,
} from "./artifactPreview";
import {
  artifactCanRender,
  artifactFrameURL,
  artifactGallery,
  artifactNeedsRun,
  galleryArtifactDocument,
} from "./artifactSandbox";
import { useArtifactCoversPane } from "./artifactPanelModel";
import { renderFrameCSS } from "./renderBase";
import { copyTextResult } from "./clipboard";
import { COPIED_MS } from "./copyButtonModel";
import { CodeBlock } from "./CodeBlock";
import { languageLabel } from "./codeBlockModel";
import { Check, ChevronLeft, ChevronRight, Close, Copy, Pin, SaveTray } from "./icons";
import { Markdown } from "./Markdown";
import {
  canRender,
  ranRenders,
  rememberRanRender,
  renderFrameURL,
  renderRunKey,
  RenderActionContext,
  useRenderFrame,
} from "./renderCardModel";
import {
  INLINE_PREVIEW_SANDBOX,
  nativePassiveHtml,
  passiveDocument,
  previewFrameDocument,
  previewNonce,
} from "./previewDocument";

export { OpenPreview } from "./OpenPreview";

/// Saves a document through the host's save panel (`pane.saveFile`): "saved", "cancelled" when the user
/// dismissed the panel (or one is already up), "unavailable" when no host could write it; the panel
/// then copies the document instead, as the inspector's Export does.
export type SaveDocument = (
  text: string,
  suggestedName: string,
  kind: ArtifactKind,
) => Promise<"saved" | "cancelled" | "unavailable">;

function runCopyArtifact(code: string): Promise<boolean> {
  try {
    return Promise.resolve(copyTextResult(code)).catch(() => false);
  } catch {
    return Promise.resolve(false);
  }
}

async function runSaveArtifact(
  onSave: SaveDocument,
  artifact: Artifact,
  jsx: boolean,
): Promise<"saved" | "cancelled" | "unavailable"> {
  try {
    // JSX saves as a standalone offline HTML document; Copy keeps its original source.
    const text = jsx
      ? galleryArtifactDocument((await import("./artifactJsx")).jsxDocument(artifact.code), renderFrameCSS())
      : artifact.code;
    return await onSave(text, artifactFileName(artifact), artifact.kind);
  } catch {
    // A host that failed to save is as good as none: copy the document instead.
    return "unavailable";
  }
}

export function ArtifactPanel({
  artifact: opened,
  versions = [opened],
  onClose,
  onSave,
  pinned = false,
  onPinChange,
  sourceTitle,
  sourceSessionId,
}: {
  artifact: Artifact;
  /// The document's versions in the chat (cx-ncc.64, `artifactVersions`), with the opened one: the
  /// header steps between them.
  versions?: readonly Artifact[];
  onClose(): void;
  /// Unset where the page has no host save panel (a gallery, a test): no Save.
  onSave?: SaveDocument;
  /** Pin keeps this exact source chat's preview visible while browsing other chats in this pane. */
  pinned?: boolean;
  onPinChange?(pinned: boolean): void;
  /** Original conversation's title, supplied by the host rather than the document. */
  sourceTitle?: string;
  /** Original conversation's session id, preventing pinned artifacts from escalating across chats. */
  sourceSessionId?: string;
}) {
  const t = useT();
  // The shown version by its text, not its place: a reply that finishes or a reload moves the list.
  const [shown, setShown] = useState(opened.code);
  const [heldChoice, setHeldChoice] = useState<Artifact | undefined>(undefined);
  // Only the live choice follows revisions; choosing an older version stays put.
  const [previousOpened, setPreviousOpened] = useState(opened);
  if (
    opened.identity &&
    previousOpened.identity === opened.identity &&
    (opened.revision ?? -Infinity) > (previousOpened.revision ?? -Infinity)
  ) {
    if (shown === previousOpened.code) setShown(opened.code);
    setPreviousOpened(opened);
  }

  // A shown version that left the list falls back to the opened one's place, then to it alone.
  const at = (code: string) => versions.findIndex((version) => version.code === code);
  const found = at(shown) >= 0 ? at(shown) : at(opened.code);
  const held = opened.identity && at(shown) < 0 && heldChoice?.code === shown ? heldChoice : undefined;
  const list = held ? [held, ...versions] : found >= 0 ? versions : [opened];
  const index = held ? 0 : Math.max(0, found);
  const artifact = list[index]!;
  const jsx = /^(jsx|tsx)$/i.test(artifact.lang);
  const previews =
    artifact.kind === "markdown" || (artifact.render ? canRender() : artifactCanRender()) || artifactGallery();
  const [tab, setTab] = useState<"preview" | "code">(previews ? "preview" : "code");
  const [copied, setCopied] = useState(false);
  const [saved, setSaved] = useState(false);
  const mounted = useRef(true);
  const copyGeneration = useRef(0);
  const saveGeneration = useRef(0);
  const savingRef = useRef(false);
  const copyTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const saveTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const step = (to: number) => {
    copyGeneration.current += 1;
    saveGeneration.current += 1;
    savingRef.current = false;
    clearTimeout(copyTimer.current);
    copyTimer.current = undefined;
    clearTimeout(saveTimer.current);
    saveTimer.current = undefined;
    setHeldChoice(list[to]!);
    setShown(list[to]!.code);
    setCopied(false);
    setSaved(false);
  };
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      copyGeneration.current += 1;
      savingRef.current = false;
      clearTimeout(copyTimer.current);
      copyTimer.current = undefined;
      clearTimeout(saveTimer.current);
      saveTimer.current = undefined;
    };
  }, []);
  useEffect(() => {
    copyGeneration.current += 1;
    saveGeneration.current += 1;
    savingRef.current = false;
    clearTimeout(copyTimer.current);
    copyTimer.current = undefined;
    clearTimeout(saveTimer.current);
    saveTimer.current = undefined;
    setCopied(false);
    setSaved(false);
  }, [artifact.code]);
  // "Copied" and "Saved" are a moment's confirmation, then the buttons return to Copy / Save.
  const startCopy = (code: string) => {
    const id = ++copyGeneration.current;
    void runCopyArtifact(code).then((ok) => {
      if (!mounted.current || copyGeneration.current !== id) return;
      clearTimeout(copyTimer.current);
      copyTimer.current = undefined;
      if (!ok) {
        setCopied(false);
        return;
      }
      setCopied(true);
      const handle = setTimeout(() => {
        if (copyTimer.current !== handle) return;
        copyTimer.current = undefined;
        if (mounted.current) setCopied(false);
      }, 1500);
      copyTimer.current = handle;
    });
  };
  const startSave = () => {
    if (!onSave || savingRef.current) return;
    savingRef.current = true;
    const id = ++saveGeneration.current;
    const code = artifact.code;
    void runSaveArtifact(onSave, artifact, jsx).then((outcome) => {
      if (saveGeneration.current !== id) return;
      savingRef.current = false;
      if (!mounted.current) {
        if (outcome === "unavailable") void runCopyArtifact(code);
        return;
      }
      clearTimeout(saveTimer.current);
      saveTimer.current = undefined;
      if (outcome === "saved") {
        setSaved(true);
        const handle = setTimeout(() => {
          if (saveTimer.current !== handle) return;
          saveTimer.current = undefined;
          if (mounted.current) setSaved(false);
        }, COPIED_MS);
        saveTimer.current = handle;
      } else {
        setSaved(false);
      }
      if (outcome === "unavailable") startCopy(code);
    });
  };
  // Opening the panel narrows the chat and its composer beside it, and closing it widens them again: a
  // split's resize (schemas/layout-motion/contract.json `resize`), one move of each box.
  useSplitOpenResize("side panel");
  const panel = useRef<HTMLElement>(null);
  // Closing hands focus back to what opened the panel (an Open button in the transcript): the panel
  // unmounts with focus inside it, which would otherwise drop to the page. Capture before layout focus handoff.
  useLayoutEffect(() => {
    const opener = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    return () => {
      const focused = document.activeElement;
      if (opener?.isConnected && (!focused || focused === document.body)) opener.focus({ preventScroll: true });
    };
  }, []);
  // Covering a narrow pane (opened there, or the pane narrowed under it), the panel hides the chat under
  // it (conversation.css) and whatever in it had focus: focus moves into the panel, so Escape and Tab
  // reach it rather than a hidden control. Focus on what stays in view (the Background tasks panel over
  // it, the image viewer) stays put; beside a wide chat the chat keeps focus.
  const covers = useArtifactCoversPane();
  useLayoutEffect(() => {
    if (!covers) return;
    const element = panel.current;
    if (!element) return;
    const doc = element.ownerDocument;
    const focusIfLost = () => {
      if (isPageHidden(doc)) return false;
      const active = doc.activeElement;
      if (element.contains(active)) return true;
      const lost =
        !(active instanceof HTMLElement) ||
        active === doc.body ||
        (typeof active.checkVisibility === "function" && !active.checkVisibility({ visibilityProperty: true }));
      if (lost) element.focus({ preventScroll: true });
      return true;
    };
    if (focusIfLost()) return;
    let live = true;
    let stop = () => {};
    stop = onPageVisibilityChange((hidden) => {
      if (!live || hidden) return;
      stop();
      stop = () => {};
      focusIfLost();
    }, doc);
    return () => {
      live = false;
      stop();
    };
  }, [covers]);
  // The document's own name (its heading or <title>), else its file's, else what it is: a table, or
  // its language.
  const language = languageLabel(artifact.lang, t);
  const title =
    documentName(artifact) || artifact.path?.split("/").pop() || (artifact.table ? t("artifact.table") : language);
  return (
    // oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- Escape closes the panel from its tabs, buttons or a focused frame's edge.
    <aside
      ref={panel}
      // Takes focus when it covers the pane (above); never a Tab stop of its own.
      tabIndex={-1}
      className="acpmux-artifact"
      // Slides in from the pane's right edge (ui/presence.ts).
      data-enter="right"
      aria-label={t("artifact.panel")}
      // ui-allow: Escape closes the panel from anywhere inside it
      onKeyDown={(event) => {
        if (event.key !== "Escape" || event.defaultPrevented) return;
        if (
          event.nativeEvent.isComposing ||
          event.keyCode === 229 ||
          event.metaKey ||
          event.ctrlKey ||
          event.altKey ||
          event.shiftKey
        )
          return;
        event.preventDefault();
        event.stopPropagation();
        onClose();
      }}
    >
      {/* Its left edge is the split's divider and drags as one (ui/SplitEdge.tsx). The width is a share of
          the pane set on the shell, where the Background tasks column and the header's push read it too,
          so everything beside the chat moves with the edge. */}
      <SplitEdge
        side="left"
        property="--acpmux-artifact-share"
        storageKey="cmux.agentPane.artifact.share"
        unit="vw"
        min={20}
        max={80}
        on="parent"
      />
      <div className="acpmux-artifact-bar">
        <span className="acpmux-artifact-title">{title}</span>
        {pinned && (
          <span className="acpmux-artifact-source">
            {t("sidebar.pinned")}
            {sourceTitle ? ` · ${sourceTitle}` : ""}
          </span>
        )}
        {list.length > 1 && (
          <span className="acpmux-artifact-versions">
            <button
              type="button"
              className="cv-iconbtn cv-iconbtn--compact"
              aria-label={t("artifact.previousVersion")}
              disabled={index === 0}
              onClick={() => step(index - 1)}
            >
              <ChevronLeft size={14} />
            </button>
            <span className="acpmux-artifact-version">{`${index + 1}/${list.length}`}</span>
            <button
              type="button"
              className="cv-iconbtn cv-iconbtn--compact"
              aria-label={t("artifact.nextVersion")}
              disabled={index === list.length - 1}
              onClick={() => step(index + 1)}
            >
              <ChevronRight size={14} />
            </button>
          </span>
        )}
        {previews && (
          <span className="acpmux-artifact-tabs">
            <button
              type="button"
              className="acpmux-artifact-tab"
              aria-label={t("artifact.preview")}
              aria-pressed={tab === "preview"}
              onClick={() => setTab("preview")}
            >
              {t("artifact.preview")}
            </button>
            <button
              type="button"
              className="acpmux-artifact-tab"
              aria-label={t("artifact.code")}
              aria-pressed={tab === "code"}
              onClick={() => setTab("code")}
            >
              {t("artifact.code")}
            </button>
          </span>
        )}
        <span className="acpmux-artifact-actions">
          {onPinChange && (
            <button
              type="button"
              className="cv-iconbtn cv-iconbtn--compact"
              aria-label={t(pinned ? "chatMenu.unpin" : "chatMenu.pin")}
              title={t(pinned ? "chatMenu.unpin" : "chatMenu.pin")}
              aria-pressed={pinned}
              onClick={() => onPinChange(!pinned)}
            >
              <Pin filled={pinned} size={14} />
            </button>
          )}
          <button
            type="button"
            className="cv-iconbtn cv-iconbtn--compact"
            aria-label={copied ? t("turn.copied") : t("turn.copy")}
            onClick={() => startCopy(artifact.code)}
          >
            <Copy size={14} />
          </button>
          {onSave && (
            <button
              type="button"
              className="cv-iconbtn cv-iconbtn--compact"
              aria-label={saved ? t("artifact.saved") : t("artifact.save")}
              title={saved ? t("artifact.saved") : t("artifact.save")}
              onClick={startSave}
            >
              {saved ? <Check size={14} /> : <SaveTray size={14} />}
            </button>
          )}
          <button
            type="button"
            className="cv-iconbtn cv-iconbtn--compact"
            aria-label={t("artifact.close")}
            onClick={onClose}
          >
            <Close size={14} />
          </button>
        </span>
      </div>
      <div className="acpmux-artifact-body">
        {tab === "code" || !previews ? (
          <CodeBlock code={artifact.code} lang={artifact.lang} />
        ) : artifact.kind === "markdown" ? (
          <div className="acpmux-artifact-doc">
            {/* Its tables are already open here: they offer no Open into the panel that shows them. */}
            <InArtifactPanel.Provider value>
              <Markdown>{artifact.code}</Markdown>
            </InArtifactPanel.Provider>
          </div>
        ) : (
          // Each version is its own frame: a frame draws the first document it is sent, and a
          // version with script waits for Run again.
          <ArtifactFrame
            key={artifact.identity ?? artifact.code}
            html={previewHtml(artifact)}
            code={artifact.code}
            lang={artifact.lang}
            title={title}
            jsx={jsx}
            render={!!artifact.render}
            sourceSessionId={sourceSessionId}
          />
        )}
      </div>
    </aside>
  );
}

export function ArtifactFrame({
  html,
  code,
  lang,
  title,
  jsx,
  render,
  sourceSessionId,
}: {
  html: string;
  code: string;
  lang: string;
  title: string;
  jsx: boolean;
  render: boolean;
  sourceSessionId?: string;
}) {
  const t = useT();
  const { sessionId: activeSessionId, onAction } = useContext(RenderActionContext);
  const runSessionId = sourceSessionId ?? activeSessionId;
  const runKey = renderRunKey(runSessionId, html);
  // Fail closed: actions are only enabled when the caller explicitly supplies `sourceSessionId`
  // matching the currently active local session (never when missing or from a pinned chat).
  const canInvokeActions = Boolean(
    onAction && sourceSessionId !== undefined && activeSessionId !== undefined && sourceSessionId === activeSessionId,
  );
  const requiresRun = render || jsx || artifactNeedsRun(html);
  // Consent is for one document in one session: a live revision with new script waits for Run again.
  const [allowedHtml, setAllowedHtml] = useState(() => (ranRenders.has(runKey) ? html : undefined));
  const allowed = allowedHtml === html || ranRenders.has(runKey);
  // The passive frame left its document (or a running frame navigated away): show the source.
  const [left, setLeft] = useState(false);
  // Markup with no script, made inert; nil when the rewrite left it needing Run after all
  // (previewDocument.ts passiveDocument), which shows the source rather than offer Run on markup that
  // carried no script as written.
  const inert = useMemo(() => (requiresRun ? undefined : passiveDocument(html)), [requiresRun, html]);
  if (left || (!requiresRun && inert === undefined)) return <CodeBlock code={code} lang={lang} />;
  if (inert !== undefined) return <PassiveFrame html={inert} title={title} onLeave={() => setLeft(true)} />;
  if (!allowed)
    return (
      <div className="acpmux-artifact-run">
        <button
          type="button"
          className="acpmux-review-changes"
          onClick={() => {
            rememberRanRender(runKey);
            setAllowedHtml(html);
          }}
        >
          {t("render.run")}
        </button>
      </div>
    );
  return jsx ? (
    <JsxFrame key={html} code={html} title={title} render={render} onLeave={() => setLeft(true)} />
  ) : (
    <RunningFrame
      key={html}
      html={html}
      title={title}
      render={render}
      onAction={canInvokeActions ? onAction : undefined}
      onLeave={() => setLeft(true)}
    />
  );
}

/// Script-free markup, already made inert (`passiveDocument`). In the app it goes to the native
/// artifact frame, which writes it into itself under its own policy and whose host delegate refuses
/// every navigation after its own first request (a `srcdoc` frame there would take the pane's policy, so no frame script could run).
function PassiveFrame({ html, title, onLeave }: { html: string; title: string; onLeave(): void }) {
  const url = artifactFrameURL();
  return url ? (
    <NativePassiveFrame html={html} title={title} url={url} />
  ) : (
    <GalleryPassiveFrame html={html} title={title} onLeave={onLeave} />
  );
}

function NativePassiveFrame({ html, title, url }: { html: string; title: string; url: string }) {
  const sent = useMemo(() => nativePassiveHtml(html), [html]);
  const { frame } = useRenderFrame(sent, { measureHeight: false });
  return (
    <iframe
      ref={frame}
      className="acpmux-artifact-frame"
      src={url}
      title={title}
      sandbox={INLINE_PREVIEW_SANDBOX}
      referrerPolicy="no-referrer"
    />
  );
}

/// The gallery's: srcdoc behind the preview policy, where only the frame's nonce'd script runs and
/// refuses link clicks (previewDocument.ts). A second load means the frame navigated away from its
/// document anyway, to a page that would run without the policy, so the frame goes.
function GalleryPassiveFrame({ html, title, onLeave }: { html: string; title: string; onLeave(): void }) {
  const loads = useRef(0);
  const [nonce] = useState(previewNonce);
  const srcDoc = useMemo(() => previewFrameDocument(html, renderFrameCSS(), nonce), [html, nonce]);
  return (
    <iframe
      className="acpmux-artifact-frame"
      srcDoc={srcDoc}
      onLoad={() => {
        loads.current += 1;
        if (loads.current > 1) onLeave();
      }}
      title={title}
      sandbox={INLINE_PREVIEW_SANDBOX}
      referrerPolicy="no-referrer"
    />
  );
}

function JsxFrame({ code, title, render, onLeave }: { code: string; title: string; render: boolean; onLeave(): void }) {
  const [html, setHtml] = useState<string>();
  const [failed, setFailed] = useState(false);
  useEffect(() => {
    let active = true;
    void loadArtifactJsx()
      .then(({ jsxDocument }) => {
        if (active) setHtml(jsxDocument(code));
      })
      .catch(() => {
        if (active) setFailed(true);
      });
    return () => {
      active = false;
    };
  }, [code]);
  if (failed) return <CodeBlock code={code} lang="jsx" />;
  return html === undefined ? null : <RunningFrame html={html} title={title} render={render} onLeave={onLeave} />;
}

function RunningFrame({
  html,
  title,
  render,
  onAction,
  onLeave,
}: {
  html: string;
  title: string;
  render: boolean;
  onAction?: (payload: import("./renderFrame").RenderActionPayload) => Promise<void>;
  onLeave(): void;
}) {
  const loads = useRef(0);
  const { frame } = useRenderFrame(html, onAction ? { onAction, measureHeight: false } : { measureHeight: false });
  // A trusted native origin always uses its offline endpoint, even on a URL that looks like the gallery's.
  const endpoint = render ? renderFrameURL() : artifactFrameURL();
  const gallery = !endpoint && artifactGallery();
  return (
    <iframe
      ref={frame}
      className="acpmux-artifact-frame"
      src={gallery ? undefined : endpoint}
      srcDoc={gallery ? galleryArtifactDocument(html, renderFrameCSS()) : undefined}
      title={title}
      sandbox="allow-scripts"
      allow=""
      referrerPolicy="no-referrer"
      onLoad={() => {
        // Gallery `srcDoc` frames have 1 normal load; native bootstrap frames have 2 (bootstrap +
        // `document.open/write/close`). Any load past that indicates an unexpected navigation.
        loads.current += 1;
        if (loads.current > (gallery ? 1 : 2)) onLeave();
      }}
    />
  );
}

const loadArtifactJsx = () => import("./artifactJsx");
