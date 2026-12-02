export type TableAlignment = "none" | "left" | "center" | "right";
export const TABLE_MENU_COMMANDS = {
  tableAddRowBefore: "add_row_before",
  tableAddRowAfter: "add_row_after",
  tableDeleteRow: "delete_row",
  tableAddColumnBefore: "add_column_before",
  tableAddColumnAfter: "add_column_after",
  tableDeleteColumn: "delete_column",
  tableAlignLeft: "align_left",
  tableAlignCenter: "align_center",
  tableAlignRight: "align_right",
  tableAlignNone: "align_none",
  tableAlignAllLeft: "align_all_left",
  tableAlignAllCenter: "align_all_center",
  tableAlignAllRight: "align_all_right",
  tableFormat: "format",
  tableDelete: "delete_table",
} as const;
export type TableMenuCommand = keyof typeof TABLE_MENU_COMMANDS;
export type TableCommandType = typeof TABLE_MENU_COMMANDS[Exclude<TableMenuCommand, "tableFormat">] |
  "move_row" | "move_column" | "resize";

export function requiresTableAuthorization(command: string): boolean {
  return command === "tableAlignAllLeft" || command === "tableAlignAllCenter" ||
    command === "tableAlignAllRight" || command === "tableFormat";
}

export function tableCommandAlignment(type: TableCommandType): { alignment: TableAlignment; allColumns: boolean } | undefined {
  if (!type.startsWith("align_")) return;
  const allColumns = type.startsWith("align_all_");
  return { alignment: type.slice(allColumns ? "align_all_".length : "align_".length) as TableAlignment, allColumns };
}

export type TableCommandMeta = {
  type: TableCommandType;
  tablePos: number;
  rowIndex: number;
  columnIndex: number;
  targetIndex?: number;
  columns?: number;
  rows?: number;
  confirmShrink?: boolean;
};

export type TableSize = { columns: number; rows: number };
export const DEFAULT_TABLE_SIZE: TableSize = { columns: 2, rows: 2 };
export const TABLE_LIMITS = { columns: 20, rows: 100 } as const;
export function validTableSize(size: TableSize): boolean {
  return Number.isInteger(size.columns) && Number.isInteger(size.rows) &&
    size.columns >= 1 && size.columns <= TABLE_LIMITS.columns && size.rows >= 1 && size.rows <= TABLE_LIMITS.rows;
}
