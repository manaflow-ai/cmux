import { MenuGroup, MenuItem, MenuRadioGroup, MenuRadioItem } from "../../../ui/Menu";
import { CLOUD_PLANS, cloudSizeWords, isCloudSize, type CloudPlanId, type CloudPlanView } from "../cloudPlans";
import { LockIcon } from "../GitHubIcons";
import { useT } from "../i18n";
import { cloudSizeRows, cloudSizeShort } from "./cloudOptionsModel";
import type { CloudOptionsSectionProps } from "./types";

const DEFAULT = "";

/// The machine a Cloud start takes: Default (Settings > Cloud > Default Machine Size, the host applies it) or a
/// ladder size. Sizes past the plan's largest (`cloudMachine.list` `plan.max_size`), or every size with no Cloud plan,
/// are disabled with a lock and say which plan includes them; the section ends with that plan's Upgrade, which opens its checkout (`cloud.plan.subscribe`).
export function MachineSizeSection({
  value,
  onChange,
  disabled,
  plan,
  onUpgrade,
}: CloudOptionsSectionProps & { plan: CloudPlanView; onUpgrade(plan: CloudPlanId): void }) {
  const t = useT();
  const rows = cloudSizeRows(plan);
  const picked =
    isCloudSize(value.size) && rows.some((row) => row.size === value.size && !row.locked) ? value.size : DEFAULT;
  const upgrade = rows.find((row) => row.locked && row.upgradePlan)?.upgradePlan;
  return (
    <MenuGroup label={t("cloudOptions.size")}>
      <MenuRadioGroup
        value={picked}
        onValueChange={(size) => {
          if (disabled) return;
          if (size === DEFAULT) onChange({ size: undefined });
          else if (rows.some((row) => row.size === size && !row.locked)) onChange({ size });
        }}
      >
        <MenuRadioItem value={DEFAULT} disabled={disabled}>
          <span className="acpmux-menu-text">
            <span className="acpmux-menu-label">{t("cloudOptions.sizeDefault")}</span>
            <span className="acpmux-menu-description">{t("cloudOptions.sizeDefaultDetail")}</span>
          </span>
        </MenuRadioItem>
        {/* visible-only-ok: fixed 5-item cloud size ladder (sm..2xl) */}
        {rows.map((row) => (
          <MenuRadioItem
            key={row.size}
            value={row.size}
            disabled={disabled || row.locked}
            {...(row.locked && row.upgradePlan
              ? { reason: t("cloudStart.sizeLocked.upgrade", { plan: CLOUD_PLANS[row.upgradePlan].name }) }
              : {})}
          >
            <span className="acpmux-menu-text" data-cloud-size={row.size} data-locked={row.locked || undefined}>
              <span className="acpmux-menu-label">{cloudSizeShort(row.size)}</span>
              <span className="acpmux-menu-description">
                {row.locked && row.upgradePlan
                  ? `${cloudSizeWords(row.size, t)} · ${t("cloudOptions.planNeeded", { plan: CLOUD_PLANS[row.upgradePlan].name })}`
                  : cloudSizeWords(row.size, t)}
              </span>
            </span>
            {row.locked && (
              <span className="acpmux-cloud-options-lock" data-plan-lock={row.upgradePlan ?? ""}>
                <LockIcon />
              </span>
            )}
          </MenuRadioItem>
        ))}
      </MenuRadioGroup>
      {upgrade && !disabled ? (
        <MenuItem data-value="cloudOptions.upgrade" onSelect={() => onUpgrade(upgrade)}>
          {t("cloudStart.sizeLocked.upgrade", { plan: CLOUD_PLANS[upgrade].name })}
        </MenuItem>
      ) : null}
    </MenuGroup>
  );
}
