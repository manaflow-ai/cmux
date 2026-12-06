// A switch onto another harness's model, where a fork's "Forked from <chat>" line would be (direct.ts
// `forked`): one quiet line, the swap mark, then each side's agent mark, harness and model, from → to. The
// person switched models in their chat; "Forked from" and "starts from the chat's transcript" named
// the mechanism. The row's `text` keeps the words, so Find and Copy read them.
import { use } from "react";
import { AgentMark } from "../../shared/AgentMark";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import type { ModelSwitch, ModelSwitchSide } from "../model";
import { ModelSwitchCatalog, modelSwitchSideName } from "../modelSwitch";
import "./ModelSwitchLine.css";

function Side({ side }: { side: ModelSwitchSide }) {
  return (
    <span className="cv-model-switch__side">
      <AgentMark agent={side.harness} size={14} />
      <span className="cv-model-switch__name">{modelSwitchSideName(side, use(ModelSwitchCatalog))}</span>
    </span>
  );
}

export function ModelSwitchLine({ change, text }: { change: ModelSwitch; text?: string }) {
  const t = useT();
  return (
    <div className="cv-tools">
      <div className="cv-tool cv-notice cv-model-switch" role="note" aria-label={text}>
        <span className="cv-tool__icon">
          <Icon name="agent.switch" size={14} />
        </span>
        <span className="cv-tool__text cv-model-switch__text" aria-hidden="true">
          <span className="cv-model-switch__label">{t("notice.switchedModels")}</span>
          <Side side={change.from} />
          <span className="cv-model-switch__arrow">
            <Icon name="nav.forward" size={12} />
          </span>
          <Side side={change.to} />
        </span>
      </div>
    </div>
  );
}
