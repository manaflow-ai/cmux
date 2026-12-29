import { memo, useEffect, useState } from "react";
import { lazyChunk } from "../../../lazyChunk";
import { type RowProps } from "./rowProps";

type QuestionCardModule = typeof import("../question/QuestionCard");
let questionCardModule: QuestionCardModule | undefined;
let questionCardLoad: Promise<QuestionCardModule> | undefined;

/** Fetches the interactive question card chunk once. */
const loadQuestionCard = lazyChunk((): Promise<QuestionCardModule> => {
  if (!questionCardLoad) {
    questionCardLoad = import("../question/QuestionCard").then(
      (module) => (questionCardModule = module),
      (error: unknown) => {
        questionCardLoad = undefined;
        throw error;
      },
    );
  }
  return questionCardLoad;
});

/// A decided question's record (question/record.ts): the card's own answered or cancelled form,
/// which answers nothing.
export const QuestionRecordRow = memo(
  function QuestionRecordRow({ row }: RowProps) {
    const [cardModule, setCardModule] = useState(questionCardModule);
    useEffect(() => {
      if (cardModule || !row.question) return;
      let live = true;
      void loadQuestionCard().then(
        (loaded) => live && setCardModule(() => loaded),
        () => undefined,
      );
      return () => {
        live = false;
      };
    }, [cardModule, row.question]);
    const Card = cardModule?.QuestionCard;
    return row.question && Card ? <Card question={row.question} onReply={ignoreReply} /> : null;
  },
  (a, b) => a.row.id === b.row.id && a.row.version === b.row.version,
);

const ignoreReply = () => {};
