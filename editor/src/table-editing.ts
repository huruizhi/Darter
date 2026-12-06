import { bindTableInteractions } from "./table-interactions";
import "./table-menu.css";
import type { Node as PMNode, ResolvedPos } from "prosemirror-model";
import { Selection, TextSelection, type EditorState, type Transaction } from "prosemirror-state";
import type { EditorView, NodeView } from "prosemirror-view";
import { bindContextToolbar } from "./context-tools";

import { tableCommandAlignment, validTableSize, type TableCommandType, type TableCommandMeta, type TableSize } from './table-commands';
export { TABLE_LIMITS, validTableSize } from './table-commands';
export type { TableAlignment, TableCommandType, TableCommandMeta, TableSize } from './table-commands';

type TableContext = {
  table: PMNode;
  tablePos: number;
  rows: PMNode[];
  rowIndex: number;
  columnIndex: number;
};

function cellAt(position: ResolvedPos) {
  for (let depth = position.depth; depth >= 4; depth--) {
    const type = position.node(depth).type.name;
    if (type !== "table_cell" && type !== "table_header") continue;
    const tableDepth = depth - 3;
    const table = position.node(tableDepth);
    if (table.type.name !== "table") return null;
    return {
      tablePos: position.before(tableDepth),
      rowIndex: position.index(depth - 2) + position.index(tableDepth),
      columnIndex: position.index(depth - 1),
    };
  }
  return null;
}

function firstCellInTableSelection(selection: Selection) {
  const first = cellAt(selection.$from);
  return first && cellAt(selection.$to)?.tablePos === first.tablePos ? first : null;
}

export function selectedTableCell(state: EditorState) {
  return state.selection instanceof TextSelection ? firstCellInTableSelection(state.selection) : null;
}

function tableRows(table: PMNode): PMNode[] {
  const rows: PMNode[] = [];
  table.forEach((section) => section.forEach((row) => rows.push(row)));
  return rows;
}

function tableCellStarts(table: PMNode, tablePos: number): number[][] {
  const positions: number[][] = [];
  table.descendants((child, offset) => {
    if (child.type.name === "table_row") positions.push([]);
    if (child.type.name === "table_cell" || child.type.name === "table_header") {
      positions.at(-1)!.push(tablePos + offset + 2);
      return false;
    }
  });
  return positions;
}

function contextFor(state: EditorState, tablePos: number): TableContext | null {
  const table = state.doc.nodeAt(tablePos);
  if (!table || table.type.name !== "table") return null;
  const rows = tableRows(table);
  let selectedRow: PMNode | undefined;
  let selectedCell: PMNode | undefined;
  const resolved = state.selection.$from;
  for (let depth = resolved.depth; depth > 0; depth--) {
    const node = resolved.node(depth);
    if (!selectedCell && (node.type.name === "table_cell" || node.type.name === "table_header")) selectedCell = node;
    if (!selectedRow && node.type.name === "table_row") selectedRow = node;
  }
  const rowIndex = Math.max(0, selectedRow ? rows.indexOf(selectedRow) : Math.min(1, rows.length - 1));
  const row = rows[rowIndex];
  let columnIndex = 0;
  if (selectedCell && row) {
    for (let index = 0; index < row.childCount; index++) {
      if (row.child(index) === selectedCell) columnIndex = index;
    }
  }
  return { table, tablePos, rows, rowIndex, columnIndex };
}

function rebuildTable(context: TableContext, command: TableCommandType, details: Partial<TableCommandMeta>): PMNode | null {
  const { table, rows, rowIndex, columnIndex } = context;
  const alignment = tableCommandAlignment(command)?.alignment;
  const schema = table.type.schema;
  const head = rows[0];
  if (!head) return null;
  const bodyRows = rows.slice(1);
  const columnCount = head.childCount;
  const makeDataRow = (): PMNode => schema.nodes.table_row.createChecked(
    null,
    Array.from({ length: columnCount }, (_unused, index) =>
      schema.nodes.table_cell.create({ alignment: head.child(index).attrs.alignment })),
  );
  let nextHead = head;
  let nextBody = [...bodyRows];
  if (command === "add_row_before" || command === "add_row_after") {
    // The header is outside bodyRows; either adjacent data-row insertion
    // starts at the first body slot rather than after its existing row.
    const bodyIndex = rowIndex === 0 ? 0 : rowIndex - 1 + (command === "add_row_after" ? 1 : 0);
    nextBody.splice(Math.min(bodyIndex, nextBody.length), 0, makeDataRow());
  } else if (command === "delete_row") {
    if (rowIndex === 0) return null;
    nextBody.splice(rowIndex - 1, 1);
  } else if (command === "add_column_before" || command === "add_column_after") {
    const at = columnIndex + (command === "add_column_after" ? 1 : 0);
    const insert = (row: PMNode, header: boolean): PMNode => {
      const cells: PMNode[] = [];
      row.forEach((cell) => cells.push(cell));
      cells.splice(at, 0, schema.nodes[header ? "table_header" : "table_cell"].create());
      return schema.nodes.table_row.createChecked(null, cells);
    };
    nextHead = insert(nextHead, true);
    nextBody = nextBody.map((row) => insert(row, false));
  } else if (command === "delete_column") {
    if (columnCount <= 1) return null;
    const remove = (row: PMNode): PMNode => {
      const cells: PMNode[] = [];
      row.forEach((cell, _offset, index) => { if (index !== columnIndex) cells.push(cell); });
      return schema.nodes.table_row.createChecked(null, cells);
    };
    nextHead = remove(nextHead);
    nextBody = nextBody.map(remove);
  } else if (command === "move_row") {
    const target = details.targetIndex;
    if (!Number.isInteger(target) || target! < 1 || target! >= rows.length || rowIndex < 1 || rowIndex === target) return null;
    nextBody.splice(target! - 1, 0, nextBody.splice(rowIndex - 1, 1)[0]);
  } else if (command === "move_column") {
    const target = details.targetIndex;
    if (!Number.isInteger(target) || target! < 0 || target! >= columnCount || columnIndex === target) return null;
    const move = (row: PMNode) => {
      const cells: PMNode[] = [];
      row.forEach(cell => cells.push(cell));
      cells.splice(target!, 0, cells.splice(columnIndex, 1)[0]);
      return row.copy(schema.nodes.table_row.create(null, cells).content);
    };
    nextHead = move(head);
    nextBody = nextBody.map(move);
  } else if (command === "resize") {
    const size = { columns: details.columns!, rows: details.rows! };
    if (!validTableSize(size) || size.columns === columnCount && size.rows === rows.length ||
        (size.columns < columnCount || size.rows < rows.length) && !details.confirmShrink) return null;
    const resize = (row: PMNode, header: boolean) => {
      const cells: PMNode[] = [];
      for (let index = 0; index < size.columns; index++) cells.push(index < row.childCount ? row.child(index) :
        schema.nodes[header ? "table_header" : "table_cell"].create({ alignment: "none" }));
      return row.copy(schema.nodes.table_row.create(null, cells).content);
    };
    nextHead = resize(head, true);
    nextBody = Array.from({ length: size.rows - 1 }, (_, index) => index < bodyRows.length ?
      resize(bodyRows[index], false) : schema.nodes.table_row.createChecked(null,
        Array.from({ length: size.columns }, (_unused, column) =>
          schema.nodes.table_cell.create({ alignment: nextHead.child(column).attrs.alignment }))));
  } else if (alignment) {
    const align = (row: PMNode): PMNode => {
      const cells: PMNode[] = [];
      row.forEach((cell, _offset, index) => cells.push(index === columnIndex
        ? cell.type.create({ ...cell.attrs, alignment }, cell.content, cell.marks)
        : cell));
      return schema.nodes.table_row.createChecked(null, cells);
    };
    nextHead = align(nextHead);
    nextBody = nextBody.map(align);
  }
  const headSection = schema.nodes.table_head.createChecked(null, nextHead);
  const sections = [headSection];
  if (nextBody.length) sections.push(schema.nodes.table_body.createChecked(null, nextBody));
  return schema.nodes.table.createChecked(table.attrs, sections);
}

type TableCommandDetails = Partial<Omit<TableCommandMeta, "type" | "tablePos">>;
type TableCommandProof = (transaction: Transaction) => boolean;

function deleteTable(state: EditorState, from: number, to: number): Transaction {
  if (state.doc.resolve(from).parent.childCount > 1) {
    const tr = state.tr.delete(from, to);
    const boundary = tr.doc.resolve(from);
    for (const direction of [1, -1]) {
      const selection = Selection.findFrom(boundary, direction, true);
      if (selection && selection.$head.depth > boundary.depth &&
          selection.$head.start(boundary.depth) === boundary.start() && !cellAt(selection.$head)) {
        return tr.setSelection(selection);
      }
    }
  }
  const tr = state.tr.replaceWith(from, to, state.schema.nodes.paragraph.create());
  return tr.setSelection(TextSelection.create(tr.doc, from + 1));
}

export function tableCommandTransaction(
  state: EditorState, tablePos: number, type: TableCommandType, details: TableCommandDetails = {},
): Transaction | null {
  const context = contextFor(state, tablePos);
  if (!context) return null;
  if (details.rowIndex !== undefined) context.rowIndex = details.rowIndex;
  if (details.columnIndex !== undefined) context.columnIndex = details.columnIndex;
  if (!Number.isInteger(context.rowIndex) || context.rowIndex < 0 || context.rowIndex >= context.rows.length ||
      !Number.isInteger(context.columnIndex) || context.columnIndex < 0 || context.columnIndex >= context.rows[0].childCount) return null;
  const meta: TableCommandMeta = {
    ...details,
    type,
    tablePos,
    rowIndex: context.rowIndex,
    columnIndex: context.columnIndex,
  };
  if (type === "delete_table") {
    return deleteTable(state, tablePos, tablePos + context.table.nodeSize).setMeta("inkoraTableCommand", meta);
  }
  const tr = state.tr.setMeta("inkoraTableCommand", meta);
  const alignmentCommand = tableCommandAlignment(type);
  if (alignmentCommand?.allColumns) {
    const { alignment } = alignmentCommand;
    context.table.descendants((cell, offset) => {
      if (cell.type.name !== "table_cell" && cell.type.name !== "table_header") return;
      if (cell.attrs.alignment !== alignment) {
        tr.setNodeAttribute(tablePos + offset + 1, "alignment", alignment);
      }
      // Attribute steps preserve the descendants, including protected inline atoms.
      return false;
    });
    return tr.docChanged ? tr : null;
  }
  const next = rebuildTable(context, type, details);
  if (!next || next.eq(context.table)) return null;
  tr.replaceWith(tablePos, tablePos + context.table.nodeSize, next);
  const targetRow = Math.min(type === "move_row" ? details.targetIndex! : context.rowIndex, tableRows(next).length - 1);
  const targetColumn = Math.min(type === "move_column" ? details.targetIndex! : context.columnIndex, tableRows(next)[0].childCount - 1);
  const caret = tableCellStarts(next, tablePos)[targetRow][targetColumn];
  return tr.setSelection(TextSelection.create(tr.doc, caret));
}

export function applyTableCommand(
  view: EditorView, tablePos: number, type: TableCommandType,
  details: TableCommandDetails = {}, prove?: TableCommandProof,
): boolean {
  if (view.composing || !view.editable || view.isDestroyed) return false;
  const transaction = tableCommandTransaction(view.state, tablePos, type, details);
  if (!transaction || (prove && !prove(transaction))) return false;
  view.dispatch(transaction);
  return view.state.doc.eq(transaction.doc);
}

export const defaultTableMarkdown = "| 列 1 | 列 2 |\n| --- | --- |\n|  |  |";

export function insertDefaultTable(view: EditorView, size: TableSize = { columns: 2, rows: 2 }): boolean {
  if (view.composing || !view.editable || !validTableSize(size)) return false;
  const document = view.state.doc;
  const schema = view.state.schema;
  const header = schema.nodes.table_row.createChecked(null, Array.from({ length: size.columns }, (_, index) =>
    schema.nodes.table_header.create(null, schema.text(`列 ${index + 1}`))));
  const sections = [schema.nodes.table_head.createChecked(null, header)];
  if (size.rows > 1) sections.push(schema.nodes.table_body.createChecked(null,
    Array.from({ length: size.rows - 1 }, () => schema.nodes.table_row.createChecked(null,
      Array.from({ length: size.columns }, () => schema.nodes.table_cell.create())))));
  const table = schema.nodes.table.createChecked(null, sections);
  const row = (cells: string[]) => `| ${cells.join(" | ")} |`;
  const raw = [row(Array.from({ length: size.columns }, (_, index) => `列 ${index + 1}`)),
    row(Array(size.columns).fill("---")), ...Array.from({ length: size.rows - 1 }, () => row(Array(size.columns).fill("")))].join("\n");
  const empty = document.childCount === 1 && document.firstChild?.type.name === "paragraph" &&
    document.firstChild.content.size === 0;
  let anchorPos = 0;
  let tr = view.state.tr;
  if (empty) tr = tr.replaceWith(0, document.content.size, table);
  else {
    const resolved = view.state.selection.$from;
    if (resolved.depth < 1) return false;
    anchorPos = resolved.before(1) + resolved.node(1).nodeSize;
    tr = tr.insert(anchorPos, table);
  }
  tr.setSelection(TextSelection.create(tr.doc, anchorPos + 4));
  view.dispatch(tr.setMeta("inkoraInsertTable", { raw, anchorPos }));
  view.focus();
  return true;
}

type TableNodeViewOptions = {
  isComposing: () => boolean;
  prove: TableCommandProof;
};

function commandButton(label: string, command: TableCommandType): HTMLButtonElement {
  const button = document.createElement("button");
  button.type = "button";
  button.textContent = label;
  button.dataset.tableCommand = command;
  button.setAttribute("aria-label", label);
  return button;
}

export function createTableNodeViews(options: TableNodeViewOptions) {
  return (node: PMNode, view: EditorView, getPos: () => number | undefined): NodeView => {
    const dom = document.createElement("div");
    dom.className = "inkora-table-shell";
    const toolbar = document.createElement("div");
    toolbar.className = "inkora-table-toolbar";
    toolbar.contentEditable = "false";
    toolbar.setAttribute("role", "toolbar");
    toolbar.setAttribute("aria-label", "表格操作");
    bindContextToolbar(toolbar, view, options.isComposing);
    const commands: Array<[string, TableCommandType]> = [
      ["前插行", "add_row_before"], ["后插行", "add_row_after"], ["删除行", "delete_row"],
      ["前插列", "add_column_before"], ["后插列", "add_column_after"], ["删除列", "delete_column"],
      ["左对齐", "align_left"], ["居中", "align_center"], ["右对齐", "align_right"],
      ["无对齐", "align_none"], ["删除表格", "delete_table"],
    ];
    const more = document.createElement("button");
    more.type = "button";
    more.textContent = "更多";
    more.setAttribute("aria-label", "更多表格操作");
    more.setAttribute("aria-haspopup", "menu");
    more.setAttribute("aria-expanded", "false");
    const menu = document.createElement("div");
    menu.className = "inkora-table-menu";
    menu.setAttribute("role", "menu");
    menu.setAttribute("aria-label", "更多表格操作");
    menu.hidden = true;
    let binding: EditorState | null = null;
    let alive = true;
    const close = () => {
      binding = null;
      observer.disconnect();
      document.removeEventListener("pointerdown", outside, true);
      view.dom.removeEventListener("compositionstart", invalidate, true);
      view.dom.ownerDocument.defaultView!.removeEventListener("resize", invalidate);
      document.removeEventListener("scroll", scrolled, true);
      menu.hidden = true;
      more.setAttribute("aria-expanded", "false");
    };
    const valid = () => alive && dom.isConnected && !view.isDestroyed &&
      !options.isComposing() && !view.composing && view.editable;
    const focusItem = (item: HTMLButtonElement | undefined) => {
      if (!item) return;
      item.focus({ preventScroll: true });
      const bounds = menu.getBoundingClientRect();
      const target = item.getBoundingClientRect();
      const top = bounds.top + menu.clientTop + 4;
      const bottom = bounds.top + menu.clientTop + menu.clientHeight - 4;
      if (target.top < top) menu.scrollTop += target.top - top;
      else if (target.bottom > bottom) menu.scrollTop += target.bottom - bottom;
    };
    const open = () => {
      if (!valid()) return;
      binding = view.state;
      menu.hidden = false;
      more.setAttribute("aria-expanded", "true");
      const ownerWindow = view.dom.ownerDocument.defaultView!;
      let bottom = ownerWindow.innerHeight;
      // The editor can be nested in other clipping surfaces. Keep the menu
      // below its toolbar and scroll it locally rather than moving the page.
      for (let ancestor: HTMLElement | null = toolbar.parentElement; ancestor; ancestor = ancestor.parentElement) {
        if (ownerWindow.getComputedStyle(ancestor).overflowY !== "visible") {
          const rect = ancestor.getBoundingClientRect();
          bottom = Math.min(bottom, rect.top + ancestor.clientTop + ancestor.clientHeight);
        }
      }
      const available = Math.max(0, bottom - menu.getBoundingClientRect().top - 4);
      menu.style.maxHeight = `${Math.min(320, available)}px`;
      observer.observe(view.dom, { subtree: true, childList: true, attributes: true });
      document.addEventListener("pointerdown", outside, true);
      view.dom.addEventListener("compositionstart", invalidate, true);
      ownerWindow.addEventListener("resize", invalidate);
      document.addEventListener("scroll", scrolled, true);
      focusItem(menu.querySelector<HTMLButtonElement>("button:not(:disabled)") ?? undefined);
    };
    more.addEventListener("pointerdown", event => event.preventDefault());
    more.addEventListener("click", () => menu.hidden ? open() : close());
    more.addEventListener("keydown", event => {
      if (event.isComposing || options.isComposing()) return;
      if (event.key === "ArrowDown") { event.preventDefault(); open(); }
    });
    menu.addEventListener("keydown", event => {
      if (event.isComposing || options.isComposing()) return;
      if (event.key === "Escape") { close(); return; }
      const items = Array.from(menu.querySelectorAll<HTMLButtonElement>("button:not(:disabled)"));
      const index = items.indexOf(document.activeElement as HTMLButtonElement);
      const key = event.key;
      if (["ArrowDown", "ArrowUp", "Home", "End"].includes(key)) {
        event.preventDefault();
        focusItem(items[key === "Home" ? 0 : key === "End" ? items.length - 1 :
          (index + (key === "ArrowDown" ? 1 : -1) + items.length) % items.length]);
      }
      if (key === "Tab") close();
    });
    const outside = (event: Event) => {
      if (!toolbar.contains(event.target as Node)) close();
    };
    toolbar.addEventListener("focusout", event => {
      if (!toolbar.contains(event.relatedTarget as Node | null)) close();
    });
    const invalidate = () => close();
    const scrolled = (event: Event) => {
      if (event.target !== menu && !menu.contains(event.target as Node)) close();
    };
    // Any accepted selection/content transition invalidates the captured intent,
    // including a move away and back before the next click.
    const observer = new view.dom.ownerDocument.defaultView!.MutationObserver(() => {
      if (binding && (binding !== view.state || !valid())) close();
    });
    let deleteColumnButton: HTMLButtonElement | undefined;
    for (const [label, command] of commands) {
      const button = commandButton(label, command);
      const primary = command === "add_row_after" || command === "add_column_after";
      if (command === "delete_column") deleteColumnButton = button;
      if (!primary) button.setAttribute("role", "menuitem");
      button.addEventListener("pointerdown", event => event.preventDefault());
      button.addEventListener("click", event => {
        event.preventDefault();
        if (!valid() || (!primary && (!binding || binding !== view.state || menu.hidden))) {
          close(); return;
        }
        const pos = getPos();
        close();
        if (pos !== undefined) applyTableCommand(view, pos, command, {}, options.prove);
      });
      (primary ? toolbar : menu).append(button);
    }
    toolbar.append(more, menu);
    const updateAvailability = (current: PMNode): void => {
      close();
      deleteColumnButton!.disabled = (current.firstChild?.firstChild?.childCount ?? 0) <= 1;
    };
    updateAvailability(node);
    const contentDOM = document.createElement("table");
    contentDOM.className = "inkora-table";
    const scroll = document.createElement("div");
    scroll.className = "inkora-table-scroll";
    scroll.append(contentDOM);
    dom.append(toolbar, scroll);
    const interactions = bindTableInteractions({ view, shell: dom, toolbar, scroll, table: contentDOM,
      execute: (type, details) => {
        const pos = getPos();
        return pos !== undefined && applyTableCommand(view, pos, type, details, options.prove);
      },
      isComposing: options.isComposing });
    interactions.update(node);
    return {
      dom,
      contentDOM,
      update(updated) {
        if (updated.type !== node.type) return false;
        updateAvailability(updated);
        interactions.update(updated);
        return true;
      },
      destroy() {
        alive = false;
        interactions.destroy();
        close();
      },
      ignoreMutation(mutation) {
        return mutation.type !== "selection" && !contentDOM.contains(mutation.target);
      },
      stopEvent(event) { return toolbar.contains(event.target as Node) || interactions.contains(event.target as Node); },
    };
  };
}

function escapeTable(view: EditorView, tablePos: number, table: PMNode, before: boolean, prove: TableCommandProof): boolean {
  const pos = before ? tablePos : tablePos + table.nodeSize;
  const tr = view.state.tr.insert(pos, view.state.schema.nodes.paragraph.create());
  tr.setSelection(TextSelection.create(tr.doc, pos + 1)).setMeta("inkoraTableEscape", tablePos);
  if (!prove(tr)) return false;
  view.dispatch(tr.scrollIntoView());
  if (!view.state.doc.eq(tr.doc)) return false;
  view.focus();
  return true;
}

export function handleTableCanvasMouseDown(view: EditorView, event: MouseEvent, prove: TableCommandProof): boolean {
  // The editor owns the canvas padding. Any descendant belongs to block
  // content or its controls, including table tools and drag handles.
  if (!view.editable || event.target !== view.dom || event.button !== 0 ||
      event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return false;
  const { doc } = view.state;
  for (const before of [true, false]) {
    const table = before ? doc.firstChild : doc.lastChild;
    if (table?.type.name !== "table") continue;
    const tablePos = before ? 0 : doc.content.size - table.nodeSize;
    const shell = view.nodeDOM(tablePos);
    if (shell?.nodeType !== 1) continue;
    const { top, bottom } = (shell as Element).getBoundingClientRect();
    if (before ? event.clientY < top - 4 : event.clientY > bottom + 4) {
      return escapeTable(view, tablePos, table, before, prove);
    }
  }
  return false;
}

function handleTableEscapeKey(view: EditorView, event: KeyboardEvent, prove: TableCommandProof): boolean {
  const enter = event.key === "Enter" && event.metaKey && !event.ctrlKey;
  const arrow = (event.key === "ArrowUp" || event.key === "ArrowDown") && !event.metaKey && !event.ctrlKey &&
    !event.shiftKey && view.state.selection.empty;
  if (!enter && !arrow) return false;
  const cell = selectedTableCell(view.state);
  const { doc } = view.state;
  if (!cell || doc.resolve(cell.tablePos).depth !== 0) return false;
  const table = doc.nodeAt(cell.tablePos)!;
  const before = enter ? event.shiftKey : event.key === "ArrowUp";
  if (arrow && (before
    ? cell.tablePos !== 0 || cell.rowIndex !== 0
    : cell.tablePos + table.nodeSize !== doc.content.size || cell.rowIndex !== tableRows(table).length - 1 ||
      !view.endOfTextblock("down"))) return false;
  return escapeTable(view, cell.tablePos, table, before, prove);
}

export function handleTableCellKey(view: EditorView, event: KeyboardEvent, prove: TableCommandProof): boolean {
  if (event.altKey || !view.editable) return false;
  if (handleTableEscapeKey(view, event, prove)) return true;
  if (event.metaKey || event.ctrlKey) return false;
  if (event.key === "Backspace" || event.key === "Delete") {
    const { selection } = view.state;
    if (!(selection instanceof TextSelection)) return false;
    const { $from, $to, empty } = selection;
    if (!empty) return !$from.sameParent($to) && !!(cellAt($from) || cellAt($to));
    if (!cellAt($from)) return false;
    return event.key === "Backspace" ? $from.parentOffset === 0 : $to.parentOffset === $to.parent.content.size;
  }
  if (event.key !== "Enter") return false;
  const cell = firstCellInTableSelection(view.state.selection);
  if (!cell) return false;
  const { tablePos, rowIndex, columnIndex } = cell;
  const targetRow = rowIndex + (event.shiftKey ? -1 : 1);
  if (targetRow < 0) return true;

  let table = view.state.doc.nodeAt(tablePos);
  if (!table) return true;
  if (targetRow === tableRows(table).length) {
    if (!applyTableCommand(view, tablePos, "add_row_after", {}, prove)) return true;
    table = view.state.doc.nodeAt(tablePos);
  }
  const target = table && tableCellStarts(table, tablePos)[targetRow]?.[columnIndex];
  if (typeof target === "number") {
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, target))
      .setMeta("addToHistory", false));
  }
  return true;
}

export function handleTableTab(view: EditorView, shiftKey: boolean): boolean {
  if (view.composing) return false;
  const resolved = view.state.selection.$from;
  let tablePos = -1;
  let table: PMNode | undefined;
  let cell: PMNode | undefined;
  for (let depth = resolved.depth; depth > 0; depth--) {
    const node = resolved.node(depth);
    if (!cell && ["table_header", "table_cell"].includes(node.type.name)) cell = node;
    if (node.type.name === "table") {
      table = node;
      tablePos = resolved.before(depth);
      break;
    }
  }
  if (!table || !cell || tablePos < 0) return false;
  const cells: Array<{ node: PMNode; pos: number }> = [];
  view.state.doc.nodesBetween(tablePos, tablePos + table.nodeSize, (node, pos) => {
    if (["table_header", "table_cell"].includes(node.type.name)) cells.push({ node, pos });
  });
  const index = cells.findIndex(item => item.node === cell);
  if (index < 0) return false;
  let target = index + (shiftKey ? -1 : 1);
  if (target >= cells.length) {
    if (!applyTableCommand(view, tablePos, "add_row_after")) return false;
    const updated = view.state.doc.nodeAt(tablePos);
    if (updated?.type.name === "table") {
      const nextCells: number[] = [];
      view.state.doc.nodesBetween(tablePos, tablePos + updated.nodeSize, (node, pos) => {
        if (["table_header", "table_cell"].includes(node.type.name)) nextCells.push(pos);
      });
      const firstNewCell = nextCells[cells.length];
      if (firstNewCell !== undefined) {
        view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, firstNewCell + 1))
          .setMeta("addToHistory", false));
      }
    }
    return true;
  }
  if (target < 0) target = 0;
  view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, cells[target].pos + 1))
    .setMeta("addToHistory", false));
  return true;
}
