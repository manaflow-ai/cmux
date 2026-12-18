// "Annotation N" in a reply: the agent's `:cmux-annotation{index="N" id="ID"}` for an annotation the
// person sent (annotationModel.ts). Hovering it shows the selected text and the comment; a click goes
// to the text when the transcript still draws it, else opens the card.
import { useContext, useEffect, useState } from "react";
import { Button } from "../../../ui/Button";
import { useT } from "../i18n";
import { markAnnotationAnswered, sentAnnotation, useSentAnnotationsVersion } from "./annotationModel";
import { ReplyNumbers } from "./ReplyAnnotations";
import { AnnotationList } from "./AnnotationChip";
import { useKeptHover } from "./useKeptHover";
import { revealAnnotation } from "./annotationActions";
import "../../../annotations/annotations.css";

export function AnnotationRef({ index, id }: { index: number; id?: string }) {
  const t = useT();
  const [anchor, setAnchor] = useState<HTMLElement | null>(null);
  const { open, setOpen, show, hideSoon, keep, card } = useKeptHover(anchor);
  useSentAnnotationsVersion();
  const annotation = sentAnnotation(index, id);
  useEffect(() => {
    if (annotation) markAnnotationAnswered(index, id);
  }, [annotation, id, index]);
  const numbers = useContext(ReplyNumbers);
  const number = id ? (numbers?.get(id) ?? index) : index;
  const label = t("annotation.label", { number });
  return (
    <>
      <Button
        bare
        ref={setAnchor}
        className="cv-annotation-ref"
        aria-label={annotation ? t("annotation.refLabel", { number, text: annotation.text }) : label}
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
          cardRef={card}
          annotations={[annotation]}
          start={number}
          below
          editable={false}
          onEnter={show}
          onLeave={hideSoon}
          onKeep={keep}
          onGo={(item) => revealAnnotation(item)}
          onEdit={() => {}}
          onDelete={() => {}}
        />
      ) : null}
    </>
  );
}
