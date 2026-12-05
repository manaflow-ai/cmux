// "Annotation N" in a reply: the agent's `:cmux-annotation{index="N" id="ID"}` for an annotation the
// person sent (annotationModel.ts). Hovering it shows the selected text and the comment; a click goes
// to the text when the transcript still draws it, else opens the card.
import { useEffect, useRef, useState } from "react";
import { Button } from "../../../ui/Button";
import { useT } from "../i18n";
import { sentAnnotation, useSentAnnotationsVersion } from "./annotationModel";
import { AnnotationList } from "./AnnotationChip";
import { revealAnnotation } from "./annotationActions";
import "../../../annotations/annotations.css";

const CLOSE_DELAY_MS = 100;

export function AnnotationRef({ index, id }: { index: number; id?: string }) {
  const t = useT();
  const [anchor, setAnchor] = useState<HTMLElement | null>(null);
  const [open, setOpen] = useState(false);
  const timer = useRef<ReturnType<typeof setTimeout>>(undefined);
  useEffect(() => () => clearTimeout(timer.current), []);
  useSentAnnotationsVersion();
  const annotation = sentAnnotation(index, id);
  const label = t("annotation.label", { number: index });
  const show = () => {
    clearTimeout(timer.current);
    setOpen(true);
  };
  const hideSoon = () => {
    clearTimeout(timer.current);
    timer.current = setTimeout(() => setOpen(false), CLOSE_DELAY_MS);
  };
  return (
    <>
      <Button
        bare
        ref={setAnchor}
        className="cv-annotation-ref"
        aria-label={annotation ? t("annotation.refLabel", { number: index, text: annotation.text }) : label}
        onPointerEnter={annotation ? show : undefined}
        onPointerLeave={annotation ? hideSoon : undefined}
        onClick={() => {
          if (!annotation) return;
          if (!revealAnnotation(annotation)) setOpen((current) => !current);
        }}
      >
        {label}
      </Button>
      {open && annotation && anchor ? (
        <AnnotationList
          anchor={anchor}
          annotations={[annotation]}
          start={index}
          below
          editable={false}
          onEnter={show}
          onLeave={hideSoon}
          onGo={(item) => revealAnnotation(item)}
          onEdit={() => {}}
          onDelete={() => {}}
        />
      ) : null}
    </>
  );
}
