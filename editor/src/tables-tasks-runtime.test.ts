import { readFileSync } from "node:fs";
import { JSDOM } from "jsdom";
import type { Node as ProseMirrorNode } from "prosemirror-model";
import type { EditorView } from "prosemirror-view";
import { TextSelection } from "prosemirror-state";
import { afterEach, describe, expect, it, vi } from "vitest";
import { createEditorRuntime, type EditorRuntime } from "./editor-runtime";
import { createPasteTransaction } from "./editor-session";
import { parse } from "./source-document";

const originalDocument = globalThis.document;
const originalWindow = globalThis.window;

afterEach(() => {
  Object.defineProperty(globalThis, "document", { configurable: true, value: originalDocument });
  Object.defineProperty(globalThis, "window", { configurable: true, value: originalWindow });
});

function fixture(id: string, name: "input" | "expected"): string {
  return readFileSync(
    new URL(`../../docs/acceptance/tables-tasks/cases/${id}/${name}.md`, import.meta.url),
    "utf8",
  );
}

function runtimeFor(raw: string): {
  dom: JSDOM;
  parent: HTMLElement;
  runtime: EditorRuntime;
  view: EditorView;
} {
  const dom = new JSDOM("<!doctype html><main id='app'></main>");
  Object.defineProperty(globalThis, "document", { configurable: true, value: dom.window.document });
  Object.defineProperty(globalThis, "window", { configurable: true, value: dom.window });
  const parent = dom.window.document.querySelector<HTMLElement>("#app")!;
  const runtime = createEditorRuntime(parent, raw, () => {});
  return { dom, parent, runtime, get view() {
    const view = (runtime as unknown as { view?: EditorView }).view;
    if (!view) throw new Error("Expected production EditorView");
    return view;
  } };
}

function textPositionIn(
  view: EditorView,
  type: string,
  predicate: (node: ProseMirrorNode) => boolean,
): number {
  let result = -1;
  view.state.doc.descendants((node, pos) => {
    if (result < 0 && node.type.name === type && predicate(node)) result = pos + 1;
  });
  if (result < 0) throw new Error(`Missing ${type}`);
  return result;
}

function clickTableCommand(dom: JSDOM, parent: HTMLElement, command: string): void {
  const button = parent.querySelector<HTMLButtonElement>(`[data-table-command="${command}"]`);
  if (!button) throw new Error(`Missing table command ${command}`);
  if (button.getAttribute("role") === "menuitem") {
    parent.querySelector<HTMLButtonElement>("[aria-haspopup='menu']")!.click();
  }
  button.dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, cancelable: true }));
}

describe("tables and tasks production runtime", () => {
  it.each([
    {
      name: "LF after header",
      command: "add_row_after",
      raw: "| Header |\n| --- |\n| first |\n| second |\n",
      expected: "| Header |\n| --- |\n|  |\n| first |\n| second |\n",
      rows: ["", "first", "second"],
    },
    {
      name: "BOM CRLF before header",
      command: "add_row_before",
      raw: "\uFEFF| Header |\r\n| --- |\r\n| first |\r\n| second |",
      expected: "\uFEFF| Header |\r\n| --- |\r\n|  |\r\n| first |\r\n| second |",
      rows: ["", "first", "second"],
    },
    {
      name: "header-only without trailing newline",
      command: "add_row_after",
      raw: "| Header |\n| --- |",
      expected: "| Header |\n| --- |\n|  |",
      rows: [""],
    },
  ])("inserts a data row adjacent to the selected header: $name", ({ raw, expected, rows, command }) => {
    const { dom, parent, runtime, view } = runtimeFor(raw);
    const selected = textPositionIn(view, "table_header", (node) => node.textContent === "Header");
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, selected)));

    clickTableCommand(dom, parent, command);

    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    expect(Array.from(parent.querySelectorAll("tbody tr"), (row) => row.textContent)).toEqual(rows);
    expect(runtime.status).toMatchObject({ dirty: true, canUndo: true, saveEligible: true });
    expect(runtime.undo()).toBe(true);
    expect(runtime.getText()).toBe(raw);
    expect(runtime.redo()).toBe(true);
    expect(runtime.getText()).toBe(expected);
    runtime.destroy();
  });

  it("edits a CRLF table cell through the real EditorView and preserves source history", () => {
    const input = fixture("01-cell-crlf", "input");
    const expected = fixture("01-cell-crlf", "expected");
    const { parent, runtime, view } = runtimeFor(input);
    const from = textPositionIn(view, "table_cell", (node) => node.textContent === "旧值");

    view.dispatch(view.state.tr.insertText("新值", from, from + "旧值".length));

    expect(runtime.getText()).toBe(expected);
    expect(parent.querySelectorAll("table tr")).toHaveLength(2);
    expect(parent.querySelectorAll("td")[1]?.textContent).toBe("新值");
    expect(runtime.status).toMatchObject({ dirty: true, canUndo: true, saveEligible: true });
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    expect(runtime.undo()).toBe(true);
    expect(runtime.getText()).toBe(input);
    expect(runtime.redo()).toBe(true);
    expect(runtime.getText()).toBe(expected);
    runtime.destroy();

    const reopened = runtimeFor(expected);
    expect(reopened.parent.querySelectorAll("td")[1]?.textContent).toBe("新值");
    expect(reopened.runtime.getText()).toBe(expected);
    reopened.runtime.destroy();
  });

  it("escapes a visible pipe only inside the edited table cell", () => {
    const input = fixture("02-cell-pipe", "input");
    const expected = fixture("02-cell-pipe", "expected");
    const { parent, runtime, view } = runtimeFor(input);
    const from = textPositionIn(view, "table_cell", (node) => node.textContent === "占位");

    view.dispatch(view.state.tr.insertText("A|B", from, from + "占位".length));

    expect(runtime.getText()).toBe(expected);
    expect(parent.querySelectorAll("td")[1]?.textContent).toBe("A|B");
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    runtime.destroy();
  });

  it("adds an empty row through the production table toolbar as one undo unit", () => {
    const input = fixture("03-add-row", "input");
    const expected = fixture("03-add-row", "expected");
    const { dom, parent, runtime, view } = runtimeFor(input);
    const selected = textPositionIn(view, "table_cell", (node) => node.textContent === "ready");
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, selected + "ready".length)));

    clickTableCommand(dom, parent, "add_row_after");

    expect(runtime.getText()).toBe(expected);
    expect(parent.querySelectorAll("tbody tr")).toHaveLength(2);
    expect(runtime.status).toMatchObject({ dirty: true, canUndo: true, saveEligible: true });
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    expect(runtime.undo()).toBe(true);
    expect(runtime.getText()).toBe(input);
    expect(runtime.redo()).toBe(true);
    expect(runtime.getText()).toBe(expected);
    runtime.destroy();
  });

  it("adds a column without reformatting existing table bytes", () => {
    const input = fixture("04-add-column", "input");
    const expected = fixture("04-add-column", "expected");
    const { dom, parent, runtime, view } = runtimeFor(input);
    const selected = textPositionIn(view, "table_cell", (node) => node.textContent === "好");
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, selected + 1)));

    clickTableCommand(dom, parent, "add_column_after");

    expect(runtime.getText()).toBe(expected);
    expect(parent.querySelectorAll("thead th")).toHaveLength(3);
    expect(parent.querySelectorAll("tbody td")).toHaveLength(3);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    runtime.destroy();
  });

  it("deletes one column while preserving the remaining marks and alignment", () => {
    const input = fixture("05-delete-column", "input");
    const expected = fixture("05-delete-column", "expected");
    const { dom, parent, runtime, view } = runtimeFor(input);
    const selected = textPositionIn(view, "table_cell", (node) => node.textContent === "ready");
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, selected)));

    clickTableCommand(dom, parent, "delete_column");

    expect(runtime.getText()).toBe(expected);
    expect(parent.querySelectorAll("thead th")).toHaveLength(1);
    expect(parent.querySelector("tbody td strong")?.textContent).toBe("api");
    expect(parent.querySelector<HTMLButtonElement>('[data-table-command="delete_column"]')?.disabled).toBe(true);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    runtime.destroy();
  });

  it("changes alignment by editing only the delimiter cell", () => {
    const input = fixture("06-align", "input");
    const expected = fixture("06-align", "expected");
    const { dom, parent, runtime, view } = runtimeFor(input);
    const selected = textPositionIn(view, "table_cell", (node) => node.textContent === "api");
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, selected)));

    clickTableCommand(dom, parent, "align_center");

    expect(runtime.getText()).toBe(expected);
    expect(parent.querySelector("thead th")?.getAttribute("style")).toContain("center");
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    runtime.destroy();
  });

  it("preserves a hidden extra source cell when editing a visible cell", () => {
    const input = fixture("07-hidden-extra-cell", "input");
    const expected = fixture("07-hidden-extra-cell", "expected");
    const { runtime, view } = runtimeFor(input);
    const from = textPositionIn(view, "table_cell", (node) => node.textContent === "api");

    view.dispatch(view.state.tr.insertText("app", from, from + 3));

    expect(runtime.getText()).toBe(expected);
    expect(runtime.getText()).toContain("| 隐藏保留 |");
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    runtime.destroy();
  });

  it("does not construct a table when header and delimiter columns mismatch", () => {
    const input = fixture("08-not-table", "input");
    const expected = fixture("08-not-table", "expected");
    const { parent, runtime, view } = runtimeFor(input);
    expect(parent.querySelector("table")).toBeNull();
    let from = -1;
    view.state.doc.descendants((node, pos) => {
      if (node.isText && node.text?.includes("说明。")) from = pos + node.text.indexOf("说明。");
    });
    expect(from).toBeGreaterThanOrEqual(0);

    view.dispatch(view.state.tr.insertText("说明！", from, from + "说明。".length));

    expect(runtime.getText()).toBe(expected);
    expect(parent.querySelector("table")).toBeNull();
    runtime.destroy();
  });

  it("toggles a real task checkbox by changing only its source state character", () => {
    const input = fixture("09-task-toggle", "input");
    const expected = fixture("09-task-toggle", "expected");
    const { dom, parent, runtime } = runtimeFor(input);
    const checkboxes = parent.querySelectorAll<HTMLInputElement>('input[type="checkbox"]');
    expect(checkboxes).toHaveLength(2);
    expect([...checkboxes].map((checkbox) => checkbox.checked)).toEqual([false, true]);
    expect(checkboxes[0].tabIndex).toBe(0);
    expect(checkboxes[0].getAttribute("aria-label")).toContain("中文");

    checkboxes[0].dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, cancelable: true }));

    expect(runtime.getText()).toBe(expected);
    expect(runtime.getText()).toContain("[X]");
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    expect(runtime.undo()).toBe(true);
    expect(runtime.getText()).toBe(input);
    expect(runtime.redo()).toBe(true);
    expect(runtime.getText()).toBe(expected);
    runtime.destroy();
  });

  it("creates an unchecked sibling task on Enter through the production keymap", () => {
    const input = fixture("10-task-enter", "input");
    const expected = fixture("10-task-enter", "expected");
    const { dom, parent, runtime, view } = runtimeFor(input);
    let end = -1;
    view.state.doc.descendants((node, pos) => {
      if (node.isText && node.text === "已完成") end = pos + node.nodeSize;
    });
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, end)));

    view.dom.dispatchEvent(new dom.window.KeyboardEvent("keydown", {
      key: "Enter",
      bubbles: true,
      cancelable: true,
    }));
    expect(runtime.getText()).toBe(expected);
    expect(parent.querySelectorAll('input[type="checkbox"]')).toHaveLength(2);
    expect(parent.querySelectorAll<HTMLInputElement>('input[type="checkbox"]')[1].checked).toBe(false);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    expect(runtime.undo()).toBe(true);
    expect(runtime.getText()).toBe(input);
    expect(runtime.redo()).toBe(true);
    expect(runtime.getText()).toBe(expected);
    runtime.destroy();
  });

  it("toggles a nested ordered task without changing indentation or numbering", () => {
    const input = fixture("11-nested-task", "input");
    const expected = fixture("11-nested-task", "expected");
    const { dom, parent, runtime } = runtimeFor(input);
    const checkbox = [...parent.querySelectorAll<HTMLInputElement>('input[type="checkbox"]')]
      .find((candidate) => candidate.getAttribute("aria-label")?.includes("子项"));
    expect(checkbox).toBeDefined();

    checkbox!.dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, cancelable: true }));

    expect(runtime.getText()).toBe(expected);
    expect(parent.querySelectorAll('input[type="checkbox"]')).toHaveLength(3);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    runtime.destroy();
  });

  it("renders no fake checkbox for code or ordinary task-like text", () => {
    const input = fixture("12-task-not-code", "input");
    const expected = fixture("12-task-not-code", "expected");
    const { dom, parent, runtime } = runtimeFor(input);
    const checkboxes = parent.querySelectorAll<HTMLInputElement>('input[type="checkbox"]');
    expect(checkboxes).toHaveLength(1);
    expect(parent.querySelector("code")?.textContent).toContain("- [ ] 代码示例");

    checkboxes[0].dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, cancelable: true }));

    expect(runtime.getText()).toBe(expected);
    expect(runtime.getText()).toContain("- [ ] 代码示例");
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    runtime.destroy();
  });

  it("uses Tab for no-history cell navigation and adds one row at the final cell", () => {
    const input = fixture("03-add-row", "input");
    const expected = fixture("03-add-row", "expected");
    const { dom, runtime, view } = runtimeFor(input);
    const first = textPositionIn(view, "table_cell", (node) => node.textContent === "api");
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, first)));
    const navigate = new dom.window.KeyboardEvent("keydown", { key: "Tab", bubbles: true, cancelable: true });

    view.dom.dispatchEvent(navigate);

    expect(navigate.defaultPrevented).toBe(true);
    expect(runtime.getText()).toBe(input);
    expect(runtime.status).toMatchObject({ dirty: false, canUndo: false });
    const last = textPositionIn(view, "table_cell", (node) => node.textContent === "ready");
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, last + "ready".length)));

    view.dom.dispatchEvent(new dom.window.KeyboardEvent("keydown", {
      key: "Tab",
      bubbles: true,
      cancelable: true,
    }));

    expect(runtime.getText()).toBe(expected);
    expect(runtime.status).toMatchObject({ dirty: true, canUndo: true });
    expect(view.state.selection.$from.parent.type.name).toBe("table_cell");
    expect(view.state.selection.$from.parent.textContent).toBe("");
    runtime.destroy();
  });

  it("allows normal Backspace deletion within one cell", () => {
    const raw = "| A | B |\n| --- | --- |\n| 甲乙 | 丙 |\n";
    const { dom, runtime, view } = runtimeFor(raw);
    const start = textPositionIn(view, "table_cell", node => node.textContent === "甲乙");
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, start + 1, start)));
    view.dom.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Backspace", bubbles: true, cancelable: true }));

    expect(runtime.snapshotText()).toEqual({ ok: true, value: "| A | B |\n| --- | --- |\n| 乙 | 丙 |\n" });
    expect(runtime.undo()).toBe(true);
    expect(runtime.getText()).toBe(raw);
    runtime.destroy();
  });

  it.each([
    ["Backspace", "甲", 0, "甲", 0],
    ["Delete", "乙", 1, "乙", 1],
    ["Backspace", "乙", 1, "甲", 0],
    ["Delete", "甲", 0, "乙", 1],
    ["Backspace", "甲", 0, "下文", 1],
    ["Backspace", "下文", 1, "乙", 0],
  ] as const)("consumes %s at a cell boundary or across cells (%s:%s → %s:%s)",
    (key, first, firstOffset, last, lastOffset) => {
      const raw = "| A | B |\r\n| --- | --- |\r\n| 甲 | 乙 |\r\n\r\n下文\n";
      const { dom, runtime, view } = runtimeFor(raw);
      const position = (text: string) => textPositionIn(view, text === "下文" ? "paragraph" : "table_cell",
        node => node.textContent === text);
      const selection = TextSelection.create(view.state.doc, position(first) + firstOffset, position(last) + lastOffset);
      view.dispatch(view.state.tr.setSelection(selection));
      const event = new dom.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true });

      view.dom.dispatchEvent(event);

      expect(event.defaultPrevented).toBe(true);
      expect(view.state.selection.eq(selection)).toBe(true);
      expect(runtime.status).toMatchObject({ dirty: false, canUndo: false, unresolved: false });
      expect(runtime.snapshotText()).toEqual({ ok: true, value: raw });
      runtime.destroy();
    });

  it("materializes only the necessary pipe when first editing a missing data cell", () => {
    const input = "| A | B |\n| --- | --- |\n| only |\n";
    const expected = "| A | B |\n| --- | --- |\n| only | new |\n";
    const { runtime, view } = runtimeFor(input);
    const cells: Array<{ pos: number; text: string }> = [];
    view.state.doc.descendants((node, pos) => {
      if (node.type.name === "table_cell") cells.push({ pos: pos + 1, text: node.textContent });
    });
    expect(cells.map((cell) => cell.text)).toEqual(["only", ""]);

    view.dispatch(view.state.tr.insertText("new", cells[1].pos));

    expect(runtime.getText()).toBe(expected);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    runtime.destroy();
  });

  it("edits a table without outer pipes and preserves inline code, links and escapes", () => {
    const input = "名称 | 说明\n--- | ---\n`a\\|b` | [旧值](./x) 与 A\\|B\n";
    const expected = "名称 | 说明\n--- | ---\n`a\\|b` | [新值](./x) 与 A\\|B\n";
    const { parent, runtime, view } = runtimeFor(input);
    const from = textPositionIn(view, "table_cell", (node) => node.textContent.includes("旧值"));

    view.dispatch(view.state.tr.insertText("新", from, from + 1));
    expect(runtime.getText()).toBe(expected);
    expect(parent.querySelector("td code")?.textContent).toBe("a|b");
    expect(parent.querySelector("td a")?.getAttribute("href")).toBe("./x");
    expect(parent.querySelectorAll("td")[1]?.textContent).toContain("A|B");
    runtime.destroy();
  });

  it("exits a list when Enter is pressed on an empty task", () => {
    const input = "- [ ] ";
    const { dom, parent, runtime, view } = runtimeFor(input);
    let caret = -1;
    view.state.doc.descendants((node, pos) => {
      if (node.type.name === "paragraph" && node.content.size === 0) caret = pos + 1;
    });
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, caret)));

    view.dom.dispatchEvent(new dom.window.KeyboardEvent("keydown", {
      key: "Enter",
      bubbles: true,
      cancelable: true,
    }));

    expect(runtime.getText()).toBe("");
    expect(parent.querySelector('input[type="checkbox"]')).toBeNull();
    expect(view.state.doc.firstChild?.type.name).toBe("paragraph");
    expect(runtime.undo()).toBe(true);
    expect(runtime.getText()).toBe(input);
    runtime.destroy();
  });

  it("toggles a focused task checkbox with Space and rejects it during composition", () => {
    const input = "- [ ] 中文\n";
    const { dom, parent, runtime, view } = runtimeFor(input);
    let checkbox = parent.querySelector<HTMLInputElement>('input[type="checkbox"]')!;
    checkbox.focus();

    checkbox.dispatchEvent(new dom.window.KeyboardEvent("keydown", {
      key: " ", bubbles: true, cancelable: true,
    }));

    expect(runtime.getText()).toBe("- [x] 中文\n");
    checkbox = parent.querySelector<HTMLInputElement>('input[type="checkbox"]')!;
    view.dom.dispatchEvent(new dom.window.CompositionEvent("compositionstart", { bubbles: true }));
    checkbox.dispatchEvent(new dom.window.KeyboardEvent("keydown", {
      key: " ", bubbles: true, cancelable: true,
    }));
    expect(runtime.getText()).toBe("- [x] 中文\n");
    expect(checkbox.checked).toBe(true);
    view.dom.dispatchEvent(new dom.window.CompositionEvent("compositionend", { bubbles: true }));
    runtime.destroy();
  });

  it("does not consume table Tab or toolbar commands during composition", () => {
    const input = fixture("03-add-row", "input");
    const { dom, parent, runtime, view } = runtimeFor(input);
    const last = textPositionIn(view, "table_cell", (node) => node.textContent === "ready");
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, last)));
    view.dom.focus();
    view.dom.dispatchEvent(new dom.window.CompositionEvent("compositionstart", { bubbles: true }));
    const tab = new dom.window.KeyboardEvent("keydown", { key: "Tab", bubbles: true, cancelable: true });

    view.dom.dispatchEvent(tab);
    const button = parent.querySelector<HTMLButtonElement>('[data-table-command="add_row_after"]')!;
    const pointer = new dom.window.Event("pointerdown", { bubbles: true, cancelable: true });
    button.dispatchEvent(pointer);
    button.dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, cancelable: true }));

    expect(tab.defaultPrevented).toBe(false);
    expect(pointer.defaultPrevented).toBe(true);
    expect(runtime.getText()).toBe(input);
    expect(runtime.status.canUndo).toBe(false);
    view.dom.dispatchEvent(new dom.window.CompositionEvent("compositionend", { bubbles: true }));
    runtime.destroy();
  });

  it.each([
    { key: "Enter", offset: 1 },
    { key: "Enter", offset: 1, shiftKey: true },
    { key: "Backspace", offset: 0 },
    { key: "Delete", offset: 1 },
  ])("passes $key (Shift: $shiftKey) through during IME or with unbound modifiers", ({ key, offset, shiftKey }) => {
    const raw = "| A | B |\n| --- | --- |\n| 甲 | 乙 |\n";
    const { dom, runtime, view } = runtimeFor(raw);
    const start = textPositionIn(view, "table_cell", node => node.textContent === "乙");
    const selection = TextSelection.create(view.state.doc, start + offset);
    view.dispatch(view.state.tr.setSelection(selection));
    const keyboard = (options: KeyboardEventInit = {}) =>
      new dom.window.KeyboardEvent("keydown", { key, shiftKey, bubbles: true, cancelable: true, ...options });

    // Query the mounted editor handler directly to distinguish its decision
    // from ProseMirror and browser fallback handling of synthetic key events.
    const passthrough = [{ isComposing: true }, { keyCode: 229 }, { ctrlKey: true }, { altKey: true },
      ...(key === "Enter" ? [{ metaKey: true, altKey: true }] : [{ metaKey: true }])];
    for (const options of passthrough) {
      const event = keyboard(options);
      expect(view.someProp("handleKeyDown", handler => ({ handled: handler(view, event) })))
        .toEqual({ handled: false });
      expect(event.defaultPrevented).toBe(false);
    }

    view.dom.dispatchEvent(new dom.window.CompositionEvent("compositionstart", { bubbles: true }));
    const event = keyboard();
    view.dom.dispatchEvent(event);
    expect(event.defaultPrevented).toBe(false);
    expect(view.state.selection.eq(selection)).toBe(true);
    expect(runtime.getText()).toBe(raw);
    expect(runtime.status).toMatchObject({ canUndo: false, hasUnresolvedIntent: false });
    view.dom.dispatchEvent(new dom.window.CompositionEvent("compositionend", { bubbles: true }));
    expect(view.someProp("handleKeyDown", handler => ({ handled: handler(view, keyboard()) })))
      .toEqual({ handled: false });
    runtime.destroy();
  });

  it("deletes the final data row while keeping a valid header-only table", () => {
    const input = "| A | B |\n| --- | --- |\n| x | y |\n";
    const expected = "| A | B |\n| --- | --- |\n";
    const { dom, parent, runtime, view } = runtimeFor(input);
    const selected = textPositionIn(view, "table_cell", (node) => node.textContent === "x");
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, selected)));

    clickTableCommand(dom, parent, "delete_row");

    expect(runtime.getText()).toBe(expected);
    expect(parent.querySelectorAll("thead tr")).toHaveLength(1);
    expect(parent.querySelectorAll("tbody tr")).toHaveLength(0);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    runtime.destroy();
  });

  it.each([
    ["| A | B |\r\n| --- | --- |\r\n| 一 | 二 |\n\n下文  \r\n", "| A | B |\r\n| --- | --- |\r\n\n下文  \r\n"],
    ["| A | B |\r\n| --- | --- |\n| 一 | 二 |\r\n\n下文  \r\n", "| A | B |\r\n| --- | --- |\n\n下文  \r\n"],
    ["| A | B |\n| --- | --- |\n| 留 | 旧 |\r\n| 一 | 二 |\n", "| A | B |\n| --- | --- |\n| 留 | 旧 |\r\n"],
    ["| A | B |\n| --- | --- |\r\n| 一 | 二 |", "| A | B |\n| --- | --- |"],
  ])("keeps the surviving row's own newline when deleting the final row", (raw, expected) => {
    const { dom, parent, runtime, view } = runtimeFor(raw);
    const selected = textPositionIn(view, "table_cell", node => node.textContent === "二");
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, selected + 1, selected)));
    clickTableCommand(dom, parent, "delete_row");
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    expect(runtime.undo()).toBe(true);
    expect(runtime.getText()).toBe(raw);
    expect(runtime.status.canUndo).toBe(false);
    expect(runtime.directedSelection.selectionAnchor - runtime.directedSelection.selectionHead).toBe(1);
    expect(runtime.redo()).toBe(true);
    expect(runtime.getText()).toBe(expected);
    runtime.destroy();
  });

  it("inserts a reachable default two-column table into an empty document", () => {
    const expected = "| 列 1 | 列 2 |\n| --- | --- |\n|  |  |";
    const { parent, runtime } = runtimeFor("");

    expect(runtime.insertTable()).toBe(true);

    expect(runtime.getText()).toBe(expected);
    expect(parent.querySelectorAll("th")).toHaveLength(2);
    expect(parent.querySelectorAll("td")).toHaveLength(2);
    expect(runtime.status).toMatchObject({ dirty: true, canUndo: true, saveEligible: true });
    expect(runtime.undo()).toBe(true);
    expect(runtime.getText()).toBe("");
    runtime.destroy();
  });

  it.each([
    ["ArrowDown", { key: "ArrowDown" }, "table_cell", false],
    ["ArrowUp", { key: "ArrowUp" }, "table_header", true],
    ["Mod-Enter", { key: "Enter", metaKey: true }, "table_header", false],
    ["Mod-Shift-Enter", { key: "Enter", metaKey: true, shiftKey: true }, "table_cell", true],
  ] as const)("escapes a newly inserted table with %s and writes outside it", (_name, keyInit, cellType, before) => {
    const editor = runtimeFor("");
    const { dom, runtime, view } = editor;
    expect(runtime.insertTable()).toBe(true);
    const raw = "| 列 1 | 列 2 |\n| --- | --- |\n|  |  |";
    const cell = textPositionIn(view, cellType, () => true);
    const selection = TextSelection.create(view.state.doc, cell);
    view.dispatch(view.state.tr.setSelection(selection));

    const key = new dom.window.KeyboardEvent("keydown", { ...keyInit, bubbles: true, cancelable: true });
    view.dom.dispatchEvent(key);

    expect(key.defaultPrevented).toBe(true);
    expect(view.state.selection.$head.parent.type.name).toBe("paragraph");
    expect(runtime.status).toMatchObject({ saveEligible: true, unresolved: false });
    expect(runtime.snapshotText()).toEqual({ ok: true, value: before ? `\n\n${raw}` : `${raw}\n\n` });
    expect(runtime.undo()).toBe(true);
    expect(runtime.getText()).toBe(raw);
    expect(editor.view.state.selection.eq(selection)).toBe(true);
    expect(runtime.redo()).toBe(true);

    const prose = before ? "前置正文" : "后续正文";
    editor.view.dispatch(editor.view.state.tr.insertText(prose));
    const typed = before ? `${prose}\n\n${raw}` : `${raw}\n\n${prose}`;
    expect(runtime.snapshotText()).toEqual({ ok: true, value: typed });
    const doc = parse(typed).doc;
    expect(doc.childCount).toBe(2);
    expect(doc.child(before ? 1 : 0).eq(selection.$head.node(1))).toBe(true);
    expect(doc.child(before ? 0 : 1).type.name).toBe("paragraph");
    expect(doc.child(before ? 0 : 1).textContent).toBe(prose);
    expect(runtime.undo()).toBe(true);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: raw });
    expect(editor.view.state.selection.eq(selection)).toBe(true);
    expect(runtime.redo()).toBe(true);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: typed });
    runtime.destroy();
  });

  it.each([
    ["after", false, "前文\r\n\r\n| A |\r\n| --- |\r\n| 值 |\r\n\r\n\r\n后文", "前文\r\n\r\n| A |\r\n| --- |\r\n| 值 |\r\n\r\n新正文\r\n\r\n后文"],
    ["before", true, "前文\r\n\r\n\r\n| A |\r\n| --- |\r\n| 值 |\r\n\r\n后文", "前文\r\n\r\n新正文\r\n\r\n| A |\r\n| --- |\r\n| 值 |\r\n\r\n后文"],
  ] as const)("separates prose on both sides of the new paragraph %s a middle table", (_name, shiftKey, blank, typed) => {
    const raw = "前文\r\n\r\n| A |\r\n| --- |\r\n| 值 |\r\n\r\n后文";
    const { dom, runtime, view } = runtimeFor(raw);
    const cell = textPositionIn(view, "table_cell", () => true);
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, cell)));
    const key = new dom.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, shiftKey, bubbles: true, cancelable: true });
    view.dom.dispatchEvent(key);

    expect(key.defaultPrevented).toBe(true);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: blank });
    view.dispatch(view.state.tr.insertText("新正文"));
    expect(runtime.snapshotText()).toEqual({ ok: true, value: typed });
    expect(parse(typed).doc.child(shiftKey ? 1 : 2).textContent).toBe("新正文");
    expect(runtime.undo()).toBe(true);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: raw });
    runtime.destroy();
  });

  it.each([
    ["above", 50, true],
    ["below", 180, false],
  ] as const)("escapes a newly inserted table by clicking canvas %s it", (_name, clientY, before) => {
    const editor = runtimeFor("");
    const { dom, runtime, view } = editor;
    expect(runtime.insertTable()).toBe(true);
    const raw = "| 列 1 | 列 2 |\n| --- | --- |\n|  |  |";
    const shell = editor.parent.querySelector<HTMLElement>(".inkora-table-shell")!;
    vi.spyOn(shell, "getBoundingClientRect").mockReturnValue(new dom.window.DOMRect(30, 70, 160, 85));
    const selection = view.state.selection;
    const press = new dom.window.MouseEvent("mousedown", { clientY, button: 0, bubbles: true, cancelable: true });

    view.dom.dispatchEvent(press);

    expect(press.defaultPrevented).toBe(true);
    expect(view.hasFocus()).toBe(true);
    expect(view.state.selection.$head.parent.type.name).toBe("paragraph");
    expect(runtime.snapshotText()).toEqual({ ok: true, value: before ? `\n\n${raw}` : `${raw}\n\n` });
    const prose = before ? "前置正文" : "后续正文";
    view.dispatch(view.state.tr.insertText(prose));
    const typed = before ? `${prose}\n\n${raw}` : `${raw}\n\n${prose}`;
    expect(runtime.snapshotText()).toEqual({ ok: true, value: typed });
    expect(runtime.status).toMatchObject({ saveEligible: true, unresolved: false });
    expect(parse(typed).doc.child(before ? 0 : 1).type.name).toBe("paragraph");
    expect(runtime.undo()).toBe(true);
    expect(editor.view.state.selection.eq(selection)).toBe(true);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: raw });
    expect(runtime.redo()).toBe(true);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: typed });
    runtime.destroy();
  });

  it.each([
    ["first table", "ArrowUp", "table_header", "\uFEFF| A |\r\n| --- |\r\n| 值 |\r\n", "\uFEFF\r\n\r\n| A |\r\n| --- |\r\n| 值 |\r\n", "\uFEFF新正文\r\n\r\n| A |\r\n| --- |\r\n| 值 |\r\n"],
    ["last table with a terminator", "ArrowDown", "table_cell", "\uFEFF| A |\r\n| --- |\r\n| 值 |\r\n", "\uFEFF| A |\r\n| --- |\r\n| 值 |\r\n\r\n", "\uFEFF| A |\r\n| --- |\r\n| 值 |\r\n\r\n新正文"],
    ["last table with no terminator", "ArrowDown", "table_cell", "\uFEFF| A |\r\n| --- |\r\n| 值 |", "\uFEFF| A |\r\n| --- |\r\n| 值 |\r\n\r\n", "\uFEFF| A |\r\n| --- |\r\n| 值 |\r\n\r\n新正文"],
  ] as const)("preserves BOM and CRLF when escaping from the %s", (_name, key, cellType, raw, blank, typed) => {
    const editor = runtimeFor(raw);
    const { dom, runtime, view } = editor;
    const cell = textPositionIn(view, cellType, () => true);
    const selection = TextSelection.create(view.state.doc, cell);
    view.dispatch(view.state.tr.setSelection(selection));
    // The DOM layout seam reports the selected visual line in the cell.
    vi.spyOn(view, "endOfTextblock").mockReturnValue(true);
    view.dom.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true }));

    expect(runtime.snapshotText()).toEqual({ ok: true, value: blank });
    view.dispatch(view.state.tr.insertText("新正文"));
    expect(runtime.snapshotText()).toEqual({ ok: true, value: typed });
    expect(runtime.undo()).toBe(true);
    expect(editor.view.state.selection.eq(selection)).toBe(true);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: raw });
    expect(runtime.redo()).toBe(true);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: typed });
    runtime.destroy();
  });

  it.each([
    ["nonterminal table", "| A |\n| --- |\n| 下 |\n\n正文", "table_cell", "ArrowDown", false],
    ["noninitial table", "正文\n\n| A |\n| --- |\n| 下 |", "table_header", "ArrowUp", false],
    ["nonterminal row", "| A |\n| --- |\n| 下 |", "table_header", "ArrowDown", false],
    ["noninitial row", "| A |\n| --- |\n| 下 |", "table_cell", "ArrowUp", false],
    ["wrapped cell above its last visual line", "| A |\n| --- |\n| 下 |", "table_cell", "ArrowDown", false],
    ["noncollapsed selection", "| A |\n| --- |\n| 下 |", "table_cell", "ArrowDown", true],
    ["nested table", "> | A |\n> | --- |\n> | 下 |", "table_cell", "Enter", false],
  ] as const)("leaves normal key handling available in a %s", (name, raw, cellType, key, selectText) => {
    const { dom, runtime, view } = runtimeFor(raw);
    const cell = textPositionIn(view, cellType, () => true);
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, cell, cell + Number(selectText))));
    const endOfTextblock = vi.spyOn(view, "endOfTextblock").mockReturnValue(false);
    const event = new dom.window.KeyboardEvent("keydown", { key, metaKey: key === "Enter" });
    const handled = view.someProp("handleKeyDown", handler => handler(view, event));

    expect(handled).toBeUndefined();
    if (name === "wrapped cell above its last visual line") expect(endOfTextblock).toHaveBeenCalledWith("down");
    expect(runtime.snapshotText()).toEqual({ ok: true, value: raw });
    expect(runtime.status.canUndo).toBe(false);
    runtime.destroy();
  });

  it("ignores non-primary, modified, near-edge and table-content presses", () => {
    const raw = "| A |\n| --- |\n| 下 |";
    const { dom, parent, runtime, view } = runtimeFor(raw);
    const shell = parent.querySelector<HTMLElement>(".inkora-table-shell")!;
    vi.spyOn(shell, "getBoundingClientRect").mockReturnValue(new dom.window.DOMRect(30, 70, 160, 85));
    // JSDOM does not implement ProseMirror's default coordinate hit-testing.
    vi.spyOn(view, "posAtCoords").mockReturnValue(null);
    for (const [target, options] of [
      [view.dom, { clientY: 66 }], [view.dom, { clientY: 159 }],
      [view.dom, { button: 2, clientY: 180 }], [view.dom, { shiftKey: true, clientY: 180 }],
      [shell.querySelector("button")!, { clientY: 180 }], [shell.querySelector("td")!, { clientY: 180 }],
    ] as const) {
      const press = new dom.window.MouseEvent("mousedown", { ...options, bubbles: true, cancelable: true });
      target.dispatchEvent(press);
      expect(press.defaultPrevented).toBe(false);
    }
    expect(runtime.snapshotText()).toEqual({ ok: true, value: raw });
    expect(runtime.status.canUndo).toBe(false);
    runtime.destroy();
  });

  it("leaves all table exits to the input method during composition", async () => {
    const raw = "| A |\n| --- |\n| 下 |";
    const { dom, parent, runtime, view } = runtimeFor(raw);
    vi.spyOn(parent.querySelector<HTMLElement>(".inkora-table-shell")!, "getBoundingClientRect")
      .mockReturnValue(new dom.window.DOMRect(30, 70, 160, 85));
    vi.spyOn(view, "posAtCoords").mockReturnValue(null);
    const header = textPositionIn(view, "table_header", () => true);
    const body = textPositionIn(view, "table_cell", () => true);
    const keyInCell = (pos: number, init: KeyboardEventInit) => {
      view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
      const event = new dom.window.KeyboardEvent("keydown", { ...init, bubbles: true, cancelable: true });
      view.dom.dispatchEvent(event);
      expect(event.defaultPrevented).toBe(false);
    };
    keyInCell(body, { key: "Enter", metaKey: true, keyCode: 229 });
    keyInCell(header, { key: "ArrowUp", isComposing: true });
    view.dom.dispatchEvent(new dom.window.Event("compositionstart", { bubbles: true }));
    keyInCell(body, { key: "ArrowDown" });
    keyInCell(header, { key: "Enter", metaKey: true, shiftKey: true });
    const press = new dom.window.MouseEvent("mousedown", { clientY: 180, bubbles: true, cancelable: true });
    view.dom.dispatchEvent(press);
    expect(press.defaultPrevented).toBe(false);
    view.dom.dispatchEvent(new dom.window.Event("compositionend", { bubbles: true }));
    expect(await runtime.whenCompositionStable()).toBe(true);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: raw });
    expect(runtime.status.canUndo).toBe(false);
    runtime.destroy();
  });

  it("groups composed Chinese in the new paragraph with the escape for undo", async () => {
    const raw = "| A |\n| --- |\n| 下 |\n\n下文";
    const editor = runtimeFor(raw);
    const { dom, runtime, view } = editor;
    const cell = textPositionIn(view, "table_cell", () => true);
    const selection = TextSelection.create(view.state.doc, cell);
    view.dispatch(view.state.tr.setSelection(selection));
    view.dom.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, bubbles: true, cancelable: true }));
    const pos = view.state.selection.head;
    view.dom.dispatchEvent(new dom.window.Event("compositionstart", { bubbles: true }));
    view.dispatch(view.state.tr.insertText("houxu").setMeta("composition", 184));
    view.dispatch(view.state.tr.insertText("后续正文", pos, pos + 5).setMeta("composition", 184));
    view.dom.dispatchEvent(new dom.window.Event("compositionend", { bubbles: true }));

    expect(await runtime.whenCompositionStable()).toBe(true);
    const expected = "| A |\n| --- |\n| 下 |\n\n后续正文\n\n下文";
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    expect(runtime.undo()).toBe(true);
    expect(editor.view.state.selection.eq(selection)).toBe(true);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: raw });
    expect(runtime.redo()).toBe(true);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    runtime.destroy();
  });

  it("inserts a new table after the current block with inherited CRLF", () => {
    const input = "第一段\r\n\r\n第二段\r\n";
    const table = "| 列 1 | 列 2 |\r\n| --- | --- |\r\n|  |  |";
    const expected = `第一段\r\n\r\n${table}\r\n\r\n第二段\r\n`;
    const { runtime, view } = runtimeFor(input);
    let caret = -1;
    view.state.doc.descendants((node, pos) => {
      if (node.isText && node.text === "第一段") caret = pos + 1;
    });
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, caret)));

    expect(runtime.insertTable()).toBe(true);

    expect(runtime.getText()).toBe(expected);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    expect(runtime.undo()).toBe(true);
    expect(runtime.getText()).toBe(input);
    runtime.destroy();
  });

  it("deletes a table explicitly instead of allowing a zero-column table", () => {
    const input = "| A |\n| --- |";
    const { dom, parent, runtime } = runtimeFor(input);
    expect(parent.querySelector<HTMLButtonElement>('[data-table-command="delete_column"]')?.disabled).toBe(true);

    clickTableCommand(dom, parent, "delete_table");

    expect(runtime.getText()).toBe("");
    expect(parent.querySelector("table")).toBeNull();
    expect(runtime.undo()).toBe(true);
    expect(runtime.getText()).toBe(input);
    runtime.destroy();
  });

  it.each([
    ["top level", "前段\n\n| A |\n| --- |\n\nnext\n", "前段\n\n\n\nnext\n", "前段\n\n\n\n新next\n"],
    ["list continuation", "- item\n\n  | A |\n  | --- |\n\n  next\n", "- item\n\n\n\n  next\n", "- item\n\n\n\n  新next\n"],
    ["quote", "> | A |\n> | --- |\n", "> \n", "> 新\n"],
    ["horizontal rule", "| A |\n| --- |\n\n***\n", "\n\n***\n", "新\n\n***\n"],
  ])("keeps an editable, source-bound caret after deleting a table in %s from the toolbar", (_name, raw, deleted, typed) => {
    const { dom, parent, runtime, view } = runtimeFor(raw);
    const cell = textPositionIn(view, "table_header", node => node.textContent === "A");
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, cell + 1, cell)));
    clickTableCommand(dom, parent, "delete_table");
    expect(runtime.getText()).toBe(deleted);
    expect(runtime.undo()).toBe(true);
    expect(runtime.getText()).toBe(raw);
    expect(runtime.status.canUndo).toBe(false);
    expect(runtime.directedSelection.selectionAnchor - runtime.directedSelection.selectionHead).toBe(1);
    expect(runtime.redo()).toBe(true);
    expect(runtime.getText()).toBe(deleted);
    const current = (runtime as unknown as { view: EditorView }).view;
    current.dispatch(current.state.tr.insertText("新"));
    expect(runtime.getText()).toBe(typed);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: typed });
    runtime.destroy();
  });

  it("edits task label marks and links without rebuilding the task marker", () => {
    const input = "- [ ] **旧值** 与 [链接](./target)\n";
    const expected = "- [ ] **新值** 与 [链接](./target)\n";
    const { parent, runtime, view } = runtimeFor(input);
    let from = -1;
    view.state.doc.descendants((node, pos) => {
      if (node.isText && node.text === "旧值") from = pos;
    });

    view.dispatch(view.state.tr.insertText("新值", from, from + 2));

    expect(runtime.getText()).toBe(expected);
    expect(parent.querySelector("li strong")?.textContent).toBe("新值");
    expect(parent.querySelector("li a")?.getAttribute("href")).toBe("./target");
    expect(parent.querySelector<HTMLInputElement>('input[type="checkbox"]')?.checked).toBe(false);
    runtime.destroy();
  });

  it("edits a table inside a blockquote without changing container prefixes", () => {
    const input = "> | A | B |\n> | --- | --- |\n> | x | y |\n";
    const expected = "> | A | B |\n> | --- | --- |\n> | x | z |\n";
    const { runtime, view } = runtimeFor(input);
    const from = textPositionIn(view, "table_cell", (node) => node.textContent === "y");

    view.dispatch(view.state.tr.insertText("z", from, from + 1));

    expect(runtime.getText()).toBe(expected);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    runtime.destroy();
  });

  it("edits a table inside a list item without changing indentation", () => {
    const input = "- 表格：\n\n  | A | B |\n  | --- | --- |\n  | x | y |\n";
    const expected = input.replace("| x | y |", "| x | z |");
    const { runtime, view } = runtimeFor(input);
    const from = textPositionIn(view, "table_cell", (node) => node.textContent === "y");

    view.dispatch(view.state.tr.insertText("z", from, from + 1));

    expect(runtime.getText()).toBe(expected);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    runtime.destroy();
  });

  it("adds a row inside a blockquote with the inherited container prefix", () => {
    const input = "> | A | B |\n> | --- | --- |\n> | x | y |\n";
    const expected = input.replace("> | x | y |", "> | x | y |\n> |  |  |");
    const { dom, parent, runtime, view } = runtimeFor(input);
    const selected = textPositionIn(view, "table_cell", (node) => node.textContent === "y");
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, selected)));

    clickTableCommand(dom, parent, "add_row_after");

    expect(runtime.getText()).toBe(expected);
    expect(parent.querySelectorAll("tbody tr")).toHaveLength(2);
    runtime.destroy();
  });

  it("pastes basic visible text into one cell without losing a pipe", () => {
    const input = "| A | B |\n| --- | --- |\n| x | y |\n";
    const expected = "| A | B |\n| --- | --- |\n| x | A\\|B |\n";
    const { runtime, view } = runtimeFor(input);
    const from = textPositionIn(view, "table_cell", (node) => node.textContent === "y");
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, from, from + 1)));
    const transaction = createPasteTransaction(view.state, { kind: "plain_text", text: "A|B" });
    if (!transaction) throw new Error("Expected table paste transaction");

    view.dispatch(transaction);

    expect(runtime.getText()).toBe(expected);
    expect(view.state.selection.$from.parent.textContent).toBe("A|B");
    runtime.destroy();
  });

  it("keeps a backward cross-cell selection and edits whole Unicode graphemes", () => {
    const input = "| A | B |\r\n| --- | --- |\r\n| e\u0301 | 😀 |\r\n";
    const expected = input.replace("😀", "👩‍💻");
    const { runtime, view } = runtimeFor(input);
    const first = textPositionIn(view, "table_cell", (node) => node.textContent === "e\u0301");
    const second = textPositionIn(view, "table_cell", (node) => node.textContent === "😀");

    view.dispatch(view.state.tr.setSelection(TextSelection.create(
      view.state.doc,
      second + "😀".length,
      first,
    )));
    expect(view.state.selection.anchor).toBeGreaterThan(view.state.selection.head);
    expect(runtime.getText()).toBe(input);
    expect(runtime.status).toMatchObject({ dirty: false, canUndo: false });

    view.dispatch(view.state.tr.insertText("👩‍💻", second, second + "😀".length));

    expect(runtime.getText()).toBe(expected);
    expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
    runtime.destroy();
  });

  const frozenDrivers: Record<string, (context: ReturnType<typeof runtimeFor>) => void> = {
    "01-cell-crlf": ({ view }) => {
      const from = textPositionIn(view, "table_cell", (node) => node.textContent === "旧值");
      view.dispatch(view.state.tr.insertText("新值", from, from + 2));
    },
    "02-cell-pipe": ({ view }) => {
      const from = textPositionIn(view, "table_cell", (node) => node.textContent === "占位");
      view.dispatch(view.state.tr.insertText("A|B", from, from + 2));
    },
    "03-add-row": ({ dom, parent, view }) => {
      const pos = textPositionIn(view, "table_cell", (node) => node.textContent === "ready");
      view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
      clickTableCommand(dom, parent, "add_row_after");
    },
    "04-add-column": ({ dom, parent, view }) => {
      const pos = textPositionIn(view, "table_cell", (node) => node.textContent === "好");
      view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
      clickTableCommand(dom, parent, "add_column_after");
    },
    "05-delete-column": ({ dom, parent, view }) => {
      const pos = textPositionIn(view, "table_cell", (node) => node.textContent === "ready");
      view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
      clickTableCommand(dom, parent, "delete_column");
    },
    "06-align": ({ dom, parent, view }) => {
      const pos = textPositionIn(view, "table_cell", (node) => node.textContent === "api");
      view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos)));
      clickTableCommand(dom, parent, "align_center");
    },
    "07-hidden-extra-cell": ({ view }) => {
      const from = textPositionIn(view, "table_cell", (node) => node.textContent === "api");
      view.dispatch(view.state.tr.insertText("app", from, from + 3));
    },
    "08-not-table": ({ view }) => {
      let from = -1;
      view.state.doc.descendants((node, pos) => {
        if (node.isText && node.text?.includes("说明。")) from = pos + node.text.indexOf("说明。");
      });
      view.dispatch(view.state.tr.insertText("说明！", from, from + 3));
    },
    "09-task-toggle": ({ dom, parent }) => {
      parent.querySelector<HTMLInputElement>('input[type="checkbox"]')!
        .dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, cancelable: true }));
    },
    "10-task-enter": ({ dom, view }) => {
      let end = -1;
      view.state.doc.descendants((node, pos) => {
        if (node.isText && node.text === "已完成") end = pos + node.nodeSize;
      });
      view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, end)));
      view.dom.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    },
    "11-nested-task": ({ dom, parent }) => {
      const checkbox = [...parent.querySelectorAll<HTMLInputElement>('input[type="checkbox"]')]
        .find((candidate) => candidate.getAttribute("aria-label")?.includes("子项"))!;
      checkbox.dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, cancelable: true }));
    },
    "12-task-not-code": ({ dom, parent }) => {
      parent.querySelector<HTMLInputElement>('input[type="checkbox"]')!
        .dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, cancelable: true }));
    },
  };

  it.each(Object.keys(frozenDrivers))(
    "completes frozen %s through snapshot, source no-op, history and reopen",
    (id) => {
      const input = fixture(id, "input");
      const expected = fixture(id, "expected");
      const context = runtimeFor(input);
      frozenDrivers[id](context);
      const { parent, runtime } = context;
      expect(runtime.getText()).toBe(expected);
      expect(runtime.snapshotText()).toEqual({ ok: true, value: expected });
      const statusBeforeSource = runtime.status;
      expect(runtime.enterSourceMode()).toBe(true);
      expect(parent.querySelector<HTMLTextAreaElement>("textarea")?.value).toBe(expected.replace(/\r\n/g, "\n"));
      expect(runtime.cancelSourceDraft()).toBe(true);
      expect(runtime.getText()).toBe(expected);
      expect(runtime.status).toEqual(statusBeforeSource);
      runtime.markSaved(expected);
      expect(runtime.status.dirty).toBe(false);
      expect(runtime.undo()).toBe(true);
      expect(runtime.getText()).toBe(input);
      expect(runtime.status.dirty).toBe(true);
      expect(runtime.redo()).toBe(true);
      expect(runtime.getText()).toBe(expected);
      expect(runtime.status.dirty).toBe(false);
      runtime.destroy();

      const reopened = runtimeFor(expected);
      expect(reopened.runtime.getText()).toBe(expected);
      expect(reopened.runtime.snapshotText()).toEqual({ ok: true, value: expected });
      expect(reopened.runtime.status).toMatchObject({ dirty: false, canUndo: false, canRedo: false });
      reopened.runtime.destroy();
    },
  );

  it("rebuilds table and task nodes after an explicit source edit on the same raw document", () => {
    const input = "| A | B |\r\n| --- | --- |\r\n| old | y |\r\n\r\n- [ ] 任务\r\n";
    const expected = input.replace("old", "new").replace("[ ]", "[x]");
    const { dom, parent, runtime } = runtimeFor(input);
    expect(runtime.enterSourceMode()).toBe(true);
    const area = parent.querySelector<HTMLTextAreaElement>("textarea")!;
    area.value = area.value.replace("old", "new").replace("[ ]", "[x]");
    area.dispatchEvent(new dom.window.InputEvent("input", { bubbles: true }));

    expect(runtime.applySourceDraft()).toBe(true);
    expect(runtime.getText()).toBe(expected);
    expect(runtime.cancelSourceDraft()).toBe(true);
    expect(parent.querySelectorAll("td")[0]?.textContent).toBe("new");
    expect(parent.querySelector<HTMLInputElement>('input[type="checkbox"]')?.checked).toBe(true);
    expect(runtime.undo()).toBe(true);
    expect(runtime.getText()).toBe(input);
    expect(runtime.redo()).toBe(true);
    expect(runtime.getText()).toBe(expected);
    runtime.destroy();
  });

  it("rejects an outdated table-cell transaction without partially changing current raw", () => {
    const input = "| A | B |\n| --- | --- |\n| x | y |\n";
    const { runtime, view } = runtimeFor(input);
    const x = textPositionIn(view, "table_cell", (node) => node.textContent === "x");
    const y = textPositionIn(view, "table_cell", (node) => node.textContent === "y");
    const stale = view.state.tr.insertText("old", x, x + 1);
    view.dispatch(view.state.tr.insertText("new", y, y + 1));
    const current = input.replace("| x | y |", "| x | new |");
    const session = (runtime as unknown as { session: { dispatch(transaction: typeof stale): boolean; diagnostic: string } }).session;

    expect(session.dispatch(stale)).toBe(false);

    expect(runtime.getText()).toBe(current);
    expect(session.diagnostic).toContain("过期事务");
    expect(runtime.status.unresolved).toBe(true);
    runtime.destroy();
  });
});
