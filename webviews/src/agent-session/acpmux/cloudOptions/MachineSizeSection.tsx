import { MenuItem, MenuRadioGroup, MenuRadioItem, MenuSeparator } from "../../../ui/Menu";
import { CLOUD_PLANS, isCloudSize, type CloudPlanId, type CloudPlanView } from "../cloudPlans";
import { LockIcon } from "../GitHubIcons";
import { useT } from "../i18n";
import { cloudPlanBadgeName, cloudSizeCompact, cloudSizeRows } from "./cloudOptionsModel";
import { useDefaultCloudSize } from "./defaultSize";
import type { CloudOptionsSectionProps } from "./types";

/// The machine size submenu: compact one-line CPU / memory rows, the default one tagged Default on its own row
/// (https://github.com/manaflow-ai/cmux/issues/76080: a separate Default row never said which size it was) and checked while the chat picked none.
/// Under them, Change default size… opens Settings > Machines > Default Machine Size, where the default is changed.
/// Sizes past the plan's largest carry a compact `[lock Tier]` pill and open that tier's upgrade checkout on click.
function hasUnlockedSize(rows: ReturnType<typeof cloudSizeRows>, size: string | undefined): boolean {
  if (!size) return false;
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (row.size === size && !row.locked) return true;
  }
  return false;
}

export function MachineSizeSection({
  value,
  onChange,
  disabled,
  plan,
  onUpgrade,
  onChangeDefault,
}: CloudOptionsSectionProps & {
  plan: CloudPlanView;
  onUpgrade(plan: CloudPlanId): void;
  /// Change default size…: opens Settings > Machines > Default Machine Size.
  onChangeDefault(): void;
}) {
  const t = useT();
  const rows = cloudSizeRows(plan);
  const fallback = useDefaultCloudSize();
  // The default as a row the plan allows; none when the plan locks it (no plan at all: every row is locked).
  const valueSize = isCloudSize(value.size) ? value.size : undefined;
  let fallbackUnlocked = false;
  let valueUnlocked = false;
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (row.locked) continue;
    if (row.size === fallback) fallbackUnlocked = true;
    if (valueSize !== undefined && row.size === valueSize) valueUnlocked = true;
  }
  const defaultSize = fallbackUnlocked ? fallback : undefined;
  const picked = valueUnlocked ? valueSize : defaultSize;
  return (
    <>
      <MenuRadioGroup
        value={picked ?? ""}
        onValueChange={(size) => {
          if (disabled) return;
          // The default's own row clears the pick: the chat starts with the default, whatever it is then.
          if (size === defaultSize) onChange({ size: undefined });
          else if (hasUnlockedSize(rows, size)) onChange({ size });
        }}
      >
        {/* visible-only-ok: fixed 5-item cloud size ladder (sm..2xl) */}
        {rows.map((row) =>
          row.locked ? (
            <MenuItem
              key={row.size}
              disabled={disabled || !row.upgradePlan}
              data-value={`cloudOptions.size.${row.size}`}
              {...(row.upgradePlan
                ? {
                    onSelect: () => onUpgrade(row.upgradePlan!),
                    title: t("cloudStart.sizeLocked.upgrade", { plan: CLOUD_PLANS[row.upgradePlan].name }),
                  }
                : {})}
            >
              <span className="acpmux-cloud-size-row" data-cloud-size={row.size} data-locked="">
                <span className="acpmux-menu-label">{cloudSizeCompact(row.size)}</span>
                {row.upgradePlan ? (
                  <span className="acpmux-cloud-size-badge" data-plan-lock={row.upgradePlan}>
                    <LockIcon />
                    <span>{cloudPlanBadgeName(row.upgradePlan)}</span>
                  </span>
                ) : (
                  // Fallback when no self-serve plan includes this size: a bare lock, nothing to buy.
                  <span className="acpmux-cloud-size-badge" data-plan-lock="">
                    <LockIcon />
                  </span>
                )}
              </span>
            </MenuItem>
          ) : (
            <MenuRadioItem key={row.size} value={row.size} disabled={disabled}>
              <span className="acpmux-cloud-size-row" data-cloud-size={row.size}>
                <span className="acpmux-menu-label">{cloudSizeCompact(row.size)}</span>
                {row.size === defaultSize && (
                  <span className="acpmux-cloud-size-default" data-cloud-size-default="">
                    {t("cloudOptions.sizeDefault")}
                  </span>
                )}
              </span>
            </MenuRadioItem>
          ),
        )}
      </MenuRadioGroup>
      <MenuSeparator />
      {/* One short row whatever is picked, so the submenu never widens with a size's name in it. */}
      <MenuItem data-value="cloudOptions.sizeChangeDefault" onSelect={onChangeDefault}>
        <span className="acpmux-menu-label">{t("cloudOptions.sizeChangeDefault")}</span>
      </MenuItem>
    </>
  );
}
