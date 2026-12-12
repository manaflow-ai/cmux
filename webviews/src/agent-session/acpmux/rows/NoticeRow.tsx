import { memo } from "react";
import { ForkedFromLine } from "../conversation/ForkedFromLine";
import { ModelSwitchLine } from "../conversation/ModelSwitchLine";
import { type RowProps } from "./rowProps";

export const NoticeRow = memo(
  function NoticeRow({ row }: RowProps) {
    // A switch onto another harness's model: from which model to which.
    if (row.modelSwitch) return <ModelSwitchLine change={row.modelSwitch} {...(row.text ? { text: row.text } : {})} />;
    // A fork's "Forked from <chat>" line links the chat it came from (#50086).
    if (row.forkedFrom && row.text) return <ForkedFromLine text={row.text} forkedFrom={row.forkedFrom} />;
    // One quiet line on the shared row metric (conversation.css `.cv-tools`), as every status line is.
    return (
      <div className="cv-tools">
        <div className="cv-tool cv-notice">
          <span className="cv-tool__text">{row.text}</span>
        </div>
      </div>
    );
  },
  (a, b) => a.row.id === b.row.id && a.row.version === b.row.version,
);
