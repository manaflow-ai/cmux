// l10n-allow-file: gallery fixtures (sample text and comments), not shipped UI.
// The annotation overlay every surface shares (chat replies, the markdown viewer, the diff viewer):
// a numbered marker on each annotation, and the comment editor over the annotated words.
import { useRef, useState } from "react";
import { componentEntry } from "../gallery/format";
import {
  AnnotationOverlay,
  type AnnotationLabels,
  type AnnotationOverlayStore,
  type AnnotationSurface,
  type OverlayAnnotation,
  type OverlayCandidate,
  type OverlayEditing,
} from "./AnnotationOverlay";

type Sample = {
  id: string;
  annotation?: string;
  number?: number;
  word: string;
  attachments?: OverlayAnnotation["attachments"];
};
type Props = {
  editing?: "create" | "edit";
  comment?: string;
  scroll?: boolean;
  above?: boolean;
  file?: "refused" | "video";
};

const LABELS: AnnotationLabels = {
  addToChat: "Add to chat",
  marker: (number) => `Annotation ${number}`,
  note: "Comment",
  placeholder: "Add a comment",
  send: "Send now",
  comment: "Add comment",
  add: "Add",
  delete: "Delete",
  cancel: "Cancel",
  save: "Save",
  attach: "Attach",
};

// Replies above the annotated one, so a scrolling variant has content to scroll through.
const EARLIER = [
  "Uploads go out in chunks, and each chunk is checked as it lands.",
  "A chunk that fails is sent again before the next one starts.",
];

const TEXT =
  "Retry uploads three times, then give up and show the error. The client reads the limit from its config, so a slow network can raise it without a new build.";

const POSTER =
  "data:image/svg+xml;base64," +
  btoa(
    '<svg xmlns="http://www.w3.org/2000/svg" width="96" height="64"><rect width="96" height="64" fill="#3b5b8c"/><circle cx="48" cy="32" r="14" fill="#fff" fill-opacity=".85"/><path d="M43 24l14 8-14 8z" fill="#3b5b8c"/></svg>',
  );
const MOVIE = "Screen Recording 2026-12-15 at 9.17.56 PM.mov";

function OverlayStage({ editing, comment, scroll, above, file }: Props) {
  const root = useRef<HTMLParagraphElement>(null);
  const scroller = useRef<HTMLDivElement>(null);
  const [samples, setSamples] = useState<Sample[]>([
    { id: "a1", word: "three times", number: 1, annotation: "Take this from config." },
    {
      id: "a2",
      word: "without a new build",
      number: 2,
      annotation: comment,
      ...(file === "video"
        ? { attachments: [{ id: "f1", name: MOVIE, kind: "link", mimeType: "video/quicktime", poster: POSTER }] }
        : {}),
    },
  ]);
  const [open, setOpen] = useState<OverlayEditing | undefined>(
    editing ? { id: above ? "a1" : "a2", mode: editing } : undefined,
  );
  const surface: AnnotationSurface<Sample, OverlayCandidate> = {
    candidate: () => undefined,
    range: (doc, sample) => {
      const text = root.current?.firstChild;
      const at = TEXT.indexOf(sample.word);
      if (!text || at < 0) return undefined;
      const range = doc.createRange();
      range.setStart(text, at);
      range.setEnd(text, at + sample.word.length);
      return range;
    },
    clip: (doc) => ({ top: 0, bottom: doc.defaultView?.innerHeight ?? 0 }),
    bounds: (doc) => ({ left: 0, right: doc.defaultView?.innerWidth ?? 0 }),
    watched: () => ({ root: root.current }),
    scroller: () => (scroll ? scroller.current : undefined),
    keeps: () => true,
  };
  const store: AnnotationOverlayStore<Sample, OverlayCandidate> = {
    draft: { annotations: samples, editing: open },
    add: () => undefined,
    setComment: (id, text) =>
      setSamples((list) => list.map((item) => (item.id === id ? { ...item, annotation: text } : item))),
    remove: (id) => setSamples((list) => list.filter((item) => item.id !== id)),
    open: setOpen,
    focus: () => undefined,
    ...(file
      ? {
          attach: async () =>
            file === "refused"
              ? `${MOVIE} is not a file type the comment box can read, so it was not attached.`
              : undefined,
        }
      : {}),
  };
  return (
    <div
      ref={scroller}
      data-annotation-scroller=""
      style={{
        display: "flex",
        flexDirection: "column",
        justifyContent: scroll || above ? "flex-start" : "flex-end",
        overflowY: scroll ? "auto" : undefined,
        boxSizing: "border-box",
        height: scroll ? "100vh" : "100%",
        // `above`: the first line starts 88px down (32 padding + 56 margin), room for the editor over it.
        padding: "32px",
        font: "var(--text-content)/var(--text-content--line-height) -apple-system, sans-serif",
        color: "var(--agent-text)",
      }}
    >
      {scroll
        ? EARLIER.map((line) => (
            <p key={line} style={{ margin: "0 0 16px", maxWidth: 520, flexShrink: 0 }}>
              {line}
            </p>
          ))
        : null}
      <p ref={root} style={{ margin: above ? "56px 0 0" : 0, maxWidth: 520, flexShrink: 0 }}>
        {TEXT}
      </p>
      {scroll ? <div style={{ height: 520, flexShrink: 0 }} /> : null}
      <AnnotationOverlay enabled surface={surface} store={store} labels={LABELS} />
    </div>
  );
}

export default componentEntry<Props>({
  id: "annotations.overlay",
  title: "Annotations: markers and the comment editor",
  area: "Agent chat",
  height: 320,
  widths: { normal: 640 },
  covers: ["annotations/AnnotationOverlay.tsx"],
  load: async () => OverlayStage,
  variants: {
    markers: {
      props: {},
      note: "Two annotations: a numbered marker at the end of each one's words.",
    },
    "editor-new": {
      props: { editing: "create" },
      note: "A new annotation: the editor over its words, the words marked. Return adds it, Command-Return sends it now.",
    },
    "editor-edit": {
      props: { editing: "edit", comment: "Say which config key." },
      note: "An annotation opened again: Delete, Cancel and Save under its comment.",
    },
    "editor-scroll": {
      props: { editing: "create", comment: "Follows the words.", scroll: true },
      note: "The comment editor open in a scrolling reply list: scroll it (the capture sets scrollTop) and the marker and the editor stay on their words.",
    },
    "video-refused": {
      props: { editing: "create", comment: "Refusal wraps.", file: "refused" },
      note: "A refused file: the reason wraps under the field instead of clipping at the editor's edge (the capture picks a .mov).",
    },
    "video-attached": {
      props: { editing: "create", comment: "A recording, attached.", file: "video" },
      note: "A video on the comment: its poster as the thumbnail.",
    },
    "editor-above": {
      props: { editing: "create", comment: "Take it from config.", above: true },
      note: "Free space above the words: the comment editor sits 8 px above the marked words, as designed.",
    },
  },
});
