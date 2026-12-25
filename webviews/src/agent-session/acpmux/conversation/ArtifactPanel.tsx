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
import { useContext, useEffect, useMemo, useRef, useState } from "react";
import { Menu, MenuButton, MenuItem, MenuPopup } from "../../../ui/Menu";
import { SplitEdge, useSplitOpenResize } from "../../../ui/SplitEdge";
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
import { copyText } from "./clipboard";
import { CodeBlock } from "./CodeBlock";
import { languageLabel } from "./codeBlockModel";
import {
  buildInertPrintDocument,
  downloadArtifactFile,
  extractMarkdownOutline,
  scrollToOutlineHeading,
} from "./artifactOutline";
import {
  Check,
  ChevronLeft,
  ChevronRight,
  Close,
  Copy,
  FileDoc,
  Globe,
  MoreActions,
  OpenTab,
  Pin,
  Retry,
  SaveTray,
  SummaryToggle,
} from "./icons";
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

export function ArtifactPanel({
  artifact: opened,
  versions = [opened],
  onClose,
  onSave,
  onExportPdf,
  onShare,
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
  /** Optional native host callback to print/export the inert script-free snapshot as PDF. */
  onExportPdf?: (inertHtml: string, suggestedName: string) => Promise<void> | void;
  /** Optional host callback to share the artifact; falls back to copying a share bundle. */
  onShare?: (artifact: Artifact, title: string) => Promise<void> | void;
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
  const heldChoice = useRef<Artifact | undefined>(undefined);
  // Only the live choice follows revisions; choosing an older version stays put.
  const previousOpened = useRef(opened);
  const previous = previousOpened.current;
  if (
    opened.identity &&
    previous.identity === opened.identity &&
    (opened.revision ?? -Infinity) > (previous.revision ?? -Infinity)
  ) {
    if (shown === previous.code) setShown(opened.code);
    previousOpened.current = opened;
  }

  // A shown version that left the list falls back to the opened one's place, then to it alone.
  const at = (code: string) => versions.findIndex((version) => version.code === code);
  const found = at(shown) >= 0 ? at(shown) : at(opened.code);
  const held = opened.identity && at(shown) < 0 && heldChoice.current?.code === shown ? heldChoice.current : undefined;
  const list = held ? [held, ...versions] : found >= 0 ? versions : [opened];
  const index = held ? 0 : Math.max(0, found);
  const artifact = list[index]!;
  const jsx = /^(jsx|tsx)$/i.test(artifact.lang);
  const previews =
    artifact.kind === "markdown" || (artifact.render ? canRender() : artifactCanRender()) || artifactGallery();
  const [tab, setTab] = useState<"preview" | "code">(previews ? "preview" : "code");
  const [copied, setCopied] = useState(false);
  const [copiedPath, setCopiedPath] = useState(false);
  const [saved, setSaved] = useState(false);
  const [shared, setShared] = useState(false);
  const [reloadNonce, setReloadNonce] = useState(0);
  const [outlineOpen, setOutlineOpen] = useState(false);
  const [activeHeadingId, setActiveHeadingId] = useState<string>();
  const docRef = useRef<HTMLDivElement>(null);
  const outline = useMemo(
    () => (artifact.kind === "markdown" ? extractMarkdownOutline(artifact.code) : []),
    [artifact.kind, artifact.code],
  );
  const step = (to: number) => {
    heldChoice.current = list[to]!;
    setShown(list[to]!.code);
    setCopied(false);
    setCopiedPath(false);
    setSaved(false);
    setShared(false);
  };
  // "Copied" is a moment's confirmation, then the button reads Copy again.
  useEffect(() => {
    if (!copied) return;
    const timer = setTimeout(() => setCopied(false), 1500);
    return () => clearTimeout(timer);
  }, [copied]);
  useEffect(() => {
    if (!copiedPath) return;
    const timer = setTimeout(() => setCopiedPath(false), 1500);
    return () => clearTimeout(timer);
  }, [copiedPath]);
  useEffect(() => {
    if (!shared) return;
    const timer = setTimeout(() => setShared(false), 1500);
    return () => clearTimeout(timer);
  }, [shared]);
  // Opening the panel narrows the chat and its composer beside it, and closing it widens them again: a
  // split's resize (schemas/layout-motion/contract.json `resize`), one move of each box.
  useSplitOpenResize("side panel");
  const panel = useRef<HTMLElement>(null);
  // Closing hands focus back to what opened the panel (an Open button in the transcript): the panel
  // unmounts with focus inside it, which would otherwise drop to the page.
  useEffect(() => {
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
  useEffect(() => {
    const element = panel.current;
    const active = document.activeElement;
    if (!covers || !element || element.contains(active)) return;
    const lost =
      !(active instanceof HTMLElement) ||
      active === document.body ||
      (typeof active.checkVisibility === "function" && !active.checkVisibility({ visibilityProperty: true }));
    if (lost) element.focus({ preventScroll: true });
  }, [covers]);
  // The document's own name (its heading or <title>), else its file's, else what it is: a table, or
  // its language.
  const language = languageLabel(artifact.lang, t);
  const title =
    documentName(artifact) || artifact.path?.split("/").pop() || (artifact.table ? t("artifact.table") : language);

  const exportDocument = async () => {
    const text = jsx
      ? galleryArtifactDocument((await import("./artifactJsx")).jsxDocument(artifact.code), renderFrameCSS())
      : artifact.code;
    const suggested = artifactFileName(artifact);
    if (onSave) {
      const outcome = await onSave(text, suggested, artifact.kind).catch(() => "unavailable" as const);
      setSaved(outcome === "saved");
      if (outcome === "unavailable") void copyText(artifact.code).then(() => setCopied(true));
      return;
    }
    const ext = artifact.kind === "markdown" ? "md" : artifact.kind === "svg" ? "svg" : "html";
    const fileName = suggested ? (suggested.includes(".") ? suggested : `${suggested}.${ext}`) : `artifact.${ext}`;
    if (downloadArtifactFile(text, fileName)) {
      setSaved(true);
    } else {
      void copyText(text).then(() => setCopied(true));
    }
  };

  const exportPdf = async () => {
    const inertHtml = buildInertPrintDocument(artifact, title);
    const suggested = artifactFileName(artifact) || title;
    if (onExportPdf) {
      await onExportPdf(inertHtml, suggested);
      return;
    }
    downloadArtifactFile(
      inertHtml,
      `${suggested.replace(/[^a-z0-9._-]+/gi, "-") || "artifact"}-print.html`,
      "text/html;charset=utf-8",
    );
  };

  const shareArtifact = async () => {
    if (onShare) {
      await onShare(artifact, title);
      setShared(true);
      return;
    }
    const header = `# ${title} (v${index + 1})${
      artifact.path
        ? `
Path: ${artifact.path}`
        : ""
    }

`;
    await copyText(header + artifact.code);
    setShared(true);
  };

  const showOutlineToggle = artifact.kind === "markdown" && outline.length > 0 && tab === "preview";
  const showOutlineRail = showOutlineToggle && outlineOpen;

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
        event.preventDefault();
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
        <span className="acpmux-artifact-version-badge">{`v${index + 1}`}</span>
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
            onClick={() => void copyText(artifact.code).then(() => setCopied(true))}
          >
            <Copy size={14} />
          </button>
          {onSave && (
            <button
              type="button"
              className="cv-iconbtn cv-iconbtn--compact"
              aria-label={saved ? t("artifact.saved") : t("artifact.save")}
              title={saved ? t("artifact.saved") : t("artifact.save")}
              onClick={() => void exportDocument()}
            >
              {saved ? <Check size={14} /> : <SaveTray size={14} />}
            </button>
          )}
          <button
            type="button"
            className="cv-iconbtn cv-iconbtn--compact"
            aria-label={t("artifact.reload")}
            title={t("artifact.reload")}
            onClick={() => setReloadNonce((n) => n + 1)}
          >
            <Retry size={14} />
          </button>
          {showOutlineToggle && (
            <button
              type="button"
              className="cv-iconbtn cv-iconbtn--compact"
              aria-label={t("artifact.outline")}
              title={t("artifact.outline")}
              aria-pressed={outlineOpen}
              onClick={() => setOutlineOpen((open) => !open)}
            >
              <SummaryToggle size={14} />
            </button>
          )}
          <Menu>
            <MenuButton
              className="cv-iconbtn cv-iconbtn--compact"
              label={t("artifact.moreActions")}
              data-menu="artifact-actions"
            >
              <MoreActions size={14} />
            </MenuButton>
            <MenuPopup align="end" label={t("artifact.moreActions")}>
              <MenuItem data-value="copy" onSelect={() => void copyText(artifact.code).then(() => setCopied(true))}>
                <span className="acpmux-artifact-menu-row">
                  <Copy size={14} />
                  <span>{copied ? t("turn.copied") : t("turn.copy")}</span>
                </span>
              </MenuItem>
              <MenuItem
                data-value="copy-path"
                disabled={!artifact.path}
                onSelect={() => {
                  if (!artifact.path) return;
                  void copyText(artifact.path).then(() => setCopiedPath(true));
                }}
              >
                <span className="acpmux-artifact-menu-row">
                  <Globe size={14} />
                  <span>{copiedPath ? t("artifact.copiedPath") : t("artifact.copyPath")}</span>
                </span>
              </MenuItem>
              <MenuItem data-value="export" onSelect={() => void exportDocument()}>
                <span className="acpmux-artifact-menu-row">
                  <SaveTray size={14} />
                  <span>{t("artifact.export")}</span>
                </span>
              </MenuItem>
              <MenuItem data-value="export-pdf" onSelect={() => void exportPdf()}>
                <span className="acpmux-artifact-menu-row">
                  <FileDoc size={14} />
                  <span>{t("artifact.exportPdf")}</span>
                </span>
              </MenuItem>
              <MenuItem data-value="share" onSelect={() => void shareArtifact()}>
                <span className="acpmux-artifact-menu-row">
                  <OpenTab size={14} />
                  <span>{shared ? t("artifact.shared") : t("artifact.share")}</span>
                </span>
              </MenuItem>
            </MenuPopup>
          </Menu>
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
      <div className="acpmux-artifact-stage">
        <div className="acpmux-artifact-body" ref={docRef}>
          {tab === "code" || !previews ? (
            <CodeBlock key={`code-${reloadNonce}`} code={artifact.code} lang={artifact.lang} />
          ) : artifact.kind === "markdown" ? (
            <div key={`md-${reloadNonce}`} className="acpmux-artifact-doc">
              {/* Its tables are already open here: they offer no Open into the panel that shows them. */}
              <InArtifactPanel.Provider value>
                <Markdown>{artifact.code}</Markdown>
              </InArtifactPanel.Provider>
            </div>
          ) : (
            // Each version is its own frame: a frame draws the first document it is sent, and a
            // version with script waits for Run again.
            <ArtifactFrame
              key={`${artifact.identity ?? artifact.code}:${reloadNonce}`}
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
        {showOutlineRail && (
          <nav className="acpmux-artifact-outline" aria-label={t("artifact.outlineTitle")}>
            <div className="acpmux-artifact-outline__title">{t("artifact.outlineTitle")}</div>
            <ul className="acpmux-artifact-outline__list">
              {outline.map((heading) => (
                <li key={heading.id} className="acpmux-artifact-outline__item" data-level={heading.level}>
                  <button
                    type="button"
                    className="acpmux-artifact-outline__link"
                    aria-current={activeHeadingId === heading.id ? "location" : undefined}
                    onClick={() => {
                      setActiveHeadingId(heading.id);
                      scrollToOutlineHeading(docRef.current, heading);
                    }}
                  >
                    {heading.text}
                  </button>
                </li>
              ))}
            </ul>
          </nav>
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
    void import("./artifactJsx")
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
