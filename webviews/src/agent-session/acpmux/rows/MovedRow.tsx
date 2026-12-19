import { memo } from "react";
import { MovedDivider } from "../conversation/MovedDivider";
import { type RowProps } from "./rowProps";

export const MovedRow = memo(
  function MovedRow({ row }: RowProps) {
    return row.moved || row.pause ? <MovedDivider moved={row.moved} pause={row.pause} /> : null;
  },
  (a, b) => a.row.id === b.row.id && a.row.moved === b.row.moved && a.row.pause === b.row.pause,
);
