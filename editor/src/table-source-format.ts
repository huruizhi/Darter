import type { Token } from "markdown-it";
import type { NativePatch } from "./native-source-edit";
import { lineTable, type AcceptedTableRow } from "./source-token-provenance";

export function planTableFormatting(source: string, table: Token): NativePatch[] | undefined {
  const accepted = table.meta?.inkoraTableRows as AcceptedTableRow[] | undefined;
  if (!table.map || !accepted || accepted.length !== table.map[1] - table.map[0]) return;
  const lines = lineTable(source);
  const patches: NativePatch[] = [];
  for (const [index, { column, content }] of accepted.entries()) {
    const line = lines[table.map[0] + index];
    if (!line) return;
    const bom = line.start === 0 && source.startsWith("\uFEFF") ? 1 : 0;
    const offset = column + bom;
    if (offset < 0 || offset > line.text.length || line.text.slice(offset) !== content) return;
    if (!formatRow(content, line.start + offset, index === 1, patches)) return;
  }
  return patches;
}

function formatRow(text: string, offset: number, delimiterRow: boolean, patches: NativePatch[]): boolean {
  // Match the parser's frame detection while leaving physical row padding
  // outside the frame (or outside the first/last cell) untouched.
  const startOfRow = text.length - text.trimStart().length;
  const end = text.trimEnd().length;
  const pipes: number[] = [];
  for (let index = startOfRow; index < end; index++) {
    // GFM table splitting precedes inline parsing and consumes the escape
    // immediately before a pipe, including inside an inline code span.
    if (text[index] === "|" && (delimiterRow || text[index - 1] !== "\\")) pipes.push(index);
  }
  const leading = pipes[0] === startOfRow;
  const trailing = pipes.at(-1) === end - 1 && pipes.length > 0;
  const separators = pipes.slice(Number(leading), trailing ? -1 : undefined);
  if (leading && trailing && pipes.length === 1) return !delimiterRow;

  const add = (from: number, to: number, insert: string) => {
    if (text.slice(from, to) !== insert) patches.push({ from: offset + from, to: offset + to, insert });
  };
  let start = startOfRow + Number(leading);
  for (const [index, stop] of [...separators, trailing ? end - 1 : end].entries()) {
    const cell = text.slice(start, stop);
    const payload = cell.replace(/^[\t ]+|[\t ]+$/g, "");
    const left = leading || index > 0;
    const right = trailing || index < separators.length;
    if (delimiterRow) {
      const marker = /^(:?)-+(:?)$/.exec(payload);
      if (!marker) return false;
      add(start, stop, (left ? " " : "") + marker[1] + "---" + marker[2] + (right ? " " : ""));
    } else if (!payload) {
      add(start, stop, left || right ? " " : "");
    } else {
      const from = start + /^[\t ]*/.exec(cell)![0].length;
      const to = from + payload.length;
      if (left) add(start, from, " ");
      if (right) add(to, stop, " ");
    }
    start = stop + 1;
  }
  return true;
}
