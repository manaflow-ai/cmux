import { MenuItem, MenuRadioGroup, MenuRadioItem, MenuSeparator } from "../../../ui/Menu";
import { CLOUD_PLANS, isCloudSize, type CloudPlanId, type CloudPlanView, type CloudSize } from "../cloudPlans";
import { LockIcon } from "../GitHubIcons";
import { useT } from "../i18n";
import { cloudPlanBadgeName, cloudSizeCompact, cloudSizeRows } from "./cloudOptionsModel";
import type { CloudOptionsSectionProps } from "./types";

const DEFAULT = "";

/// The machine size submenu: Default at the top, naming the size it stands for (`defaultSize`), a divider, then compact
/// one-line CPU / memory rows; the row of that size is tagged Default, so a pick of another size still shows which one
/// a start would otherwise get. Sizes past the plan's largest carry a compact `[lock Tier]` pill and open that tier's upgrade checkout on click.
export function MachineSizeSection({
  value,
  onChange,
  disabled,
  plan,
  defaultSize,
  onUpgrade,
}: CloudOptionsSectionProps & { plan: CloudPlanView; defaultSize: CloudSize; onUpgrade(plan: CloudPlanId): void }) {
  const t = useT();
  const rows = cloudSizeRows(plan);
  const allLocked = rows.every((row) => row.locked);
  const picked =
    isCloudSize(value.size) && rows.some((row) => row.size === value.size && !row.locked) ? value.size : DEFAULT;
  // The Default tag on the default size's own row, locked by the plan or not.
  const defaultNote = (size: CloudSize) =>
    size === defaultSize && (
      <span className="acpmux-cloud-size-note" data-cloud-default="">
        {t("cloudOptions.sizeDefault")}
      </span>
    );
  return (
    <>
      <MenuRadioGroup
        value={picked}
        onValueChange={(size) => {
          if (disabled) return;
          if (size === DEFAULT) onChange({ size: undefined });
          else if (rows.some((row) => row.size === size && !row.locked)) onChange({ size });
        }}
      >
        <MenuRadioItem value={DEFAULT} disabled={disabled || allLocked}>
          <span className="acpmux-cloud-size-row">
            <span className="acpmux-menu-label">{t("cloudOptions.sizeDefault")}</span>
            <span className="acpmux-cloud-size-note" data-cloud-default-spec={defaultSize}>
              {cloudSizeCompact(defaultSize)}
            </span>
          </span>
        </MenuRadioItem>
        <MenuSeparator />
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
                {defaultNote(row.size)}
                {row.upgradePlan ? (
                  <span className="acpmux-cloud-size-badge" data-plan-lock={row.upgradePlan}>
                    <LockIcon />
                    <span>{cloudPlanBadgeName(row.upgradePlan)}</span>
                  </span>
                ) : (
                  // No cmux NEXT plan makes this size (2XL past Max's 16 vCPU): a bare lock, nothing to buy.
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
                {defaultNote(row.size)}
              </span>
            </MenuRadioItem>
          ),
        )}
      </MenuRadioGroup>
    </>
  );
}
