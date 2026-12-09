import type { SchemaRow } from "../schema";

export type EditorProps = {
  row: SchemaRow;
  value: unknown;
  disabled: boolean;
  labelId: string;
  /** When true, picking `appearance.theme` also sets `appearance.appTheme` to `followTerminal` if split. */
  syncAppTheme?: boolean;
};
