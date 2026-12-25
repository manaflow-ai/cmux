import { useT } from "../i18n";
import { UrlChip } from "../chips/LinkChips";
import { Clock } from "./icons";

export function ScheduledTasksLink() {
  const t = useT();
  return (
    <UrlChip href="https://chatgpt.com/scheduled" icon={<Clock size={14} className="cv-chip__icon" />}>
      ChatGPT · {t("customizeBar.part.automations")}
    </UrlChip>
  );
}
