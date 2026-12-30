// A prompt's bubble, with its action row under its right edge (Leo's spec, after Claude Code
// desktop's): the prompt's age ("3 days ago"; "Oct 18, 2026, 10:16 PM" above it on
// hover), then Copy, Edit, Fork from here and Bookmark, each naming itself on hover. The ellipsis
// is gone; its menu remains on right-click. Bookmark toggles the same saved mark as the rail.
// Fork hides where the harness cannot fork there (cx-ncc.60, Claude parity;
// Leo, GUI push 2026-10-20/21). The row shows on hover or keyboard focus only, its height kept, so
// nothing moves when it appears. Edit opens the prompt in place; Send forks the chat through the
// turn before it and sends the edited text there (the App's `edit.send`), Escape or Cancel puts the
// bubble back. Edit shows only on a prompt the chat can fork before (`editableTurns`), so it is
// never dead. Resend lives in the menu.
// Fork forks the chat through the prompt's own turn, as its right-click Fork does. The images a
// prompt sent show above its bubble, each opening the image viewer (Leo, 2026-10-13: they vanished
// once sent). A long prompt opens collapsed on its first twenty lines with Show more, and a pasted
// block is the bubble's own text under that fold (PromptText.tsx); Copy still copies the whole prompt. A video
// it sent is its poster and length among them, playing on a click (SentVideoTile.tsx), frames or not.
// A Cloud chat's prompt whose turn has a machine checkpoint taken before it ran adds Back to before
// this turn after Fork (MessageActions.tsx RewindButton): one click puts the machine back there.
import {
  parseAnnotatedPrompt,
  numberedAnnotations,
  rememberSentAnnotations,
  useAnnotationNumberVersion,
  withoutAnnotationsBlock,
  withoutAnnotationsRow,
  withRequest,
} from "../annotations/annotationModel";
import { AnnotationChip } from "../annotations/AnnotationChip";
import {
  Fragment,
  memo,
  useCallback,
  useContext,
  useEffect,
  useEffectEvent,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";
import type { AcpmuxRow, PromptContentPart, PromptImage } from "../model";
import { useT } from "../i18n";
import { imageLabel } from "../imageLabel";
import { liftInlineImages, withoutDataUris } from "../inlineImages";
import { PendingDelivery } from "./PromptDelivery";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { resendsItself, usePendingShown } from "./promptDeliveryModel";
import { ImageIcon, Pencil } from "./icons";
import { Button } from "../../../ui/Button";
import { Tooltip } from "../../../ui/Tooltip";
import { ImageViewerContext } from "./imageViewerContext";
import { useUnsettledHeight } from "./unsettledHeights";
import { useStableImage } from "./imageEntries";
import { PromptText } from "./PromptText";
import { InlinePromptContent, PromptFile } from "./InlinePromptContent";
import { readsAsText } from "./inlinePromptContentModel";
import { recordedPromptParts } from "../inlinePrompt";
import { withoutAttachedFileNotes } from "../attachments";
import { inlineBubbleParts, isStripMedia } from "./promptCollapse";
import { attachmentOnly, imageOriginals, inlineOrder } from "./bubbleParts";
import { Slot } from "../../../slots/Slot";
import { sendTransitionSlot } from "../../../slots/sendTransition";
import { frameTextOf, rowImageNames, withoutFramesNotes, withoutVideoFrames } from "../composer/videoPrompt";
import { useComposerSettings } from "../composerSettings";
import { FileAttachment, type FileAttachmentInfo } from "../FileAttachment";

import { SourceBadge } from "../composer/SourceBadge";
import { useSourceLabel, withSourceLabel } from "../composer/sourceBadgeModel";
import { ForkButton, MessageCopy, MessageTime, PinButton } from "./MessageActions";
import { RowSlots } from "./RowSlots";
import { forkWithFeedback, ROW_ICON } from "./messageActionsModel";
import { TurnActionsContext, type QueuedActions } from "./turnActions";
import { pickedSkillsOf, withSkillDollars, withoutSkillDollars, type SkillCatalog } from "../slashCommands";
import { SkillWordsContext } from "./skillWords";
import { tourBubbleText } from "../repoTour/tourModel";
import { SentVideoTile } from "./SentVideoTile";
import { sentVideoFor, sentVideoOf, sentVideosOf, withoutRepeatedVideos, type SentVideo } from "./sentVideos";
import { recordedFiles, isImageOriginal, linkedImagePath, sentImageSize, withoutFileNotes } from "./userBubbleModel";
import { readLinkedImage } from "../chips/host";
import { useMessageScope } from "../chips/messageScope";
import { useTranscriptReadOnly } from "./readOnly";

/// A waiting steer swaps the hover actions for queue controls until delivery is accepted.
export function UserBubble({
  row: given,
  text: givenText,
  pending,
  sessionId,
}: {
  row: AcpmuxRow;
  text: string;
  pending?: (actions: ReactNode, queued: QueuedActions) => ReactNode;
  sessionId?: string;
}) {
  // A video's frames and note went to the agent only; the bubble draws the video's tile. A Codex skill reads `/name`, not the sent `/$name` (slashCommands.ts withoutSkillDollars), in the bubble, Copy and editor; Retry sends it as it went.
  // Only a skill in the chat's list reads so (skillWords.ts).
  const skills = useContext(SkillWordsContext);
  // A linked file's note ("Attached file: …") went to the agent only too (userBubbleModel.ts).
  // Response annotations went before the words as one block (annotations/annotationModel.ts): the
  // bubble draws the person's words and, over them, the annotations' chip.
  const annotated = useMemo(() => parseAnnotatedPrompt(given.text ?? givenText), [given.text, givenText]);
  useAnnotationNumberVersion();
  useEffect(() => {
    if (annotated?.annotations.length) rememberSentAnnotations(annotated.annotations);
  }, [annotated]);
  const row = useMemo(
    () => shownSkills(withoutFileNotes(withoutVideoFrames(withoutAnnotationsRow(given))), skills),
    [given, skills],
  );
  // Read before the frames go: a video's note and first frame are its tile (sentVideos.ts).
  const videos = useMemo(() => sentVideosOf(given), [given]);
  // A repo tour's prompt reads as its first line; the rest is agent instructions (repoTour/).
  const text = useMemo(
    () =>
      tourBubbleText(givenText) ??
      withoutSkillDollars(
        withoutAttachedFileNotes(
          withoutFramesNotes(
            withoutAnnotationsBlock(givenText),
            frameTextOf(rowImageNames(given)),
            !given.pasted?.length,
          ),
        ),
        skills,
      ),
    [givenText, given, skills],
  );
  const t = useT();
  const { edit, fork, forkSeq, forkAny, promptTurns } = useContext(TurnActionsContext);
  const [editing, setEditing] = useState(false);
  // A prompt still on its way says so in its footer's time slot only (PromptDelivery.tsx).
  const pendingShown = usePendingShown(row.delivery, Boolean(row.steer || row.queued || row.delivery?.queued));
  const through = edit?.seqs.get(row.id);
  // Fork goes through the prompt's own turn, as right-click Fork does, so the new chat keeps it.
  const own = promptTurns?.get(row.id);
  const forkThrough = fork && own !== undefined && (forkAny || own === forkSeq) ? own : undefined;
  // Only a recorded companion relation or an exact retained original path ties a file to an image; an unrelated file after an image stays visible on replay. The ordered bubble skips them by the same rule.
  const originals = imageOriginals(row);
  const recorded = recordedFiles(row.inlineParts, originals);
  let files: FileAttachmentInfo[] | undefined;
  if (recorded?.length) {
    files = [];
    for (let i = 0; i < recorded.length; i += 1) {
      const file = recorded[i]!;
      if (!sentVideoFor(file, videos)) files.push(file);
    }
  } else if (row.retryAttachments) {
    // A video, with or without frames, is its tile (sentVideos.ts), left out below.
    files = [];
    for (let i = 0; i < row.retryAttachments.length; i += 1) {
      const file = row.retryAttachments[i]!;
      if (file.kind !== "link") continue;
      const info: FileAttachmentInfo = {
        ...file,
        size: file.mimeType || file.size > 0 ? file.size : undefined,
      };
      if (!sentVideoFor(info, videos)) files.push(info);
    }
  }
  // Every recorded non-text part is an attachment, including documents, audio and pasted blocks that are not legacy file chips.
  const hasAttachment = Boolean(
    row.images?.length ||
    row.retryAttachments?.length ||
    files?.length ||
    row.inlineParts?.some((part) => part.kind !== "text"),
  );
  // A prompt sent with `data:` image text (before the composer stopped making them) reads each as its name: a bubble never draws base64 (inlineImages.ts, Leo 2026-10-20). Edit opens it without images; Copy copies it as sent.
  const imageName = t("image.viewer");
  const show = useCallback((part: string) => withoutDataUris(part, imageName), [imageName]);
  const orderedParts = useMemo(() => {
    const kept = imageOriginals(row);
    return recordedPromptParts(row)?.filter((part) => !isImageOriginal(part, kept));
  }, [row]);
  // A prompt whose attachments the composer placed draws in recorded order, each where it was put, the last part included (Leo, 2026-11-22: "there should be no problem doing so for inline attachments after send"; each at final size from the first frame, sentImageSize and sentVideoSize). Placed: the pane marked it `placed` (acpmux keeps it; inlinePrompt.ts), or text follows an attachment, which the old shape never has.
  // The old shape (text, pastes, attachments) keeps legacy bands: over the bubble at top, at its end inline (`legacyInBubble`). Attachments with no text draw alone.
  // The row's height estimate reads the same rule (promptCollapse.ts `inlineBubbleParts`).
  const hasInterleaved = orderedParts !== undefined && inlineBubbleParts(orderedParts) !== undefined;
  // An attachment-only inline prompt has no text bubble to host its media. Keep its attachments in the legacy `images` strip, else the estimator reserves a thumbnail row the DOM never draws and the next virtualized row jumps.
  // The estimate reads the same rule (bubbleParts.ts `attachmentOnlyPrompt`).
  const inlineAttachmentOnly = attachmentOnly(orderedParts, text);
  // One place per view (Leo, 2026-11-27: inline was showing "inline + top bar", and "pure inline isn't giving pure inline"): at top, every attachment in the band and none in the bubble; inline, the reverse. Attachments alone draw alone, the same in both.
  const view = useComposerSettings().attachmentView;
  const strip = (view === "strip" && hasInterleaved) || inlineAttachmentOnly;
  // Legacy bands draw `images` and files only when recorded parts do not: an attachment-only row carries both shapes, and drawing both showed every attachment twice.
  const legacyBands = !hasInterleaved && !inlineAttachmentOnly;
  // An attachment-only row whose recorded parts hold fewer images than `images` (one recorded only in the legacy shape beside an inline file) still draws those images.
  let looseImages: PromptImage[] = [];
  if (inlineAttachmentOnly && row.images && row.images.length > 0) {
    let inlineImageIds: Set<string> | undefined;
    let inlineCount = 0;
    if (orderedParts) {
      for (let i = 0; i < orderedParts.length; i += 1) {
        const part = orderedParts[i]!;
        if (part.kind === "image") {
          inlineCount += 1;
          if (!inlineImageIds) inlineImageIds = new Set();
          inlineImageIds.add(part.id);
        }
      }
    }
    if (row.images.length > inlineCount) {
      if (!inlineImageIds) {
        looseImages = row.images;
      } else {
        for (let i = 0; i < row.images.length; i += 1) {
          const image = row.images[i]!;
          if (!inlineImageIds.has(image.id)) looseImages.push(image);
        }
      }
    }
  }
  // The inline view bands nothing: an attachment left in the composer's strip (unmarked, beside placed ones) draws at the bubble's end (bubbleParts.ts `inlineOrder`).
  // A video attached twice is one tile (sentVideos.ts `withoutRepeatedVideos`), as the row's estimate measures it (bubbleParts.ts `bubbleLayout`).
  const stripMedia =
    strip && orderedParts && orderedParts.length > 0
      ? withoutRepeatedVideos(orderedParts.filter(isStripMedia), videos)
      : [];
  // These are bubbleParts.ts `bubbleParts` in the pane's view, which Find and the row's estimate read.
  const shownParts =
    !orderedParts || orderedParts.length === 0
      ? []
      : withoutRepeatedVideos(
          strip
            ? orderedParts.filter((part) => !isStripMedia(part))
            : inlineOrder(orderedParts, inlineBubbleParts(orderedParts) ?? orderedParts),
          videos,
        );
  const renderImage = useCallback((image: PromptImage) => <SentImage image={image} />, []);
  const renderFile = useCallback(
    (part: Exclude<PromptContentPart, { kind: "text" | "image" }>) => {
      const video = sentVideoOf(part, videos);
      if (video)
        return (
          <span className="cv-user__inline-image">
            <SentVideoTile video={video} />
          </span>
        );
      // An image sent as its file's link is its thumbnail (userBubbleModel.ts `linkedImagePath`).
      const path = linkedImagePath(part);
      return path ? (
        <span className="cv-user__inline-image">
          <SentLinkedImage
            name={part.name}
            path={path}
            mimeType={part.mimeType}
            source={part.source}
            chip={<PromptFile part={part} />}
          />
        </span>
      ) : undefined;
    },
    [videos],
  );
  const editable = useMemo(() => (editing ? liftInlineImages(row.text ?? text).text : ""), [editing, row.text, text]);
  // An open editor survives chat changes (reconnect, a turn starting), keeping the draft; Send waits until the prompt can be forked before again. A failed resend (fork refused, reader opened another chat) keeps the draft open too.
  if (editing) {
    return (
      <PromptEditor
        initial={editable}
        canSend={edit !== undefined && through !== undefined}
        onCancel={() => setEditing(false)}
        onSend={async (value) => {
          if (!edit || through === undefined) return;
          // Skills go as `/$name` again, a named skill keeping its name where a command shares it, and skills added in the editor too.
          // A prompt that went with response annotations goes again with them (annotationModel.ts).
          const sent = withRequest(
            given.text ?? givenText,
            withSkillDollars(value, skills, pickedSkillsOf(given.text ?? givenText, skills)),
          );
          if (await edit.send(row.id, through, sent)) setEditing(false);
        }}
      />
    );
  }
  // An answered prompt of an agent that forks only from its latest reply keeps the control and says why, rather than showing it on the latest prompt alone (Leo, 2026-11-11: "why are only some chats forkable").
  const forkButton =
    forkThrough !== undefined ? (
      <ForkButton throughSeq={forkThrough} onFork={() => forkWithFeedback(forkThrough, () => fork!(forkThrough))} />
    ) : fork && own !== undefined ? (
      <ForkButton onFork={() => undefined} unavailable={t("turn.forkLatestOnly")} />
    ) : null;
  // A prompt whose turn has not ended yet gets Edit and Fork when it ends (editPrompt.ts: both read
  // the turn summary after it). Until then they draw dimmed in their places and say why, so the row
  // never widens and Copy never jumps left as the turn ends (snappy-bench `compaction`: a `/compact`
  // turn ends within its watch), and the row's last glyph still ends on the bubble's edge. Their
  // places were invisible boxes before, which left the shown age and Copy two buttons short of the
  // bubble's edge under every prompt of a running turn (https://github.com/manaflow-ai/cmux/issues/74115).
  const awaitsTurn = own === undefined && !row.failed && !row.queued;
  const keepsEdit =
    awaitsTurn && through === undefined && edit !== undefined && row.steer === undefined && Boolean(row.text);
  const keepsFork = awaitsTurn && forkButton === null && fork !== undefined;
  // No text means no bubble: an images-only prompt is its images (an empty glass bubble read as a lost message; Leo 2026-10-21).
  const hasBubble = strip ? shownParts.some(readsAsText) : hasInterleaved || Boolean(text.trim());
  const showsLegacyImages = legacyBands && (Boolean(row.images?.length) || videos.length > 0);
  const showsLegacyFiles = legacyBands && Boolean(files?.length);
  // A prompt held while its agent starts keeps the footer too (time and Copy), so nothing moves
  // once it goes (Leo, 2026-11-01: "then the stupid bad layout shift"). An annotation-only prompt
  // keeps its footer too (both while queued and once landed).
  const footer =
    (!row.failed || resendsItself(row.delivery)) &&
    Boolean(text || hasAttachment || annotated?.annotations.length || pending);
  // A prompt with no recorded place for its attachments (sent before placing, or from a composer in
  // the strip view) draws them at the end of its bubble in the inline view, never in a band over it.
  const legacyInBubble = view === "inline" && legacyBands && hasBubble;
  const legacyAttachments = (
    <>
      {showsLegacyImages && (
        <SentImages
          images={row.images ?? []}
          className={legacyInBubble ? "cv-user__images--in-bubble" : undefined}
          leading={videos.length > 0 ? <SentVideoTiles videos={videos} /> : null}
        />
      )}
      {showsLegacyFiles && (
        <div className={legacyInBubble ? "cv-user__files cv-user__files--in-bubble" : "cv-user__files"}>
          {files!.map((file, index) => {
            // An image sent as its file's link is its thumbnail (userBubbleModel.ts `linkedImagePath`).
            const path = linkedImagePath(file);
            return path ? (
              <SentLinkedImage
                key={index}
                name={file.name}
                path={path}
                mimeType={file.mimeType}
                source={file.source}
                chip={<FileAttachment file={file} />}
              />
            ) : (
              <FileAttachment key={index} file={file} />
            );
          })}
        </div>
      )}
    </>
  );
  return (
    <>
      {annotated?.annotations.length ? (
        <div className="cv-user__annotations">
          <AnnotationChip annotations={numberedAnnotations(annotated.annotations, sessionId, false)} readOnly />
        </div>
      ) : null}
      {!legacyInBubble && legacyAttachments}
      {looseImages.length > 0 && <SentImages images={looseImages} />}
      {stripMedia.length > 0 && (
        <div className="cv-user__files cv-user__inline-strip" data-inline-attachment-strip="true">
          {stripMedia.map((part, index) =>
            part.kind === "image" ? (
              <span key={`${part.attachmentId ?? part.id}-${index}`} className="cv-user__inline-image">
                {renderImage(part)}
              </span>
            ) : (
              <Fragment key={`${part.kind}-${part.id ?? part.name}-${index}`}>
                {renderFile(part) ?? <PromptFile part={part} />}
              </Fragment>
            ),
          )}
        </div>
      )}
      {/* `data-actions-pending`: the body holds the pending footer (conversation.css styles the
          bubble beside it from this, not from a `:has()` Chromium checks on every insert). */}
      <div className="cv-user__body" data-actions-pending={(footer && pendingShown) || undefined}>
        {hasBubble ? (
          // The bubble is the theme slot `chat.sendTransition` (slots/sendTransition); its default draws the glass div this row drew before.
          <Slot
            slot={sendTransitionSlot}
            props={{
              children: hasInterleaved ? (
                <InlinePromptContent
                  rowId={row.id}
                  messageAt={row.at}
                  parts={shownParts}
                  show={show}
                  renderImage={renderImage}
                  renderFile={renderFile}
                />
              ) : legacyInBubble ? (
                <>
                  <PromptText rowId={row.id} messageAt={row.at} text={text} pasted={row.pasted} show={show} />
                  {legacyAttachments}
                </>
              ) : (
                <PromptText rowId={row.id} messageAt={row.at} text={text} pasted={row.pasted} show={show} />
              ),
            }}
          />
        ) : null}
        {footer && (
          <UserFooter
            className={"cv-user__actions" + (pendingShown ? " cv-user__actions--pending" : "")}
            pending={
              pending &&
              ((actions) =>
                pending(actions, {
                  fork: forkButton,
                }))
            }
          >
            {/* The footer fills RowFrame's slots (RowSlots.tsx): the age or the delivery note is its
                meta, and the buttons sit in the end slot, so on a prompt still on its way (its note
                under the bubble's text) Copy keeps the row's right edge at every text length, as on
                a landed one (doc rule 10). */}
            <RowSlots
              className="cv-message-footer-row"
              meta={
                pendingShown && row.delivery ? (
                  <PendingDelivery delivery={row.delivery} />
                ) : (
                  <MessageTime at={row.at} className="cv-user__time" />
                )
              }
              actions={
                <>
                  <MessageCopy text={row.text ?? text} />
                  {through !== undefined && (
                    <button
                      type="button"
                      className="cv-iconbtn cv-iconbtn--compact"
                      aria-label={t("message.edit")}
                      title={t("message.edit")}
                      onClick={() => setEditing(true)}
                    >
                      <Pencil size={ROW_ICON} />
                    </button>
                  )}
                  {keepsEdit && <UnavailableEdit reason={t("turn.afterTurnEnds")} />}
                  {forkButton}
                  {keepsFork && <ForkButton onFork={() => undefined} unavailable={t("turn.afterTurnEnds")} />}
                  <PinButton rowId={row.id} bookmark />
                </>
              }
            />
          </UserFooter>
        )}
      </div>
    </>
  );
}

/// `row` with prompt and placed text parts as the bubble reads them (`withoutSkillDollars`); `row` itself when no Codex skill is named.
function shownSkills(row: AcpmuxRow, skills: SkillCatalog): AcpmuxRow {
  const sent = [row.text, ...(row.inlineParts ?? []).map((part) => (part.kind === "text" ? part.text : ""))];
  if (!sent.some((text) => text?.includes("/$"))) return row;
  return {
    ...row,
    ...(row.text !== undefined && { text: withoutSkillDollars(row.text, skills) }),
    ...(row.inlineParts && {
      inlineParts: row.inlineParts.map((part) =>
        part.kind === "text" ? { ...part, text: withoutSkillDollars(part.text, skills) } : part,
      ),
    }),
  };
}

/// Edit before it can be used: the Edit button's box and glyph, dimmed, its tooltip saying why
/// (`reason`, ui/Tooltip), as ForkButton's `unavailable` draws Fork. Nothing happens on a click.
function UnavailableEdit({ reason }: { reason: string }) {
  const t = useT();
  return (
    <Tooltip label={reason}>
      <Button
        bare
        type="button"
        className="cv-iconbtn cv-iconbtn--compact cv-message-edit"
        aria-label={`${t("message.edit")}: ${reason}`}
        aria-disabled="true"
        data-edit-state="unavailable"
      >
        <Pencil size={ROW_ICON} />
      </Button>
    </Tooltip>
  );
}

function UserFooter({
  className,
  pending,
  children,
}: {
  className: string;
  pending?: (actions: ReactNode) => ReactNode;
  children: ReactNode;
}) {
  return <div className={className}>{pending ? pending(children) : children}</div>;
}

/// A prompt's images, each opening the viewer; IncomingMessageCard shows another agent's.
/// `leading` goes first in the row: the prompt's videos (SentVideoTile.tsx).
export const SentImages = memo(function SentImages({
  images,
  className,
  leading,
}: {
  images: readonly PromptImage[];
  className?: string;
  leading?: ReactNode;
}) {
  return (
    <div className={className ? `cv-user__images ${className}` : "cv-user__images"}>
      {leading}
      {images.map((image) => (
        <SentImage key={image.attachmentId ?? image.id} image={image} />
      ))}
    </div>
  );
});

/// A prompt's videos, each in its own shape under a sent image's rule (userBubbleModel.ts `sentVideoSize`).
export function SentVideoTiles({ videos }: { videos: readonly SentVideo[] }) {
  return videos.map((video) => <SentVideoTile key={`${video.name}\n${video.path}`} video={video} />);
}

/// One sent image, read from acpmux by id (conversation/imageEntries.ts keeps it, so remounts draw the same <img> at once). Its slot has the thumbnail's shape from the first frame when the size is known, and says "Couldn't load image" when it cannot be drawn. A read that failed after retries, or went unanswered past IMAGE_READ_MS (imageEntries.ts), shows Retry, never a endless spinner. An image acpmux no longer has shows nothing. Fades in on first draw only.
export const SentImage = memo(function SentImage({
  image,
  read,
  fallback = null,
  path,
}: {
  image: PromptImage;
  path?: string;
  /// Reads the image by id (a dataURL) when acpmux does not keep it (`SentLinkedImage`).
  read?: (id: string) => Promise<string | undefined>;
  /// What draws when the image cannot be read or decoded; nothing by default.
  fallback?: ReactNode;
}) {
  const t = useT();
  const { promptImage } = useContext(TurnActionsContext);
  const openImage = useContext(ImageViewerContext);
  // Bytes the row holds (this pane's own send) draw at once; acpmux cannot read a composer id.
  const shown = useStableImage(image.src ? { src: image.src } : { id: image.id, read: read ?? promptImage }, image);
  const unsizedPending =
    (shown.width === undefined || shown.height === undefined) &&
    shown.src === undefined &&
    shown.status !== "missing" &&
    shown.status !== "failed";
  useUnsettledHeight(unsizedPending);
  const [failed, setFailed] = useState<string>();
  // The source app, at the thumbnail's top-right corner (composer/SourceBadge.tsx).
  const from = useSourceLabel(image.source);
  if (shown.status === "missing") return <>{fallback}</>;
  const { width, height } = sentImageSize(shown);
  // Its shape, at most `width` wide: in a narrow chat the bubble's width scales it down whole (conversation.css).
  // `height: auto` stays in the style: the <img> `height` attribute must never set height beside this width, or it stretches (https://github.com/manaflow-ai/cmux/issues/59858).
  const shape = { width, height: "auto", aspectRatio: `${width} / ${height}` };
  // The failed slot keeps the known shape, so the row does not reflow.
  const broken = shown.status === "failed" || (shown.src !== undefined && failed === shown.src);
  if (broken && fallback !== null) return <>{fallback}</>;
  if (broken)
    return (
      <span className="cv-user__image-failed" style={shape}>
        <ImageIcon size={16} />
        <span>{t("image.failed")}</span>
        {/* Only a read can work a second time; bytes that do not decode never will. */}
        {shown.status === "failed" && (
          <button
            type="button"
            className="cv-user__image-retry"
            aria-label={t("composer.retryAttachment")}
            onClick={shown.retry}
          >
            {t("composer.retryAttachment")}
          </button>
        )}
      </span>
    );
  // Keep the row slot while the host reads the attachment, else the band appears late and pushes the prompt and rows below down a frame.
  // The box a send from the latest row lands its chip's copy on (sendMorph.ts): the badge's box if it names a source, else the thumbnail.
  const key = image.source ? undefined : image.id;
  if (shown.src === undefined)
    return (
      <span
        className="cv-user__image-placeholder"
        aria-hidden="true"
        data-send-key={key}
        style={{ ...shape, flexBasis: width }}
      />
    );
  const src = shown.src;
  // A pasted image's name is WebKit's "image.png": name it by size instead (imageLabel.ts).
  const label = imageLabel(t, { name: image.name, width: shown.width, height: shown.height });
  const thumbnail = (
    <img
      className={shown.fresh ? "cv-user__image cv-enter" : "cv-user__image"}
      data-send-key={key}
      src={src}
      alt={label}
      // Decoded ahead (imageEntries.ts): paints with its mounting frame, no blank frame.
      decoding={shown.decoded ? "sync" : "async"}
      width={shown.width}
      height={shown.height}
      style={shape}
      onError={() => setFailed(src)}
      onLoad={(event) => {
        // An image decoding to no pixels draws nothing: it failed too.
        if (!event.currentTarget.naturalWidth || !event.currentTarget.naturalHeight) setFailed(src);
        else shown.onLoad(event);
      }}
    />
  );
  const opened = openImage ? (
    <button
      type="button"
      // Its own class, not its band's: an image sent as a file link draws in the file band (`cv-user__files`), where no band rule reaches it (conversation.css).
      className="cv-user__image-open"
      draggable
      /* tooltip-allow: an image thumbnail shows no name */ title={withSourceLabel(label, from)}
      aria-label={label || t("image.view")}
      onClick={() => {
        if (path && shown.thumbnail) {
          void readLinkedImage(path).then((full) => openImage(full ?? src, label, path));
        } else openImage(src, label, path);
      }}
    >
      {thumbnail}
    </button>
  ) : (
    thumbnail
  );
  if (!image.source) return opened;
  return (
    <span className="cv-user__sourced" data-send-key={image.id}>
      {opened}
      <SourceBadge source={image.source} />
    </span>
  );
});

/// An image a prompt sent as its file's link (userBubbleModel.ts `linkedImagePath`), read from its file by the host (`image.load`) into a sent image's thumbnail. One the host cannot read (another machine's chat, read-only transcript, file gone) is its file chip, never a nameless "0 byte" one.
function SentLinkedImage({
  name,
  path,
  mimeType,
  source,
  chip,
}: {
  name: string;
  path: string;
  mimeType?: string;
  source?: PromptImage["source"];
  chip: ReactNode;
}) {
  const scope = useMessageScope();
  const readOnly = useTranscriptReadOnly();
  const read = useCallback(() => readLinkedImage(path), [path]);
  if (scope?.host !== undefined || readOnly) return <>{chip}</>;
  return (
    <SentImage
      image={{ id: `file:${path}`, mimeType: mimeType || "image/png", name, ...(source ? { source } : {}) }}
      read={read}
      path={path}
      fallback={chip}
    />
  );
}

/// A prompt open for typing: Enter sends, Shift-Enter breaks the line, Escape cancels. Used by edit and resend, and a message card's Reply (IncomingMessageCard.tsx) under `label`, keeping its draft via `onChange`; a redraw after scrolling back leaves focus alone (`autoFocus` false).
function runPromptSend(onSend: (text: string) => Promise<void>, value: string): Promise<void> {
  try {
    return Promise.resolve(onSend(value)).catch(() => undefined);
  } catch {
    return Promise.resolve();
  }
}

export function PromptEditor({
  initial,
  canSend,
  label,
  autoFocus = true,
  onChange,
  onCancel,
  onSend,
}: {
  initial: string;
  canSend: boolean;
  label?: string;
  autoFocus?: boolean;
  onChange?(text: string): void;
  onCancel(): void;
  onSend(text: string): Promise<void>;
}) {
  const t = useT();
  const [value, setValue] = useState(initial);
  const [sending, setSending] = useState(false);
  const mounted = useRef(true);
  const sendingRef = useRef(false);
  const field = useRef<HTMLTextAreaElement>(null);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      sendingRef.current = false;
    };
  }, []);
  // Opened to type: caret at the end, field as tall as the prompt. Focused once, when it opens:
  // `autoFocus` is read then, never a reason to focus again.
  const focusOnOpen = useEffectEvent(() => {
    const element = field.current;
    if (!element || !autoFocus) return;
    element.focus();
    element.setSelectionRange(element.value.length, element.value.length);
  });
  useLayoutEffect(() => focusOnOpen(), []);
  useLayoutEffect(() => {
    const element = field.current;
    if (!element) return;
    const doc = element.ownerDocument;
    const sizeField = () => {
      const current = field.current;
      if (!current || isPageHidden(doc)) return false;
      current.style.height = "auto";
      current.style.height = `${current.scrollHeight}px`;
      return true;
    };
    if (sizeField()) return;
    let done = false;
    let stop = () => {};
    const replay = () => {
      if (done || isPageHidden(doc)) return;
      done = true;
      stop();
      sizeField();
    };
    stop = onPageVisibilityChange((hidden) => {
      if (!hidden) replay();
    }, doc);
    if (!isPageHidden(doc)) replay();
    return () => {
      done = true;
      stop();
    };
  }, [value]);
  const ready = canSend && !sending && value.trim() !== "";
  const send = () => {
    if (!ready || sendingRef.current) return;
    sendingRef.current = true;
    setSending(true);
    void runPromptSend(onSend, value).then(() => {
      sendingRef.current = false;
      if (mounted.current) setSending(false);
    });
  };
  return (
    <div className="ui-glass cv-user__edit">
      <textarea
        ref={field}
        className="cv-user__edit-field selectable"
        aria-label={label ?? t("message.editLabel")}
        value={value}
        rows={1}
        onChange={(event) => {
          setValue(event.target.value);
          onChange?.(event.target.value);
        }}
        // ui-allow: the editor's own Enter (send) and Escape (cancel), as the composer's
        onKeyDown={(event) => {
          // WebKit may end an IME composition before Enter's keydown, which then says only 229.
          if (event.nativeEvent.isComposing || event.keyCode === 229) return;
          if (event.metaKey || event.ctrlKey || event.altKey) return;
          if (event.key === "Escape" && !event.shiftKey) {
            event.preventDefault();
            event.stopPropagation();
            onCancel();
          } else if (event.key === "Enter" && !event.shiftKey) {
            event.preventDefault();
            event.stopPropagation();
            send();
          }
        }}
      />
      <div className="cv-user__edit-actions">
        <button type="button" className="cv-user__edit-button" onClick={onCancel}>
          {t("message.editCancel")}
        </button>
        <button
          type="button"
          className="cv-user__edit-button cv-user__edit-button--send"
          aria-label={t("message.editSend")}
          disabled={!ready}
          onClick={send}
        >
          {t("message.editSend")}
        </button>
      </div>
    </div>
  );
}
