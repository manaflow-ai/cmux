import { memo } from "react";
import { MovedDivider } from "../conversation/MovedDivider";
import { type RowProps } from "./rowProps";

export const MovedRow = memo(
  function MovedRow({ row }: RowProps) {
    return row.moved ? <MovedDivider moved={row.moved} /> : null;
  },
  (a, b) => a.row.id === b.row.id && a.row.version === b.row.version,
);
