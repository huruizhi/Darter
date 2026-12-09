import { JSDOM } from "jsdom";
import { readFileSync } from "node:fs";
import { afterEach, describe, expect, it, vi } from "vitest";
import { analyzeDocument } from "./document-analysis";
import { SOURCE_BLOCK_FORMAT_COMMANDS } from "./bridge";
import { TABLE_MENU_COMMANDS } from "./table-commands";

const originalDocument = globalThis.document;
const originalWindow = globalThis.window;

interface SentMessage {
  protocolVersion: number;
  type: string;
  requestID?: string;
  state?: {
    documentID: string;
    revision: number;
    dirty: boolean;
    canUndo?: boolean;
    canRedo?: boolean;
    selectionAnchor?: number;
    selectionHead?: number;
    sourceDraftBinding?: unknown;
    taskListActive?: boolean;
    sourceHeadingLevel?: number;
    tableCommandBinding?: string;
    availableCommands?: string[];
  };
  [key: string]: unknown;
}

interface Harness {
  dom: JSDOM;
  sent: SentMessage[];
  contextMenus: unknown[];
  openedLinks: unknown[];
  receive(message: Record<string, unknown>): void;
  stateMessages(): SentMessage[];
  lastRevision(): number;
  panel(): HTMLElement;
  panelHeadings(): string[];
  panelStat(term: string): string;
  toggle(): HTMLButtonElement;
  editorHost(): HTMLElement;
  headingButtons(): HTMLButtonElement[];
  findBar(): HTMLElement;
  searchButton(): HTMLButtonElement;
  searchBody(): HTMLElement;
  searchQuery(): HTMLInputElement;
  searchCase(): HTMLInputElement;
  searchClose(): HTMLButtonElement;
  searchResultsText(): string;
  searchMatches(): HTMLElement[];
  typeSearchQuery(value: string): void;
  replacement(): HTMLInputElement;
  replaceSelected(): HTMLButtonElement;
  replaceAll(): HTMLButtonElement;
  sourceMode(): HTMLButtonElement;
  visualMode(): HTMLButtonElement;
  sourceApply(): HTMLButtonElement;
  sourceCancel(): HTMLButtonElement;
  insertTable(): HTMLButtonElement;
  linkEditor(): HTMLFormElement | null;
 }

// prosemirror-view 在 jsdom 下还需要这些全局（MutationObserver、raf、
// getComputedStyle 等）；只设 document/window 会让视图创建静默降级到 source 模式。
const domGlobals = [
  "getComputedStyle", "requestAnimationFrame", "cancelAnimationFrame",
  "MutationObserver", "ResizeObserver", "getSelection", "matchMedia",
  "Node", "Element", "HTMLElement", "Text", "DOMParser", "KeyboardEvent",
  "InputEvent", "MouseEvent", "CustomEvent", "FocusEvent", "DragEvent",
  "ClipboardEvent", "DataTransfer",
] as const;
let savedGlobals = new Map<string, unknown>();
const openedDoms: JSDOM[] = [];
const jsdomErrors: unknown[] = [];

async function bootMain(authorizeFootnote = () => Promise.resolve(true)): Promise<Harness> {
  const dom = new JSDOM("<!doctype html><main id='app'></main>", {
    pretendToBeVisual: true,
    url: "https://editor.local/",
  });
  openedDoms.push(dom);
  dom.virtualConsole.on("jsdomError", (error) => jsdomErrors.push(error));
  // jsdom 无布局几何。提供中性矩形让真实 PM 事务走完；这不是滚动验收。
  const rectangle = { top: 0, bottom: 0, left: 0, right: 0, width: 0, height: 0 };
  Object.defineProperty(dom.window.Range.prototype, "getClientRects", {
    configurable: true, value: () => [rectangle],
  });
  Object.defineProperty(dom.window.Range.prototype, "getBoundingClientRect", {
    configurable: true, value: () => rectangle,
  });
  dom.window.scrollBy = () => {};
  savedGlobals = new Map();
  for (const key of domGlobals) {
    const value = (dom.window as unknown as Record<string, unknown>)[key];
    if (value === undefined) continue;
    savedGlobals.set(key, (globalThis as unknown as Record<string, unknown>)[key]);
    Object.defineProperty(globalThis, key, { configurable: true, value });
  }
  Object.defineProperty(globalThis, "document", { configurable: true, value: dom.window.document });
  Object.defineProperty(globalThis, "window", { configurable: true, value: dom.window });
  const sent: SentMessage[] = [];
  const contextMenus: unknown[] = [];
  const openedLinks: unknown[] = [];
  (dom.window as unknown as { webkit: unknown }).webkit = {
    messageHandlers: {
      darter: { postMessage: (serialized: string): void => void sent.push(JSON.parse(serialized)) },
      darterContextMenu: { postMessage: (serialized: string): void => void contextMenus.push(JSON.parse(serialized)) },
      darterOpenLink: { postMessage: (serialized: string): void => void openedLinks.push(JSON.parse(serialized)) },
      darterTableCommand: { postMessage: (): Promise<boolean> => Promise.resolve(true) },
      darterFootnoteCommand: { postMessage: authorizeFootnote },
    },
  };
  // 动态导入例外：main.ts 有模块级副作用（查询 #app、注册 window.darter、
  // 发 ready），每个用例需经 resetModules 取全新实例，静态导入无法满足。
   vi.resetModules();
  await import("./main");
  const receive = (message: Record<string, unknown>): void => {
    dom.window.darter.receive(JSON.stringify({ protocolVersion: 1, ...message }));
  };
  const stateMessages = (): SentMessage[] => sent.filter((m) => m.type === "stateChanged");
  return {
    dom,
    sent,
    contextMenus,
    openedLinks,
    receive,
    stateMessages,
    lastRevision: () => (stateMessages().at(-1)?.state?.revision ?? 0) as number,
    panel: () => {
      const panel = dom.window.document.querySelector<HTMLElement>(".analysis-panel");
      if (!panel) throw new Error("Missing analysis panel");
      return panel;
    },
    panelHeadings: () =>
      Array.from(dom.window.document.querySelectorAll(".analysis-panel-heading")).map(
        (item) => item.textContent,
      ),
    panelStat: (term: string): string => {
      const terms = Array.from(dom.window.document.querySelectorAll(".analysis-panel-stats dt"));
      const index = terms.findIndex((node) => node.textContent === term);
      const values = dom.window.document.querySelectorAll(".analysis-panel-stats dd");
      return values[index]?.textContent ?? "";
    },
    toggle: () => {
      const button = dom.window.document.querySelector<HTMLButtonElement>(
        ".analysis-panel-toggle",
      );
      if (!button) throw new Error("Missing toggle button");
      return button;
    },
    editorHost: () => {
      const host = dom.window.document.querySelector<HTMLElement>(".editor-host");
      if (!host) throw new Error("Missing editor host");
      return host;
    },
    headingButtons: () => Array.from(
      dom.window.document.querySelectorAll<HTMLButtonElement>(".analysis-panel-heading"),
    ),
    findBar: () => {
      const bar = dom.window.document.querySelector<HTMLElement>(".find-bar");
      if (!bar) throw new Error("Missing find bar");
      return bar;
    },
    searchButton: () => {
      const button = dom.window.document.querySelector<HTMLButtonElement>(".search-toggle");
      if (!button) throw new Error("Missing search toggle");
      return button;
    },
    searchBody: () => {
      const body = dom.window.document.querySelector<HTMLElement>("#search-panel-body");
      if (!body) throw new Error("Missing search panel body");
      return body;
    },
    searchQuery: () =>
      dom.window.document.querySelector<HTMLInputElement>(".search-panel-query")!,
    searchCase: () =>
      dom.window.document.querySelector<HTMLInputElement>(".search-panel-case input")!,
    searchClose: () =>
      dom.window.document.querySelector<HTMLButtonElement>(".search-panel-close")!,
    searchResultsText: () =>
      dom.window.document.querySelector(".search-panel-results")?.textContent ?? "",
    searchMatches: () =>
      Array.from(dom.window.document.querySelectorAll<HTMLElement>(".search-panel-match")),
    typeSearchQuery: (value: string) => {
      const input = dom.window.document.querySelector<HTMLInputElement>(".search-panel-query");
      if (!input) throw new Error("Missing search query input");
      input.value = value;
      input.dispatchEvent(new dom.window.InputEvent("input", { bubbles: true }));
    },
    replacement: () => {
      const mode = dom.window.document.querySelector<HTMLSelectElement>(".search-panel-mode")!;
      if (mode.value !== "replace") {
        mode.value = "replace";
        mode.dispatchEvent(new dom.window.Event("change", { bubbles: true }));
      }
      return dom.window.document.querySelector<HTMLInputElement>(".search-panel-replacement")!;
    },
    replaceSelected: () => dom.window.document.querySelector<HTMLButtonElement>(".search-panel-replace-selected")!,
    replaceAll: () => dom.window.document.querySelector<HTMLButtonElement>(".search-panel-replace-all")!,
    sourceMode: () => dom.window.document.querySelector<HTMLButtonElement>(".editor-mode-source")!,
    visualMode: () => dom.window.document.querySelector<HTMLButtonElement>(".editor-mode-visual")!,
    sourceApply: () => dom.window.document.querySelector<HTMLButtonElement>(".source-draft-apply")!,
    sourceCancel: () => dom.window.document.querySelector<HTMLButtonElement>(".source-draft-cancel")!,
    insertTable: () => dom.window.document.querySelector<HTMLButtonElement>(".insert-table")!,
    linkEditor: () => dom.window.document.querySelector<HTMLFormElement>(".link-editor"),
  };
}

// 真实计时器例外：面板调度（jsdom window 上的 setTimeout 0）与 ProseMirror
// DOMObserver 的 requestAnimationFrame 都挂在 jsdom window 上，vi 假计时器
// 无法驱动；集成测试用有界真实等待。Promise.withResolvers 需 es2024 lib
// （仓库 tsconfig 较低且不在本任务允许修改范围），沿用 executor 形式。
const settle = (ms = 60): Promise<void> => new Promise((resolve) => setTimeout(resolve, ms));

it("原生命令切换源码和阅读宽度不改变字节、版本或历史", async () => {
  const h = await bootMain();
  const raw = "\uFEFF# 标题\r\n\r\n正文。\r\n";
  h.receive({ type: "loadDocument", requestID: "load-quiet", documentID: "quiet", revision: 4, text: raw });
  const command = (name: string, id: string) => h.receive({
    type: "executeCommand", requestID: id, documentID: "quiet", revision: 4, command: name,
  });
  command("sourceMode", "source-quiet");
  expect(h.editorHost().querySelector("textarea#editor")).not.toBeNull();
  expect(h.sent.at(-1)).toMatchObject({ type: "stateChanged", state: {
    revision: 4, dirty: false, canUndo: false, canRedo: false,
  } });
  command("readingWidth900", "width-wide");
  expect(h.dom.window.document.querySelector<HTMLElement>(".editor-workspace")?.style.getPropertyValue("--writing-width")).toBe("900px");
  command("visualMode", "visual-quiet");
  expect(h.editorHost().querySelector("textarea#editor")).toBeNull();
  command("readingWidth760", "width-original");
  expect(h.lastRevision()).toBe(4);
  h.receive({ type: "createSnapshot", requestID: "snap-quiet", documentID: "quiet", revision: 4 });
  await settle();
  expect(h.sent.find(message => message.requestID === "snap-quiet")).toMatchObject({ text: raw, revision: 4 });
});

it("原生 ⌘F 打开单行查找，最右侧唯一侧栏按钮展开左侧大纲且不切换模式", async () => {
  const h = await bootMain();
  const raw = "# 标题\r\n\r\n正文。\r\n";
  h.receive({ type: "loadDocument", requestID: "chrome-load", documentID: "chrome", revision: 2, text: raw });
  await settle();
  h.receive({ type: "queryState", requestID: "chrome-observe", observeCommands: true });
  h.receive({ type: "executeCommand", requestID: "chrome-find", documentID: "chrome", revision: 2,
    command: "find" });

  expect(h.searchBody().hidden).toBe(false);
  expect(h.dom.window.document.activeElement).toBe(h.searchQuery());
  expect(h.dom.window.document.querySelector<HTMLSelectElement>(".search-panel-mode")?.value).toBe("find");
  expect(h.dom.window.document.querySelector<HTMLElement>(".search-panel-replacement-controls")?.hidden)
    .toBe(true);
  expect(h.dom.window.document.querySelector<HTMLElement>(".search-panel-results")?.hidden).toBe(true);
  expect(h.dom.window.document.documentElement.classList.contains("native-chrome")).toBe(true);

  const stats = h.dom.window.document.querySelector<HTMLButtonElement>(".analysis-stats-toggle")!;
  expect(stats.textContent).toContain("1 分钟");
  stats.click();
  const popover = h.dom.window.document.querySelector<HTMLElement>(".analysis-stats-popover")!;
  expect(popover.hidden).toBe(false);
  expect(popover.textContent).toContain("行数4");
  expect(popover.textContent).toContain("字数");
  expect(popover.textContent).toContain("字符数");

  h.searchClose().click();
  const tools = h.dom.window.document.querySelector<HTMLElement>(".editor-corner-tools")!;
  const buttons = Array.from(tools.children).filter(node => node.tagName === "BUTTON");
  expect(buttons).toEqual([stats, h.toggle()]);
  expect(tools.querySelector(".corner-mode-toggle")).toBeNull();
  expect(tools.querySelector(".corner-icon-outline")).toBeNull();
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  editor.focus();
  const before = h.sent.length;
  const sidebar = h.toggle();
  const pointer = new h.dom.window.Event("pointerdown", { bubbles: true, cancelable: true });
  sidebar.dispatchEvent(pointer);
  expect(pointer.defaultPrevented).toBe(true);
  sidebar.click();
  expect(h.panel().classList.contains("analysis-panel-collapsed")).toBe(false);
  expect(sidebar.getAttribute("aria-expanded")).toBe("true");
  expect(sidebar.getAttribute("aria-label")).toBe("收起大纲");
  expect(h.editorHost().querySelector("textarea#editor")).toBeNull();
  expect(h.dom.window.document.activeElement).toBe(editor);
  sidebar.click();
  expect(h.panel().classList.contains("analysis-panel-collapsed")).toBe(true);
  expect(sidebar.getAttribute("aria-expanded")).toBe("false");
  expect(h.sent).toHaveLength(before);

  h.receive({ type: "createSnapshot", requestID: "chrome-snapshot", documentID: "chrome", revision: 2 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw, revision: 2 });
  expect(h.lastRevision()).toBe(2);

  const css = readFileSync(new URL("./style.css", import.meta.url), "utf8");
  expect(css).toMatch(/\.native-chrome[\s\S]*\.search-toggle\s*\{\s*display:\s*none/s);
});

it("可视快捷键只清除有向选区中的行内标记，撤销恢复定界符", async () => {
  const h = await bootMain();
  const documentID = "clear-inline-visual";
  const raw = "## __甲乙__ _丙_ ~~丁~~ `` 戊 `` [己庚](./a)\r\n\r\n__保留__  \n";
  h.receive({ type: "loadDocument", requestID: "clear-inline-load", documentID, revision: 0, text: raw });
  const view = h.editorHost().querySelector<HTMLElement>("#editor")!;
  view.focus();
  const selection = h.dom.window.getSelection()!;
  selection.setBaseAndExtent(view.querySelector("h2 a")!.firstChild!, 1,
    view.querySelector("h2 strong")!.firstChild!, 1);
  document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  const key = new h.dom.window.KeyboardEvent("keydown", { key: "\\", metaKey: true, bubbles: true, cancelable: true });
  view.dispatchEvent(key);
  expect(key.defaultPrevented).toBe(true);
  h.receive({ type: "createSnapshot", requestID: "clear-inline-snapshot", documentID, revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({
    type: "snapshotReady", text: "## **甲**乙 丙 丁 戊 己[庚](./a)\r\n\r\n__保留__  \n",
  });
  expect(selection.toString()).toBe("乙 丙 丁 戊 己");
  h.receive({ type: "executeCommand", requestID: "undo-clear-inline", command: "undo", documentID, revision: 1 });
  h.receive({ type: "createSnapshot", requestID: "undo-clear-inline-snapshot", documentID, revision: 2 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw });
  expect(selection.toString()).toBe("乙 丙 丁 戊 己");
  expect(selection.anchorNode?.parentElement?.tagName).toBe("A");
  expect(selection.focusNode?.parentElement?.tagName).toBe("STRONG");
});

it("可视清除保留局部引用式链接的目标、标题和共享定义字节", async () => {
  const h = await bootMain();
  const documentID = "clear-inline-reference";
  const raw = "前 [甲乙丙] 后\r\n\r\n[甲乙丙]: <./目标> '标题'\n";
  h.receive({ type: "loadDocument", requestID: "clear-reference-load", documentID, revision: 0, text: raw });
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  editor.focus();
  const label = editor.querySelector("a")!.firstChild!;
  h.dom.window.getSelection()!.setBaseAndExtent(label, 2, label, 1);
  document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  h.receive({ type: "queryState", requestID: "clear-reference-query", verifyFormats: true });
  const { selectionAnchor, selectionHead, availableCommands } = h.sent.at(-1)!.state!;
  expect(availableCommands).toContain("formatClearInline");
  h.receive({ type: "executeCommand", requestID: "clear-reference", command: "formatClearInline",
    documentID, revision: 0, selectionAnchor, selectionHead });
  h.receive({ type: "createSnapshot", requestID: "clear-reference-snapshot", documentID, revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({
    type: "snapshotReady", text: "前 [甲][甲乙丙]乙[丙][甲乙丙] 后\r\n\r\n[甲乙丙]: <./目标> '标题'\n",
  });
});

it("可视行内公式取消保留原文和反向选区，确认仅提交一步历史", async () => {
  const h = await bootMain();
  const documentID = "inline-math-visual";
  const raw = "前 x^2 后  \r\n\r\n__保留__  \n";
  h.receive({ type: "loadDocument", requestID: "inline-math-load", documentID, revision: 0, text: raw });
  const editor = () => h.editorHost().querySelector<HTMLElement>("#editor")!;
  const setSelection = (anchor: number, head: number) => {
    const view = editor();
    view.focus();
    const text = view.querySelector("p")!.firstChild!;
    h.dom.window.getSelection()!.setBaseAndExtent(text, anchor, text, head);
    document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  };
  const open = (id: string) => {
    h.receive({ type: "queryState", requestID: "query-" + id, verifyInlineMath: true });
    const { availableCommands, selectionAnchor, selectionHead } = h.sent.at(-1)!.state!;
    expect(availableCommands).toContain("insertInlineMath");
    h.receive({ type: "executeCommand", requestID: id, command: "insertInlineMath", documentID,
      revision: h.lastRevision(), selectionAnchor, selectionHead });
    return h.editorHost().querySelector<HTMLTextAreaElement>(".block-source-editor--formula textarea")!;
  };
  let snapshotCount = 0;
  const snapshot = (revision: number, text: string) => {
    h.receive({ type: "createSnapshot", requestID: "inline-math-snapshot-" + ++snapshotCount, documentID, revision });
    expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text });
  };
  const button = (name: string) =>
    [...h.editorHost().querySelectorAll<HTMLButtonElement>(".block-source-editor--formula button")]
      .find(element => element.textContent === name)!;
  setSelection(5, 2);
  const draft = open("cancel");
  expect(draft.value).toBe("$x^2$");
  button("取消").click();
  snapshot(0, raw);
  expect(h.dom.window.getSelection()).toMatchObject({ anchorOffset: 5, focusOffset: 2 });

  const invalid = open("invalid");
  for (const value of ["$$", "", "$ x$", "$x$ 和 $y$"]) {
    invalid.value = value;
    invalid.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
    button("应用").click();
    expect(button("应用").disabled).toBe(true);
    expect(h.lastRevision()).toBe(0);
  }
  invalid.value = "$y_1$";
  invalid.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
  await vi.waitFor(() => expect(button("应用").disabled).toBe(false));
  button("应用").click();
  snapshot(1, raw.replace("x^2", "$y_1$"));
  expect(editor().querySelector("math msub")).not.toBeNull();
  h.receive({ type: "executeCommand", requestID: "undo-formula", command: "undo", documentID, revision: 1 });
  snapshot(2, raw);
  expect(h.dom.window.getSelection()).toMatchObject({ anchorOffset: 5, focusOffset: 2 });
  expect(h.sent.at(-2)?.state?.canUndo).toBe(false);

  setSelection(2, 2);
  const collapsed = open("collapsed");
  expect([collapsed.value, collapsed.selectionStart, collapsed.selectionEnd]).toEqual(["$x$", 1, 2]);
  button("取消").click();
  snapshot(2, raw);
});

it.each(["source", "split"] as const)("行内公式在 %s 中仅写入活动草稿并保留字节和有向历史", async mode => {
  const h = await bootMain();
  const documentID = "inline-math-source";
  const raw = "\uFEFF前😀 x^2 后  \r\n\n__保留__  \r\n";
  h.receive({ type: "loadDocument", requestID: "inline-math-load", documentID, revision: 0, text: raw });
  h.receive({ type: "executeCommand", requestID: "enter-draft", documentID, revision: 0,
    command: mode === "split" ? "splitMode" : "sourceMode" });
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.focus();
  const from = area.value.indexOf("x^2");
  const to = from + 3;
  area.setSelectionRange(from, to, "backward");

  h.receive({ type: "queryState", requestID: "inline-math-target", verifyInlineMath: true });
  const { sourceDraftBinding, selectionAnchor, selectionHead, availableCommands } = h.sent.at(-1)!.state!;
  expect(availableCommands).toContain("insertInlineMath");
  expect(sourceDraftBinding).toMatchObject({ loadRequestID: "inline-math-load", viewMode: mode });
  h.receive({ type: "executeCommand", requestID: "insert-inline-math", command: "insertInlineMath",
    documentID, revision: 0, sourceDraftBinding, selectionAnchor, selectionHead });
  const fieldSelection = () => [area.selectionStart, area.selectionEnd, area.selectionDirection];
  expect(fieldSelection()).toEqual([from + 1, to + 1, "backward"]);
  expect(h.lastRevision()).toBe(0);
  if (mode === "split") expect(h.editorHost().querySelector(".source-split-preview math msup")).not.toBeNull();
  h.receive({ type: "executeCommand", requestID: "undo-inline-math", command: "undo", documentID, revision: 0 });
  expect(area.value).toBe(raw.replaceAll("\r\n", "\n"));
  expect(fieldSelection()).toEqual([from, to, "backward"]);
  h.receive({ type: "executeCommand", requestID: "redo-inline-math", command: "redo", documentID, revision: 0 });
  expect(fieldSelection()).toEqual([from + 1, to + 1, "backward"]);
  h.sourceApply().click();
  h.receive({ type: "createSnapshot", requestID: "inline-math-snapshot", documentID, revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw.replace("x^2", "$x^2$") });
});

it.each([
  ["  x", 1, 3],
  ["x  ", 0, 2],
  ["一行\n二行", 1, 4],
  ["前 $ 美元 后", 2, 6],
  ["前 `code` 后", 4, 4],
  ["前 [文字](https://example.test) 后", 4, 5],
  ["前 [[别名]] 后", 5, 5],
  ["前 $x$ 后", 3, 3],
  ["价格 10 20", 3, 6],
  ["价格 1020", 3, 5],
  ["前 \\ 后", 3, 3],
  ["前 ==不支持== 后", 0, 1],
])("源码行内公式拒绝不安全落点 %s (%i, %i)", async (raw, from, to) => {
  const h = await bootMain();
  h.receive({ type: "loadDocument", requestID: "inline-math-load", documentID: "inline-math", revision: 0, text: raw });
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.setSelectionRange(from, to);
  h.receive({ type: "queryState", requestID: "inline-math-query", verifyInlineMath: true });
  expect(h.sent.at(-1)?.state?.availableCommands).not.toContain("insertInlineMath");
  expect(area.value).toBe(raw);
});

it.each([
  ["", 0, "$x$", [1, 2]],
  ["前后", 1, "前$x$后", [2, 3]],
  ["标题\n====", 2, "标题$x$\n====", [3, 4]],
])("源码行内公式在 %j 的光标处插入并精确选中 x", async (raw, at, expected, offsets) => {
  const h = await bootMain();
  const documentID = "inline-math-caret";
  h.receive({ type: "loadDocument", requestID: "inline-math-load", documentID, revision: 0, text: raw });
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.setSelectionRange(at, at);
  h.receive({ type: "queryState", requestID: "inline-math-target", verifyInlineMath: true });
  const { sourceDraftBinding, selectionAnchor, selectionHead, availableCommands } = h.sent.at(-1)!.state!;
  expect(availableCommands).toContain("insertInlineMath");
  h.receive({ type: "executeCommand", requestID: "insert-inline-math", command: "insertInlineMath",
    documentID, revision: 0, sourceDraftBinding, selectionAnchor, selectionHead });
  expect(area.value).toBe(expected);
  expect([area.selectionStart, area.selectionEnd]).toEqual(offsets);
  expect(h.lastRevision()).toBe(0);
});

it.each([
  { command: "formatBold", key: "b", formatted: "**中文**正文" },
  { command: "formatItalic", key: "i", formatted: "*中文*正文" },
  { command: "formatStrike", key: "X", keyCode: 88, shiftKey: true, formatted: "~~中文~~正文" },
  { command: "formatInlineCode", key: "e", formatted: "`中文`正文" },
  { command: "formatParagraph", key: "0", altKey: true, prefix: "## ", formatted: "中文正文" },
  { command: "formatHeading1", key: "1", altKey: true, formatted: "# 中文正文" },
  { command: "formatHeading2", key: "2", altKey: true, formatted: "## 中文正文" },
  { command: "formatHeading3", key: "3", altKey: true, formatted: "### 中文正文" },
  { command: "formatHeading4", key: "4", altKey: true, formatted: "#### 中文正文" },
  { command: "formatHeading5", key: "5", altKey: true, formatted: "##### 中文正文" },
  { command: "formatHeading6", key: "6", altKey: true, formatted: "###### 中文正文" },
  { command: "formatOrderedList", key: "&", keyCode: 55, shiftKey: true, formatted: "1. 中文正文" },
  { command: "formatBulletList", key: "*", keyCode: 56, shiftKey: true, formatted: "- 中文正文" },
  { command: "formatQuote", key: ">", keyCode: 190, shiftKey: true, formatted: "> 中文正文" },
  { command: "insertCodeBlock", key: "c", altKey: true, formatted: "```\r\n中文正文\r\n```" },
])("原生 $command 与既有键位共享有向选区、当前原文和一次撤销", async ({ command, key, keyCode, altKey, shiftKey, prefix = "", formatted }) => {
  const h = await bootMain();
  const suffix = "\r\n\r\n__保留__  \n";
  const raw = prefix + "中文正文" + suffix;
  const select = () => {
    const view = h.editorHost().querySelector<HTMLElement>("#editor")!;
    view.focus();
    const text = view.querySelector("p, h2")!.firstChild!;
    h.dom.window.getSelection()!.setBaseAndExtent(text, 2, text, 0);
    h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));
    return view;
  };
  h.receive({ type: "loadDocument", requestID: "native-format-load", documentID: "native-format", revision: 0, text: raw });
  select();
  h.receive({ type: "queryState", requestID: "native-format-target", verifyFormats: true });
  const target = h.sent.at(-1)!.state!;
  expect(target).toMatchObject({ selectionAnchor: prefix.length + 2, selectionHead: prefix.length,
    availableCommands: expect.arrayContaining([command]) });
  h.receive({ type: "executeCommand", requestID: "native-format", command,
    documentID: target.documentID, revision: target.revision,
    selectionAnchor: target.selectionAnchor, selectionHead: target.selectionHead });
  expect(h.sent.at(-1)).toMatchObject({ type: "stateChanged", state: { revision: 1, canUndo: true } });
  h.receive({ type: "queryState", requestID: "native-format-selection" });
  const { selectionAnchor, selectionHead } = h.sent.at(-1)!.state!;
  expect(selectionAnchor!).toBeGreaterThan(selectionHead!);
  h.receive({ type: "createSnapshot", requestID: "native-format-snapshot", documentID: "native-format", revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ text: formatted + suffix });
  h.receive({ type: "executeCommand", requestID: "native-format-undo", documentID: "native-format", revision: 1, command: "undo" });
  expect(h.sent.at(-1)).toMatchObject({ type: "stateChanged", state: { revision: 2, canUndo: false, canRedo: true } });
  h.receive({ type: "createSnapshot", requestID: "native-format-undone", documentID: "native-format", revision: 2 });
  expect(h.sent.at(-1)).toMatchObject({ text: raw });
  h.receive({ type: "executeCommand", requestID: "native-format-redo", documentID: "native-format", revision: 2, command: "redo" });
  h.receive({ type: "createSnapshot", requestID: "native-format-redone", documentID: "native-format", revision: 3 });
  expect(h.sent.at(-1)).toMatchObject({ text: formatted + suffix });

  h.receive({ type: "loadDocument", requestID: "shortcut-format-load", documentID: "shortcut-format", revision: 0, text: raw });
  const view = select();
  const event = new h.dom.window.KeyboardEvent("keydown", {
    key, keyCode, altKey, shiftKey, metaKey: true, bubbles: true, cancelable: true,
  });
  expect(view.dispatchEvent(event)).toBe(false);
  h.receive({ type: "queryState", requestID: "shortcut-format-selection" });
  expect(h.sent.at(-1)).toMatchObject({ state: { revision: 1, selectionAnchor, selectionHead } });
  h.receive({ type: "createSnapshot", requestID: "shortcut-format-snapshot", documentID: "shortcut-format", revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ text: formatted + suffix });
});

async function bootFormatRegression(raw: string) {
  const h = await bootMain();
  const documentID = "format-regression";
  let serial = 0;
  const receive = (type: string, fields: Record<string, unknown> = {}) => {
    const requestID = "format-regression-" + ++serial;
    h.receive({ type, documentID, revision: h.lastRevision(), requestID, ...fields });
    return h.sent.find(message => message.requestID === requestID);
  };
  receive("loadDocument", { text: raw });
  const state = () => receive("queryState", { verifyFormats: true })!.state!;
  const select = (selector: string, anchor: number, head: number, headSelector = selector) => {
    const view = h.editorHost().querySelector<HTMLElement>("#editor")!;
    view.focus();
    const text = view.querySelector(selector)!.firstChild!;
    h.dom.window.getSelection()!.setBaseAndExtent(text, anchor, view.querySelector(headSelector)!.firstChild!, head);
    h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  };
  const execute = (command: string) => {
    const { selectionAnchor, selectionHead } = state();
    return receive("executeCommand", { command, selectionAnchor, selectionHead });
  };
  const format = (via: string, command: string, key: string, altKey = false, shiftKey = false) => {
    if (via === "菜单桥接") return execute(command);
    h.editorHost().querySelector("#editor")!.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
      key, metaKey: true, altKey, shiftKey, bubbles: true, cancelable: true,
    }));
  };
  const replaceSelectedText = async (value: string) => {
    const selection = h.dom.window.getSelection()!;
    const range = selection.getRangeAt(0);
    expect(range.startContainer).toBe(range.endContainer);
    const text = range.startContainer as Text;
    const offset = range.startOffset;
    text.replaceData(offset, range.endOffset - offset, value);
    selection.collapse(text, offset + value.length);
    h.editorHost().querySelector("#editor")!.dispatchEvent(new h.dom.window.InputEvent("input", {
      inputType: "insertText", data: value, bubbles: true,
    }));
    await settle();
  };
  const snapshot = () => receive("createSnapshot");
  return { state, select, execute, format, replaceSelectedText, snapshot, linkEditor: h.linkEditor };
}

it("可视标题升降保留 Setext 下划线与行内写法，并逐步撤销、重做", async () => {
  const body = "\uFEFF__中文__ &amp; 正文  ";
  const suffix = "\r\n\n__保留__  \r\n";
  const raw = body + "\r\n====\t" + suffix;
  const h = await bootFormatRegression(raw);
  h.select("h1 strong", 2, 0);
  const { selectionAnchor, selectionHead, availableCommands } = h.state();
  expect(availableCommands).toContain("formatDecreaseHeading");
  expect(availableCommands).not.toContain("formatIncreaseHeading");
  expect(h.execute("formatDecreaseHeading")).toMatchObject({ state: { revision: 1 } });
  const h2 = body + "\r\n----\t" + suffix;
  expect(h.snapshot()).toMatchObject({ text: h2 });
  expect(h.execute("formatDecreaseHeading")).toMatchObject({ state: { revision: 2 } });
  const h3 = "\uFEFF### " + body.slice(1) + "\r\n\t" + suffix;
  expect(h.snapshot()).toMatchObject({ text: h3 });
  const after = h.state();
  h.execute("undo");
  expect(h.snapshot()).toMatchObject({ text: h2 });
  h.execute("undo");
  expect(h.snapshot()).toMatchObject({ text: raw });
  expect(h.state()).toMatchObject({ selectionAnchor, selectionHead, canUndo: false });
  h.execute("redo");
  h.execute("redo");
  expect(h.snapshot()).toMatchObject({ text: h3 });
  expect(h.state()).toMatchObject({ selectionAnchor: after.selectionAnchor, selectionHead: after.selectionHead });
});

it("空正文提升后光标位于标题标记之后，降低空标题后仍可继续输入", async () => {
  const h = await bootFormatRegression("");
  h.select("p", 0, 0);
  expect(h.execute("formatIncreaseHeading")).toMatchObject({ state: { revision: 1 } });
  expect(h.snapshot()).toMatchObject({ text: "###### " });
  expect(h.state()).toMatchObject({ selectionAnchor: 7, selectionHead: 7 });
  expect(h.execute("formatDecreaseHeading")).toMatchObject({ state: { revision: 2 } });
  expect(h.snapshot()).toMatchObject({ text: " " });
  expect(h.state()).toMatchObject({ selectionAnchor: 1, selectionHead: 1 });
});

it.each([
  ["## 正文", "h2", "# 正文", 2],
  ["######", "h6", "##### ", 6],
  ["  正文", "p", "  ###### 正文", 9],
] as const)("可视文首块 %j 从首个可见位置提升", async (raw, selector, expected, caret) => {
  const h = await bootFormatRegression(raw);
  h.select(selector, 0, 0);
  expect(h.execute("formatIncreaseHeading")).toMatchObject({
    state: { revision: 1, selectionAnchor: caret, selectionHead: caret },
  });
  expect(h.snapshot()).toMatchObject({ text: expected });
});

it.each([[2, 0, "backward"], [0, 2, "forward"]] as const)(
  "可视提升标题后切到源码，选区 %s → %s 不包含前缀",
  async (anchor, head, direction) => {
    const h = await bootFormatRegression("正文");
    h.select("p", anchor, head);
    expect(h.execute("formatIncreaseHeading")).toMatchObject({
      state: { revision: 1, selectionAnchor: anchor + 7, selectionHead: head + 7 },
    });
    h.execute("sourceMode");
    expect(h.state()).toMatchObject({ viewMode: "source" });
    const area = document.querySelector<HTMLTextAreaElement>("textarea#editor")!;
    expect([area.selectionStart, area.selectionEnd, area.selectionDirection]).toEqual([7, 9, direction]);
  },
);

it("可视降低标题时选中的字面列表标记保留在反向选区", async () => {
  const raw = "###### - 标题  \r\n";
  const h = await bootFormatRegression(raw);
  h.select("h6", 4, 0);
  expect(h.execute("formatDecreaseHeading")).toMatchObject({
    state: { revision: 1, selectionAnchor: 5, selectionHead: 0 },
  });
  expect(h.snapshot()).toMatchObject({ text: "\\- 标题  \r\n" });
  h.execute("undo");
  expect(h.snapshot()).toMatchObject({ text: raw });
  expect(h.state()).toMatchObject({ selectionAnchor: 11, selectionHead: 7 });
});

it("分栏标题升降和草稿撤销实时更新可定位的大纲", async () => {
  const h = await bootMain();
  const documentID = "split-heading-outline";
  const raw = "\uFEFF保留  \r\n\n## 标题\r\n\n后续  ";
  h.receive({ type: "loadDocument", requestID: "split-heading-load", documentID, revision: 0, text: raw });
  h.dom.window.document.querySelector<HTMLButtonElement>(".editor-mode-split")!.click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.setSelectionRange(area.value.indexOf("标题"), area.value.indexOf("标题") + 2, "backward");
  h.receive({ type: "queryState", requestID: "split-heading-proof", verifyFormats: true });
  const { sourceDraftBinding, selectionAnchor, selectionHead } = h.sent.at(-1)!.state!;
  h.receive({ type: "executeCommand", requestID: "split-heading-step", documentID, revision: 0,
    command: "formatDecreaseHeading", sourceDraftBinding, selectionAnchor, selectionHead });

  expect(h.editorHost().querySelector(".source-split-preview h3")?.textContent).toBe("标题");
  await vi.waitFor(() => expect(h.headingButtons()[0]?.classList.contains("analysis-panel-level-3")).toBe(true));
  h.headingButtons()[0].click();
  expect(area.selectionStart).toBe(area.value.indexOf("### 标题"));
  h.receive({ type: "executeCommand", requestID: "split-heading-undo", documentID, revision: 0, command: "undo" });
  await vi.waitFor(() => expect(h.headingButtons()[0]?.classList.contains("analysis-panel-level-2")).toBe(true));
  expect(area.selectionDirection).toBe("backward");
  h.receive({ type: "executeCommand", requestID: "split-heading-redo", documentID, revision: 0, command: "redo" });
  await vi.waitFor(() => expect(h.headingButtons()[0]?.classList.contains("analysis-panel-level-3")).toBe(true));
  h.sourceMode().click();
  await vi.waitFor(() => expect(h.headingButtons()[0]?.classList.contains("analysis-panel-level-2")).toBe(true));
  const offsetBeforeClick = area.selectionStart;
  h.headingButtons()[0].click();
  expect(area.selectionStart).toBe(offsetBeforeClick);
  h.sourceCancel().click();
  await vi.waitFor(() => expect(h.headingButtons()[0]?.classList.contains("analysis-panel-level-2")).toBe(true));
  h.receive({ type: "createSnapshot", requestID: "split-heading-snapshot", documentID, revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw, revision: 0 });
});

it.each([
  ["```js\n代码\n```", "pre code", "pre code"],
  ["| 甲 | 乙 |\n| --- | --- |\n| 丙 | 丁 |", "td", "td"],
  ["段落\n\n# 标题", "h1", "p"],
])("可视标题升降拒绝无法转换的块或选区 %j", async (raw, anchor, head) => {
  const h = await bootFormatRegression(raw);
  h.select(anchor, 1, 0, head);
  for (const command of ["formatIncreaseHeading", "formatDecreaseHeading"]) {
    expect(h.state().availableCommands).not.toContain(command);
    expect(h.execute(command)).toMatchObject({ code: "command_rejected" });
  }
  expect(h.snapshot()).toMatchObject({ text: raw, revision: 0 });
});

it.each(["菜单桥接", "快捷键"])("%s 移除光标下链接并精确撤销和重做", async via => {
  const suffix = "\r\n\r\n__保留__  \n";
  const raw = '\uFEFF前 [中文](<./目标> \'标)题\') 后' + suffix;
  const h = await bootFormatRegression(raw);
  h.select("p a", 1, 1);
  const caret = raw.indexOf("文");
  expect(h.state()).toMatchObject({
    selectionAnchor: caret, selectionHead: caret,
    availableCommands: expect.arrayContaining(["removeLink"]),
  });
  h.format(via, "removeLink", "k", false, true);
  const removed = "\uFEFF前 中文 后" + suffix;
  expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: removed, revision: 1 });
  expect(h.state()).toMatchObject({
    selectionAnchor: caret - 1, selectionHead: caret - 1, canUndo: true,
    availableCommands: expect.not.arrayContaining(["removeLink"]),
  });
  h.execute("undo");
  expect(h.snapshot()).toMatchObject({ text: raw, revision: 2 });
  expect(h.state()).toMatchObject({ selectionAnchor: caret, selectionHead: caret, canUndo: false, canRedo: true });
  h.execute("redo");
  expect(h.snapshot()).toMatchObject({ text: removed, revision: 3 });
});

it.each(["菜单桥接", "快捷键"])("%s 一次移除有向选区所覆盖的多个链接", async via => {
  const raw = "前 [甲**乙**](./同)[丙丁](./同 '说明') 尾\r\n\r\n保持  \n";
  const expected = "前 甲**乙**丙丁 尾\r\n\r\n保持  \n";
  const h = await bootFormatRegression(raw);
  h.select("p a[title='说明']", 1, 1, "p > a:first-of-type");
  const before = { selectionAnchor: raw.indexOf("丁"), selectionHead: raw.indexOf("乙") };
  const after = { selectionAnchor: expected.indexOf("丁"), selectionHead: expected.indexOf("乙") };
  expect(h.state()).toMatchObject(before);
  h.format(via, "removeLink", "k", false, true);
  expect(h.snapshot()).toMatchObject({ text: expected, revision: 1 });
  expect(h.state()).toMatchObject(after);
  h.execute("undo");
  expect(h.snapshot()).toMatchObject({ text: raw, revision: 2 });
  expect(h.state()).toMatchObject({ ...before, canUndo: false, canRedo: true });
  h.execute("redo");
  expect(h.snapshot()).toMatchObject({ text: expected, revision: 3 });
  expect(h.state()).toMatchObject(after);
});

it.each(["菜单桥接", "快捷键"])("%s 清除待输入链接而不改原文或增加撤销历史", async via => {
  const h = await bootFormatRegression("正文\r\n");
  h.select("p", 1, 1);
  h.execute("insertLink");
  const form = h.linkEditor()!;
  form.querySelector<HTMLInputElement>(".link-editor-href")!.value = "./pending";
  form.querySelector<HTMLButtonElement>(".link-editor-save")!.click();
  expect(h.state()).toMatchObject({
    availableCommands: expect.arrayContaining(["removeLink"]), revision: 0, canUndo: false,
  });
  h.format(via, "removeLink", "k", false, true);
  expect(h.state()).toMatchObject({
    availableCommands: expect.not.arrayContaining(["removeLink"]), revision: 0, canUndo: false,
  });
  expect(h.snapshot()).toMatchObject({ text: "正文\r\n", revision: 0 });
  await h.replaceSelectedText("中");
  expect(h.snapshot()).toMatchObject({ text: "正中文\r\n", revision: 1 });
});

it.each(["菜单桥接", "快捷键"])("%s 拒绝剥离后会影响正文语义的链接", async via => {
  const raw = "[# 中文](./目标)\r\n";
  const h = await bootFormatRegression(raw);
  h.select("p a", 2, 2);
  expect(h.state().availableCommands).not.toContain("removeLink");
  const result = h.format(via, "removeLink", "k", false, true);
  if (via === "菜单桥接") expect(result).toMatchObject({ type: "editorError", code: "command_rejected" });
  expect(h.snapshot()).toMatchObject({ text: raw, revision: 0 });
  expect(h.state()).toMatchObject({ canUndo: false, unresolved: false, saveEligible: true });
});

it("任务列表包裹正文并逐字节撤销和重做有向选区", async () => {
  const raw = "\uFEFF中文正文  \r\n\r\n__保留__  \n";
  const wrapped = "\uFEFF- [ ] 中文正文  \r\n\r\n__保留__  \n";
  const h = await bootFormatRegression(raw);
  h.select("p", 2, 0);
  expect(h.state()).toMatchObject({
    selectionAnchor: 3, selectionHead: 1,
    availableCommands: expect.arrayContaining(["formatTaskList"]),
  });
  expect(h.execute("formatTaskList")).toMatchObject({ type: "stateChanged", state: {
    revision: 1, selectionAnchor: 9, selectionHead: 7, canUndo: true, canRedo: false,
  } });
  expect(h.snapshot()).toMatchObject({ text: wrapped });
  expect(h.execute("undo")).toMatchObject({ state: {
    selectionAnchor: 3, selectionHead: 1, canUndo: false, canRedo: true,
  } });
  expect(h.snapshot()).toMatchObject({ text: raw });
  expect(h.execute("redo")).toMatchObject({ state: { selectionAnchor: 9, selectionHead: 7 } });
  expect(h.snapshot()).toMatchObject({ text: wrapped });
});

it.each([
  ["-  ", ""], ["*  ", ""], ["+  ", ""], ["07)  ", "> "], ["*  ", "+ 外层\r\n  "],
])("任务列表保留已有列表标记及正文 %s %s", async (marker, prefix) => {
  const tail = "__中文__  \r\n\r\n后文  \n";
  const raw = "\uFEFF" + prefix + marker + tail;
  const task = "\uFEFF" + prefix + marker + "[ ] " + tail;
  const h = await bootFormatRegression(raw);
  h.select("li strong", 2, 0);
  expect(h.state().availableCommands).toContain("formatTaskList");
  expect(h.execute("formatTaskList")).toMatchObject({ type: "stateChanged", state: { revision: 1 } });
  expect(h.snapshot()).toMatchObject({ text: task });
  expect(h.execute("formatTaskList")).toMatchObject({ type: "stateChanged", state: { revision: 2 } });
  expect(h.snapshot()).toMatchObject({ text: raw });
  h.execute("undo");
  expect(h.snapshot()).toMatchObject({ text: task });
  h.execute("redo");
  expect(h.snapshot()).toMatchObject({ text: raw });
});

it("从宽松有序任务项的后续段落移除大写复选框", async () => {
  const raw = "7) [X] 标题  \r\n\r\n   中文正文   \n\r\n91) 保留  \r\n";
  const h = await bootFormatRegression(raw);
  h.select("li p:nth-child(2)", 2, 0);
  expect(h.state().availableCommands).toContain("formatTaskList");
  expect(h.execute("formatTaskList")).toMatchObject({ type: "stateChanged", state: { revision: 1 } });
  expect(h.snapshot()).toMatchObject({ text: "7) 标题  \r\n\r\n   中文正文   \n\r\n91) 保留  \r\n" });
});

it("移除复选框及必要分隔空白时保留列表前缀", async () => {
  const h = await bootFormatRegression("*    [X]   中文正文  \r\n");
  h.select("li p", 2, 0);
  expect(h.execute("formatTaskList")).toMatchObject({ type: "stateChanged", state: { revision: 1 } });
  expect(h.snapshot()).toMatchObject({ text: "*    中文正文  \r\n" });
});

it("任务列表包裹紧邻无序列表的普通段落", async () => {
  const h = await bootFormatRegression("- 保留  \r\n\r\n中文正文  \n\n- 末项\r\n");
  h.select("#editor > p", 2, 0);
  expect(h.execute("formatTaskList")).toMatchObject({ type: "stateChanged", state: { revision: 1 } });
  expect(h.snapshot()).toMatchObject({ text: "- 保留  \r\n\r\n- [ ] 中文正文  \n\n- 末项\r\n" });
});

it("包裹空文档的任务项在撤销后仍回到原空文档", async () => {
  const h = await bootFormatRegression("\uFEFF");
  h.select("p", 0, 0);
  expect(h.execute("formatTaskList")).toMatchObject({ type: "stateChanged", state: { revision: 1 } });
  expect(h.snapshot()).toMatchObject({ text: "\uFEFF- [ ] " });
  expect(h.execute("undo")).toMatchObject({ state: { selectionAnchor: 1, selectionHead: 1, canUndo: false } });
  expect(h.snapshot()).toMatchObject({ text: "\uFEFF" });
});

it.each([
  {
    raw: "\uFEFF1. 上层\n12. 父项\r\n1. [X] 中文正文  \r\n77. 保留   \n",
    nested: "\uFEFF1. 上层\n12. 父项\r\n    1. [X] 中文正文  \r\n77. 保留   \n",
  },
  {
    raw: "> + 父项\r\n> + [ ] 中文正文  \r\n>   续行\n>   + 子项  \r\n> + 保留 \n",
    nested: "> + 父项\r\n>   + [ ] 中文正文  \r\n>     续行\n>     + 子项  \r\n> + 保留 \n",
  },
])("列表缩进与退格保留标记、层级和有向选区 $raw", async ({ raw, nested }) => {
  const h = await bootFormatRegression(raw);
  h.select("li[data-task-state] p", 2, 0);
  const selection = (text: string) => ({
    selectionAnchor: text.indexOf("中文") + 2, selectionHead: text.indexOf("中文"),
  });
  expect(h.state().availableCommands).toContain("formatIndentList");
  expect(h.state().availableCommands).not.toContain("formatOutdentList");
  expect(h.execute("formatIndentList")).toMatchObject({ type: "stateChanged", state: selection(nested) });
  expect(h.snapshot()).toMatchObject({ text: nested });
  expect(h.execute("undo")).toMatchObject({ state: { ...selection(raw), canUndo: false, canRedo: true } });
  expect(h.snapshot()).toMatchObject({ text: raw });
  expect(h.execute("redo")).toMatchObject({ state: selection(nested) });
  expect(h.snapshot()).toMatchObject({ text: nested });
  expect(h.state().availableCommands).toContain("formatOutdentList");
  expect(h.execute("formatOutdentList")).toMatchObject({ type: "stateChanged", state: selection(raw) });
  expect(h.snapshot()).toMatchObject({ text: raw });
});

it("缩进非 1 起始编号只补必要分隔行并保留原编号", async () => {
  const raw = "1. 父项\r\n38. [X] 中文正文  \r\n77. 保留   \n";
  const h = await bootFormatRegression(raw);
  h.select("li[data-task-state] p", 2, 0);
  expect(h.execute("formatIndentList")).toMatchObject({ type: "stateChanged", state: { revision: 1 } });
  expect(h.snapshot()).toMatchObject({ text: "1. 父项\r\n\r\n   38. [X] 中文正文  \r\n77. 保留   \n" });
  h.execute("undo");
  expect(h.snapshot()).toMatchObject({ text: raw });
});

it("长文换到含链接和标记的段落后重新验证格式", async () => {
  const prefix = "中文正文\r\n\r\n".repeat(180);
  const tail = "[链接](https://example.com)与 __标记__\r\n续行\n\na\nb\n";
  const raw = prefix + tail;
  const h = await bootFormatRegression(raw);
  h.select("p", 4, 0);
  expect(h.state()).toMatchObject({ availableCommands: expect.arrayContaining(["formatBold", "formatInlineCode"]) });
  h.select("p:nth-last-child(2) strong", 2, 0);
  expect(h.state()).toMatchObject({
    selectionAnchor: raw.indexOf("标记") + 2,
    selectionHead: raw.indexOf("标记"),
    availableCommands: expect.arrayContaining(["formatBold"]),
  });
  expect(h.execute("formatBold")).toMatchObject({ type: "stateChanged", state: { revision: 1, canUndo: true } });
  const changed = prefix + tail.replace("__标记__", "标记");
  expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: changed });
  h.execute("undo");
  expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: raw });
  h.execute("redo");
  expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: changed });
  h.select("p:last-child", 2, 1);
  expect(h.state()).toMatchObject({
    selectionAnchor: changed.lastIndexOf("b\n"),
    selectionHead: changed.lastIndexOf("a\nb\n") + 1,
    availableCommands: expect.not.arrayContaining(["formatInlineCode"]),
  });
});

describe.each(["菜单桥接", "快捷键"])("%s 按原文补丁能力校验格式", via => {
  it.each([
    { raw: "## 标题\r\n\r\n正文\r\n", anchorBlock: "p", headBlock: "h2", level: 2, offsets: [10, 4] },
    { raw: "标题\r\n----\r\n", anchorBlock: "h2", headBlock: "h2", level: 3, offsets: [1, 1] },
  ])("不可提交的标题转换保留原文与历史 $raw", async ({ raw, anchorBlock, headBlock, level, offsets }) => {
    const h = await bootFormatRegression(raw);
    h.select(anchorBlock, 1, 1, headBlock);
    const unchanged = {
      revision: 0, selectionAnchor: offsets[0], selectionHead: offsets[1],
      canUndo: false, canRedo: false, unresolved: false, saveEligible: true, dirty: false,
    };
    expect(h.state()).toMatchObject(unchanged);
    const command = "formatHeading" + level;
    expect(h.state()).toMatchObject({ availableCommands: expect.not.arrayContaining([command]) });
    const result = h.format(via, command, String(level), true);
    if (via === "菜单桥接") expect(result).toMatchObject({ type: "editorError", code: "command_rejected" });
    expect(h.state()).toMatchObject(unchanged);
    expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: raw, revision: 0 });
  });

  it.each(["\n", "\r\n"])("软换行 %j 拒绝行内代码并可在原选区继续输入", async eol => {
    const raw = "a" + eol + "b" + eol;
    const h = await bootFormatRegression(raw);
    h.select("p", 2, 1);
    const unchanged = {
      revision: 0, selectionAnchor: 1 + eol.length, selectionHead: 1,
      canUndo: false, canRedo: false, unresolved: false, saveEligible: true, dirty: false,
    };
    expect(h.state()).toMatchObject({ ...unchanged, availableCommands: expect.not.arrayContaining(["formatInlineCode"]) });
    const result = h.format(via, "formatInlineCode", "e");
    if (via === "菜单桥接") expect(result).toMatchObject({ type: "editorError", code: "command_rejected" });
    expect(h.state()).toMatchObject(unchanged);
    expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: raw, revision: 0 });
    await h.replaceSelectedText("中");
    expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: "a中b" + eol, revision: 1 });
    h.execute("undo");
    expect(h.state()).toMatchObject({ ...unchanged, revision: 2, canRedo: true });
    expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: raw, revision: 2 });
    h.execute("redo");
    expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: "a中b" + eol, revision: 3 });
  });

  it.each([0x2028, 0x2029, 0xFEFF])("可提交的 Unicode 标记 %i 保留保存、选区和历史", async codepoint => {
    const character = String.fromCodePoint(codepoint);
    const raw = "a" + character + "b\n";
    const marked = "a**" + character + "**b\n";
    const h = await bootFormatRegression(raw);
    h.select("p", 2, 1);
    expect(h.state()).toMatchObject({ selectionAnchor: 2, selectionHead: 1, saveEligible: true });
    expect(h.state()).toMatchObject({ availableCommands: expect.arrayContaining(["formatBold"]) });
    h.format(via, "formatBold", "b");
    expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: marked, revision: 1 });
    expect(h.state()).toMatchObject({ canUndo: true, canRedo: false, unresolved: false, saveEligible: true });
    h.execute("undo");
    expect(h.state()).toMatchObject({ revision: 2, canUndo: false, canRedo: true, selectionAnchor: 2, selectionHead: 1 });
    expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: raw, revision: 2 });
    h.execute("redo");
    expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: marked, revision: 3 });
  });
});

it.each(["菜单桥接", "快捷键"])("%s 拒绝纯空格格式后保持有向选区和保存资格", async via => {
  const raw = "a   b\n";
  const h = await bootFormatRegression(raw);
  h.select("p", 4, 1);
  const unchanged = {
    selectionAnchor: 4, selectionHead: 1, revision: 0, canUndo: false, canRedo: false,
    dirty: false, unresolved: false, saveEligible: true,
  };
  expect(h.state()).toMatchObject(unchanged);
  expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: raw, revision: 0 });
  for (const [command, key, shiftKey] of [
    ["formatBold", "b", false],
    ["formatItalic", "i", false],
    ["formatStrike", "x", true],
    ["formatInlineCode", "e", false],
  ] as const) {
    expect(h.state()).toMatchObject({ availableCommands: expect.not.arrayContaining([command]) });
    const result = h.format(via, command, key, false, shiftKey);
    if (via === "菜单桥接") expect(result).toMatchObject({ type: "editorError", code: "command_rejected" });
    expect(h.state()).toMatchObject(unchanged);
    expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: raw, revision: 0 });
  }
});

it.each(["菜单桥接", "快捷键"])("%s 可格式化混合文本、去除既有粗体及保留制表符代码", async via => {
  const h = await bootFormatRegression("a   b c\n\n**d   e**\n\nx\ty\n");
  h.select("p", 6, 1);
  h.format(via, "formatBold", "b");
  expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: "a   **b** c\n\n**d   e**\n\nx\ty\n", revision: 1 });
  h.select("p:nth-of-type(2) strong", 4, 1);
  h.format(via, "formatBold", "b");
  expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: "a   **b** c\n\n**d**   **e**\n\nx\ty\n", revision: 2 });
  h.select("p:nth-of-type(3)", 2, 1);
  h.format(via, "formatInlineCode", "e");
  expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: "a   **b** c\n\n**d**   **e**\n\nx`\t`y\n", revision: 3 });
});

it.each(["菜单桥接", "快捷键"])("%s 的同级标题保留原文、光标及重做历史", async via => {
  const suffix = "\r\n\r\n__保留__  \n";
  const raw = "## 中文正文" + suffix;
  const bold = "## **中文**正文" + suffix;
  const h = await bootFormatRegression(raw);
  h.select("h2", 2, 0);
  h.format(via, "formatBold", "b");
  expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: bold, revision: 1 });
  h.execute("undo");
  h.select("h2", 2, 2);
  const unchanged = {
    revision: 2, canUndo: false, canRedo: true, selectionAnchor: 5, selectionHead: 5,
    dirty: false, unresolved: false, saveEligible: true,
  };
  expect(h.state()).toMatchObject(unchanged);
  expect(h.state()).toMatchObject({ availableCommands: expect.not.arrayContaining(["formatHeading2"]) });
  for (let attempt = 0; attempt < 2; attempt++) {
    h.format(via, "formatHeading2", "2", true);
    expect(h.state()).toMatchObject(unchanged);
    expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: raw, revision: 2 });
  }
  h.execute("redo");
  expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: bold, revision: 3 });
  h.execute("undo");
  h.select("h2", 2, 2);
  h.format(via, "formatHeading3", "3", true);
  h.format(via, "formatHeading3", "3", true);
  expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: "### 中文正文" + suffix, revision: 5 });
  h.execute("undo");
  expect(h.state()).toMatchObject({ revision: 6, canUndo: false, canRedo: true });
  expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: raw, revision: 6 });
});

it.each(["菜单桥接", "快捷键"])("%s 的同级标题保留 Setext 拼写和有向选区", async via => {
  const raw = "中文正文\r\n-----  \r\n\r\n__保留__  \n";
  const h = await bootFormatRegression(raw);
  h.select("h2", 2, 0);
  h.format(via, "formatHeading2", "2", true);
  expect(h.state()).toMatchObject({
    selectionAnchor: 2, selectionHead: 0, revision: 0, canUndo: false, canRedo: false,
    unresolved: false, saveEligible: true,
  });
  expect(h.snapshot()).toMatchObject({ type: "snapshotReady", text: raw, revision: 0 });
});

it("通用查询和选区广播跳过格式证明，打开格式菜单才核验当前选区", async () => {
  const h = await bootMain();
  const { SourceAuthoritySession } = await import("./source-authority");
  const prove = vi.spyOn(SourceAuthoritySession.prototype, "canApplyFormat");
  try {
    h.receive({ type: "loadDocument", requestID: "load-format-availability", documentID: "format-availability", revision: 0,
      text: "a\nb\n" });
    const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
    const text = editor.querySelector("p")!.firstChild!;
    const select = (anchor: number, head: number) => {
      editor.focus();
      h.dom.window.getSelection()!.setBaseAndExtent(text, anchor, text, head);
      h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));
    };
    select(1, 0);
    h.receive({ type: "queryState", requestID: "state-without-formats", observeCommands: true });
    expect(prove).not.toHaveBeenCalled();
    expect(h.sent.at(-1)?.state).toMatchObject({
      availableCommands: expect.arrayContaining(["find", "insertTable"]),
    });
    h.receive({ type: "queryState", requestID: "format-menu", verifyFormats: true });
    expect(prove).toHaveBeenCalled();
    expect(h.sent.at(-1)?.state).toMatchObject({
      availableCommands: expect.arrayContaining(["formatBold", "formatInlineCode"]),
    });
    prove.mockClear();
    select(2, 1);
    await settle();
    const moved = h.sent.filter(message => message.type === "commandsChanged").at(-1);
    expect(moved).toMatchObject({ documentID: "format-availability", revision: 0,
      availableCommands: expect.arrayContaining(["find", "insertTable"]) });
    expect(moved!.availableCommands).not.toContain("formatInlineCode");
    expect(prove).not.toHaveBeenCalled();
    h.receive({ type: "queryState", requestID: "ordinary-moved-query" });
    expect(h.sent.at(-1)?.state).toMatchObject({
      selectionAnchor: 2, selectionHead: 1,
      availableCommands: expect.not.arrayContaining(["formatInlineCode"]),
    });
    expect(prove).not.toHaveBeenCalled();
    h.receive({ type: "queryState", requestID: "lf-format-menu", verifyFormats: true });
    expect(h.sent.at(-1)?.state).toMatchObject({
      availableCommands: expect.not.arrayContaining(["formatInlineCode"]),
    });
    prove.mockClear();
    select(3, 2);
    h.receive({ type: "executeCommand", requestID: "single-format", documentID: "format-availability", revision: 0,
      command: "formatBold", selectionAnchor: 3, selectionHead: 2 });
    expect(prove).toHaveBeenCalledTimes(1);
    expect(h.sent.find(message => message.requestID === "single-format")).toMatchObject({ type: "stateChanged",
      state: { revision: 1, canUndo: true } });
  } finally {
    prove.mockRestore();
  }
});

it("插入块公式先聚焦未提交草稿，Escape 恢复 BOM/CRLF 文档的中文反向选区", async () => {
  const h = await bootMain();
  const document = h.dom.window.document;
  const raw = "\uFEFF# 标题\r\n\r\n中文正文\r\n\r\n__保留__  \r\n";
  h.receive({ type: "loadDocument", requestID: "math-load", documentID: "math", revision: 2, text: raw });
  const view = document.querySelector<HTMLElement>("#editor")!;
  const heading = view.querySelector("h1")!.firstChild!;
  const paragraph = view.querySelector("p")!.firstChild!;
  view.focus();
  h.dom.window.getSelection()!.setBaseAndExtent(paragraph, 2, heading, 0);
  document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  h.receive({ type: "queryState", requestID: "math-before", verifyMathBlock: true });
  const target = h.sent.at(-1)!.state!;
  expect(target).toMatchObject({ selectionAnchor: raw.indexOf("中文") + 2,
    selectionHead: raw.indexOf("标题"), availableCommands: expect.arrayContaining(["insertMathBlock"]) });
  h.receive({ type: "executeCommand", requestID: "math-open", documentID: "math", revision: 2,
    command: "insertMathBlock", selectionAnchor: target.selectionAnchor, selectionHead: target.selectionHead });
  const area = document.querySelector<HTMLTextAreaElement>(".block-math-editor textarea")!;
  expect(document.activeElement).toBe(area);
  expect([...view.children].map(child => child.tagName)).toEqual(["H1", "P", "SECTION", "P"]);
  area.value = "x^2";
  area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
  area.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  expect(document.querySelector(".block-math-editor")).toBeNull();
  expect(document.activeElement).toBe(view);
  h.receive({ type: "queryState", requestID: "math-after" });
  expect(h.sent.at(-1)?.state).toMatchObject({ revision: 2, dirty: false, canUndo: false, canRedo: false,
    selectionAnchor: target.selectionAnchor, selectionHead: target.selectionHead });
  h.receive({ type: "createSnapshot", requestID: "math-snapshot", documentID: "math", revision: 2 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw, revision: 2 });
});

it("插入分隔线保留反向跨块选区的内容，并一次撤销恢复字节和方向", async () => {
  const h = await bootMain();
  const { document } = h.dom.window;
  const binding = { documentID: "rule-reverse", revision: 0 };
  const prefix = "\uFEFF# 标题  \r\n\r\n中文正文  ";
  const suffix = "\r\n\r\n__后文__  \n";
  const raw = prefix + suffix;
  h.receive({ type: "loadDocument", requestID: "rule-load", ...binding, text: raw });
  const editor = document.querySelector<HTMLElement>("#editor")!;
  editor.focus();
  h.dom.window.getSelection()!.setBaseAndExtent(
    editor.querySelector("p")!.firstChild!, 2, editor.querySelector("h1")!.firstChild!, 0);
  document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  h.receive({ type: "queryState", requestID: "rule-target", verifyHorizontalRule: true });
  const target = h.sent.at(-1)!.state!;
  expect(target).toMatchObject({
    selectionAnchor: raw.indexOf("中文") + 2, selectionHead: raw.indexOf("标题"),
    availableCommands: expect.arrayContaining(["insertHorizontalRule"]),
  });
  const { selectionAnchor, selectionHead } = target;
  h.receive({ type: "executeCommand", requestID: "rule-insert", ...binding, command: "insertHorizontalRule",
    selectionAnchor, selectionHead });
  expect([...editor.children].map(child => child.tagName)).toEqual(["H1", "P", "HR", "P", "P"]);
  h.receive({ type: "createSnapshot", requestID: "rule-snapshot", ...binding, revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({
    type: "snapshotReady", text: prefix + "\r\n\r\n---\r\n\r\n\r\n\r\n__后文__  \n",
  });
  h.receive({ type: "executeCommand", requestID: "rule-undo", ...binding, revision: 1, command: "undo" });
  expect(h.sent.at(-1)?.state).toMatchObject({ revision: 2, canUndo: false, dirty: false,
    selectionAnchor, selectionHead });
  h.receive({ type: "createSnapshot", requestID: "rule-undone", ...binding, revision: 2 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw });
});

it.each([
  ["空文件", "", "p", "***\n\n", ["HR", "P"]],
  ["只有 BOM", "\uFEFF", "p", "\uFEFF***\n\n", ["HR", "P"]],
  ["BOM 与 CRLF", "\uFEFF\r\n", "p", "\uFEFF***\r\n\r\n", ["HR", "P"]],
  ["首段文末", "正文  ", "p", "正文  \n\n---\n\n", ["P", "HR", "P"]],
  ["CRLF 文末", "# 标题\r\n\r\n正文\r\n", "p", "# 标题\r\n\r\n正文\r\n\r\n---\r\n\r\n", ["H1", "P", "HR", "P"]],
  ["紧邻段落的标题", "# 标题\n正文", "h1", "# 标题\n---\n正文", ["H1", "HR", "P"]],
  ["闭合 front matter", "\uFEFF---\r\nname: 中文\r\n---\r\n# 标题\r\n正文",
    "h1", "\uFEFF---\r\nname: 中文\r\n---\r\n# 标题\r\n---\r\n正文", ["SECTION", "H1", "HR", "P"]],
  ["带空格的既有混合行尾分隔", "正文\r\n \n# 下文\n", "p",
    "正文\r\n \n---\n# 下文\n", ["P", "HR", "H1"]],
  ["反向混合行尾分隔", "正文\n \r\n# 下文\r\n", "p",
    "正文\n \r\n---\r\n# 下文\r\n", ["P", "HR", "H1"]],
  ["紧邻不透明块", "前文\n\n<!-- 保留 -->\n\n后文",
    "p", "前文\n\n---\n\n\n\n<!-- 保留 -->\n\n后文", ["P", "HR", "P", "SECTION", "P"]],
] as const)("从%s插入独立分隔线并将光标放在后方", async (_, raw, selector, modified, blocks) => {
  const h = await bootMain();
  const { document } = h.dom.window;
  const binding = { documentID: "rule-location", revision: 0 };
  h.receive({ type: "loadDocument", requestID: "rule-load", ...binding, text: raw });
  const editor = document.querySelector<HTMLElement>("#editor")!;
  editor.focus();
  const node = editor.querySelector(selector)!;
  h.dom.window.getSelection()!.collapse(node.firstChild instanceof h.dom.window.Text ? node.firstChild : node, 0);
  document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  h.receive({ type: "queryState", requestID: "rule-target", verifyHorizontalRule: true });
  const { availableCommands, selectionAnchor, selectionHead } = h.sent.at(-1)!.state!;
  expect(availableCommands).toContain("insertHorizontalRule");
  h.receive({ type: "executeCommand", requestID: "rule-insert", ...binding, command: "insertHorizontalRule",
    selectionAnchor, selectionHead });
  expect(h.sent.at(-1)?.state).toMatchObject({ revision: 1, dirty: true, canUndo: true });
  expect([...editor.children].map(child => child.tagName)).toEqual(blocks);
  const caret = h.dom.window.getSelection()!;
  const paragraph = editor.querySelector("hr")!.nextElementSibling!;
  expect(caret.isCollapsed && paragraph.contains(caret.anchorNode)).toBe(true);
  expect(caret.anchorOffset).toBe(0);
  h.receive({ type: "createSnapshot", requestID: "rule-snapshot", ...binding, revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: modified });
  h.receive({ type: "executeCommand", requestID: "rule-undo", ...binding, revision: 1, command: "undo" });
  expect(h.sent.at(-1)?.state).toMatchObject({ revision: 2, canUndo: false, dirty: false,
    selectionAnchor, selectionHead });
  h.receive({ type: "createSnapshot", requestID: "rule-undone", ...binding, revision: 2 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw });
});

it("显式删除仅移除当前已提交公式和分隔，撤销重做保留相邻块", async () => {
  const h = await bootMain();
  const document = h.dom.window.document;
  const prefix = "\uFEFF前文  \r\n\r\n$$\r\nx^2\r\n$$";
  const formula = "\r\n\r\n  $$\r\ny^2\n  $$";
  const suffix = "\r\n\r\n__后文__  \n";
  const raw = prefix + formula + suffix;
  const doc = { documentID: "math-delete" };
  h.receive({ type: "loadDocument", requestID: "delete-load", ...doc, revision: 0, text: raw });
  document.querySelectorAll<HTMLButtonElement>('button[aria-label="编辑块公式"]')[1].click();
  const area = document.querySelector<HTMLTextAreaElement>(".block-math-editor textarea")!;
  expect(document.activeElement).toBe(area);
  expect(area.value).toBe("y^2");
  const deleteButton = () => Array.from(document.querySelectorAll<HTMLButtonElement>(".block-math-editor button"))
    .find(button => button.textContent === "删除")!;
  const staleRemove = deleteButton();
  expect(staleRemove).toBeDefined();
  area.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  document.querySelectorAll<HTMLButtonElement>('button[aria-label="编辑块公式"]')[1].click();
  staleRemove.click();
  const currentArea = document.querySelector<HTMLTextAreaElement>(".block-math-editor textarea")!;
  expect(document.activeElement).toBe(currentArea);
  currentArea.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true }));
  const remove = deleteButton();
  expect(remove.disabled).toBe(true);
  remove.click();
  expect(document.activeElement).toBe(currentArea);
  currentArea.dispatchEvent(new h.dom.window.CompositionEvent("compositionend", { bubbles: true }));
  currentArea.value = "uncommitted";
  currentArea.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
  await settle(100);
  const pointerDown = new h.dom.window.Event("pointerdown", { bubbles: true, cancelable: true });
  expect(remove.dispatchEvent(pointerDown)).toBe(false);
  expect(remove.disabled).toBe(false);
  remove.click();
  const snapshot = (id: string, revision: number, text: string) => {
    h.receive({ type: "createSnapshot", requestID: id, ...doc, revision });
    expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", revision, text });
  };
  snapshot("after-delete", 1, prefix + suffix);
  h.receive({ type: "executeCommand", requestID: "undo-delete", command: "undo", ...doc, revision: 1 });
  snapshot("after-undo-delete", 2, raw);
  h.receive({ type: "executeCommand", requestID: "redo-delete", command: "redo", ...doc, revision: 2 });
  snapshot("after-redo-delete", 3, prefix + suffix);
});

it.each([
  ["空文档", "", "p", "$$\n\n$$"],
  ["只有 BOM 与换行", "\uFEFF\r\n", "p", "\uFEFF$$\r\n\r\n$$\r\n"],
  ["正文", "正文  \r\n\r\n余文\n", "p", "正文  \r\n\r\n$$\r\n\r\n$$\r\n\r\n余文\n"],
  ["紧邻下一块的标题", "# 标题\n余文", "h1", "# 标题\n\n$$\n\n$$\n\n余文"],
  ["列表", "- 第一项\r\n- 第二项\r\n\r\n余文", "li:last-child p", "- 第一项\r\n- 第二项\r\n\r\n$$\r\n\r\n$$\r\n\r\n余文"],
])("从%s插入空块公式并用一步撤销、重做", async (_, raw, selector, created) => {
  const h = await bootMain();
  const document = h.dom.window.document;
  const doc = { documentID: "math-insert" };
  h.receive({ type: "loadDocument", requestID: "insert-load", ...doc, revision: 0, text: raw });
  const view = document.querySelector<HTMLElement>("#editor")!;
  view.focus();
  const node = view.querySelector(selector)!;
  h.dom.window.getSelection()!.collapse(node.firstChild instanceof h.dom.window.Text ? node.firstChild : node, 0);
  document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  h.receive({ type: "queryState", requestID: "insert-target", verifyMathBlock: true });
  const target = h.sent.at(-1)!.state!;
  expect(target.availableCommands).toContain("insertMathBlock");
  h.receive({ type: "executeCommand", requestID: "insert-open", ...doc, revision: 0, command: "insertMathBlock",
    selectionAnchor: target.selectionAnchor, selectionHead: target.selectionHead });
  const buttons = [...document.querySelectorAll<HTMLButtonElement>(".block-math-editor button")];
  expect(buttons.map(button => button.textContent)).toEqual(["完成"]);
  buttons[0].click();

  const snapshot = (id: string, revision: number, text: string) => {
    h.receive({ type: "createSnapshot", requestID: id, ...doc, revision });
    expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", revision, text });
  };
  expect(document.querySelector(".empty-math-block")?.textContent).toBe("空公式");
  snapshot("insert-snapshot", 1, created);
  h.receive({ type: "executeCommand", requestID: "undo-insert", command: "undo", ...doc, revision: 1 });
  snapshot("undo-insert-snapshot", 2, raw);
  expect(h.stateMessages().at(-1)?.state).toMatchObject({ canUndo: false, canRedo: true, dirty: false,
    selectionAnchor: target.selectionAnchor, selectionHead: target.selectionHead });
  h.receive({ type: "executeCommand", requestID: "redo-insert", command: "redo", ...doc, revision: 2 });
  snapshot("redo-insert-snapshot", 3, created);
});

it.each([
  { anchor: [1, 0], head: [0, 1], last: 0 },
  { anchor: [0, 1], head: [1, 0], last: 0 },
  { anchor: [1, 1], head: [0, 1], last: 1 },
  { anchor: [1, 0], head: [1, 0], last: 1 },
])("公式落点遵循相邻顶层块的半开端点 $anchor → $head", async ({ anchor, head, last }) => {
  const h = await bootMain();
  const document = h.dom.window.document;
  const raw = "甲段\r\n\r\n乙段\r\n\r\n丙段";
  const binding = { documentID: "math-edge", revision: 0 };
  h.receive({ type: "loadDocument", requestID: "edge-load", ...binding, text: raw });
  const view = document.querySelector<HTMLElement>("#editor")!;
  const blocks = view.querySelectorAll("p");
  view.focus();
  h.dom.window.getSelection()!.setBaseAndExtent(blocks[anchor[0]].firstChild!, anchor[1],
    blocks[head[0]].firstChild!, head[1]);
  document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  h.receive({ type: "queryState", requestID: "edge-target", verifyMathBlock: true });
  const target = h.sent.at(-1)!.state!;
  h.receive({ type: "executeCommand", requestID: "edge-open", ...binding, command: "insertMathBlock",
    selectionAnchor: target.selectionAnchor, selectionHead: target.selectionHead });
  const draft = document.querySelector(".block-math-editor");
  expect(draft?.previousElementSibling?.textContent).toBe(blocks[last].textContent);
  draft!.querySelector("button")!.click();
  h.receive({ type: "executeCommand", requestID: "edge-undo", ...binding, revision: 1, command: "undo" });
  expect(h.stateMessages().at(-1)?.state).toMatchObject({
    revision: 2, dirty: false, selectionAnchor: target.selectionAnchor, selectionHead: target.selectionHead,
  });
  h.receive({ type: "createSnapshot", requestID: "edge-snapshot", ...binding, revision: 2 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw });
});

it.each(["\r\n", "\n", ""])("插入并删除唯一公式后保留原有末尾换行 %j", async eol => {
  const h = await bootMain();
  const document = h.dom.window.document;
  const raw = "\uFEFF" + eol;
  const binding = { documentID: "math-tail", revision: 0 };
  h.receive({ type: "loadDocument", requestID: "tail-load", ...binding, text: raw });
  h.receive({ type: "queryState", requestID: "tail-target", verifyMathBlock: true });
  const target = h.sent.at(-1)!.state!;
  h.receive({ type: "executeCommand", requestID: "tail-open", ...binding, command: "insertMathBlock",
    selectionAnchor: target.selectionAnchor, selectionHead: target.selectionHead });
  document.querySelector<HTMLButtonElement>(".block-math-editor button")!.click();
  document.querySelector<HTMLButtonElement>('button[aria-label="编辑块公式"]')!.click();
  const remove = [...document.querySelectorAll<HTMLButtonElement>(".block-math-editor button")]
    .find(button => button.textContent === "删除")!;
  remove.click();
  const snapshot = (requestID: string, revision: number, text: string) => {
    h.receive({ type: "createSnapshot", requestID, ...binding, revision });
    expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text, revision });
  };
  snapshot("tail-removed", 2, raw);
  h.receive({ type: "executeCommand", requestID: "tail-undo", ...binding, revision: 2, command: "undo" });
  snapshot("tail-restored", 3, "\uFEFF" + ["$$", "", "$$"].join(eol || "\n") + eol);
  h.receive({ type: "executeCommand", requestID: "tail-redo", ...binding, revision: 3, command: "redo" });
  snapshot("tail-deleted-again", 4, raw);
});

it("移除末尾公式保留相邻段落与原来的混合换行", async () => {
  const h = await bootMain();
  const document = h.dom.window.document;
  const before = "\uFEFF__前文__  \r\n\r\n中段";
  const formula = "\n\n$$\r\nx^2\n$$";
  const tail = "\r\n\n";
  const raw = before + formula + tail;
  const binding = { documentID: "math-neighbor", revision: 0 };
  h.receive({ type: "loadDocument", requestID: "neighbor-load", ...binding, text: raw });
  document.querySelector<HTMLButtonElement>('button[aria-label="编辑块公式"]')!.click();
  [...document.querySelectorAll<HTMLButtonElement>(".block-math-editor button")]
    .find(button => button.textContent === "删除")!.click();
  const snapshot = (requestID: string, revision: number, text: string) => {
    h.receive({ type: "createSnapshot", requestID, ...binding, revision });
    expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text, revision });
  };
  snapshot("neighbor-removed", 1, before + tail);
  h.receive({ type: "executeCommand", requestID: "neighbor-undo", ...binding, revision: 1, command: "undo" });
  snapshot("neighbor-restored", 2, raw);
  h.receive({ type: "executeCommand", requestID: "neighbor-redo", ...binding, revision: 2, command: "redo" });
  snapshot("neighbor-deleted-again", 3, before + tail);
});

it("删除会合并相邻列表时提示结构限制并保留原文", async () => {
  const h = await bootMain();
  const document = h.dom.window.document;
  const raw = "- 甲\n\n$$\nx\n$$\n\n- 乙";
  const binding = { documentID: "math-between-lists", revision: 0 };
  h.receive({ type: "loadDocument", requestID: "between-load", ...binding, text: raw });
  const listCount = () => document.querySelectorAll("#editor > ul").length;
  expect(listCount()).toBe(2);
  document.querySelector<HTMLButtonElement>('button[aria-label="编辑块公式"]')!.click();
  [...document.querySelectorAll<HTMLButtonElement>(".block-math-editor button")]
    .find(button => button.textContent === "删除")!.click();
  expect(document.querySelector(".block-math-error")?.textContent).toContain("改变相邻 Markdown 块");
  expect(listCount()).toBe(2);
  document.querySelector("textarea")!
    .dispatchEvent(new h.dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  h.receive({ type: "queryState", requestID: "between-query" });
  expect(h.sent.at(-1)?.state).toMatchObject({ dirty: false, canUndo: false, canRedo: false, revision: 0 });
  h.receive({ type: "createSnapshot", requestID: "between-snapshot", ...binding });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw, revision: 0 });
});

it("只读公式草稿只在绑定当前加载的另存快照中提交", async () => {
  const h = await bootMain();
  const document = h.dom.window.document;
  const raw = "正文\n\n$$\nx\n$$";
  const doc = { documentID: "math-save-as", revision: 0 };
  h.receive({ type: "loadDocument", requestID: "load-save-as", ...doc, text: raw });
  document.querySelector<HTMLButtonElement>('button[aria-label="编辑块公式"]')!.click();
  const area = document.activeElement as HTMLTextAreaElement;
  area.value = "x^2";
  area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
  h.receive({ type: "setBlockMathEditingAllowed", requestID: "save-as-unwritable", documentID: doc.documentID,
    loadRequestID: "load-save-as", blockMathEditingAllowed: false });
  const snapshot = (requestID: string, saveAsLoadRequestID?: string) => {
    h.receive({ type: "createSnapshot", requestID, ...doc, saveAsLoadRequestID });
    return h.sent.at(-1);
  };
  expect(snapshot("normal-save")).toMatchObject({ type: "editorError", code: "editor_not_ready" });
  expect(snapshot("old-load-save-as", "previous-load")).toMatchObject({ type: "editorError", code: "stale_revision" });
  expect(document.activeElement).toBe(area);
  expect(area.value).toBe("x^2");
  expect(h.lastRevision()).toBe(0);
  const candidate = snapshot("exact-save-as", "load-save-as");
  expect(candidate).toMatchObject({ type: "snapshotReady", text: "正文\n\n$$\nx^2\n$$",
    revision: 0, blockMathSaveAsReceipt: { loadRequestID: "load-save-as" } });
  expect(h.lastRevision()).toBe(0);
  expect(document.activeElement).toBe(area);
  expect(snapshot("exact-save-as", "load-save-as")).toMatchObject({ type: "editorError", code: "request_conflict" });
  h.receive({ type: "markSaved", requestID: "copy-written", ...doc, text: candidate?.text,
    blockMathSaveAsReceipt: candidate?.blockMathSaveAsReceipt });
  expect(h.stateMessages().at(-1)?.state).toMatchObject({ revision: 1, dirty: false, canUndo: true });
  expect(document.querySelector(".block-math-editor")).toBeNull();
});

it("旧另存公式回执无法提交更新的草稿或重新加载的同一文档", async () => {
  const h = await bootMain();
  const document = h.dom.window.document;
  const raw = "$$\nx\n$$";
  const binding = { documentID: "math-save-stale", revision: 0 };
  function changeFormula(value: string) {
    const area = document.activeElement as HTMLTextAreaElement;
    area.value = value;
    area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
    return area;
  }
  function open(loadID: string) {
    h.receive({ type: "loadDocument", requestID: loadID, ...binding, text: raw });
    document.querySelector<HTMLButtonElement>('button[aria-label="编辑块公式"]')!.click();
    return changeFormula("x^2");
  }
  open("old-save-load");
  h.receive({ type: "createSnapshot", requestID: "prepare-save",
    ...binding, saveAsLoadRequestID: "old-save-load" });
  const candidate = h.sent.at(-1)!;
  const acknowledge = (requestID: string) => {
    h.receive({ type: "markSaved", requestID, ...binding, text: candidate.text,
      blockMathSaveAsReceipt: candidate.blockMathSaveAsReceipt });
    return h.sent.at(-1)!;
  };
  changeFormula("x^3");
  const latest = changeFormula("x^2");
  expect(acknowledge("old-draft")).toMatchObject({ type: "editorError", code: "command_rejected" });
  expect(document.activeElement).toBe(latest);
  expect(h.lastRevision()).toBe(0);
  const newArea = open("new-save-load");
  expect(acknowledge("old-document")).toMatchObject({ type: "editorError", code: "stale_revision" });
  expect(document.activeElement).toBe(newArea);
  expect(h.lastRevision()).toBe(0);
});

it("公式另存的图片重写使用已接受原文证明，并随写盘回执一次提交", async () => {
  const h = await bootMain();
  const document = h.dom.window.document;
  const from = "darter-draft://asset/example";
  const to = "Copy.assets/image.png";
  const raw = "![before](" + from + ")\n\n$$\nx\n$$";
  const binding = { documentID: "copy-formula-image", revision: 0 };
  h.receive({ type: "loadDocument", requestID: "picture-load", ...binding, text: raw });
  document.querySelector<HTMLButtonElement>('button[aria-label="编辑块公式"]')!.click();
  const area = document.activeElement as HTMLTextAreaElement;
  area.value = "x^2";
  area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
  const snapshot = (requestID: string, extra: Record<string, unknown> = {}) => {
    h.receive({ type: "createSnapshot", requestID, ...binding, saveAsLoadRequestID: "picture-load", ...extra });
    return h.sent.at(-1)!;
  };
  const before = snapshot("capture-image-owners");
  expect(before).toMatchObject({
    text: "![before](" + from + ")\n\n$$\nx^2\n$$",
    acceptedImageOwnership: { raw, imageURIs: [from] },
  });
  const rewrites = [{ assetID: "image-id", from, to }];
  expect(snapshot("invalid-image-proof", { imageOwnership: before.imageOwnership, rewrites }))
    .toMatchObject({ type: "editorError", code: "stale_revision" });
  const candidate = snapshot("plan-image-and-formula", { imageOwnership: before.acceptedImageOwnership, rewrites });
  expect(candidate).toMatchObject({
    type: "snapshotReady", revision: 0, text: "![before](" + to + ")\n\n$$\nx^2\n$$",
    imageOwnership: { imageURIs: [to] }, blockMathSaveAsReceipt: before.blockMathSaveAsReceipt,
  });
  expect(h.lastRevision()).toBe(0);
  expect(document.activeElement).toBe(area);
  const verification = { type: "markSaved", requestID: "verify-written-image-and-formula", ...binding,
    text: candidate.text, blockMathSaveAsReceipt: candidate.blockMathSaveAsReceipt,
    rewrites, verifyBlockMathSaveAs: true };
  h.receive(verification);
  expect(h.stateMessages().at(-1)?.state).toMatchObject({ revision: 0, dirty: false, canUndo: false });
  h.receive(verification);
  expect(h.lastRevision()).toBe(0);
  expect(document.activeElement).toBe(area);
  let decide!: (allowed: boolean) => void;
  const authorize = vi.fn(() => new Promise<boolean>(resolve => { decide = resolve; }));
  (h.dom.window as unknown as Window).webkit!.messageHandlers!.darterFormulaCopy = { postMessage: authorize };
  const adoption = { type: "markSaved", requestID: "check-copy-on-final-adoption", ...binding, text: candidate.text,
    blockMathSaveAsReceipt: candidate.blockMathSaveAsReceipt, rewrites, authorizeBlockMathSaveAs: true };
  h.receive(adoption);
  h.receive(adoption);
  expect(authorize).toHaveBeenCalledTimes(1);
  expect(area.readOnly).toBe(true);
  expect(h.lastRevision()).toBe(0);
  decide(false);
  await Promise.resolve();
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  expect(document.activeElement).toBe(area);
  expect(area.readOnly).toBe(false);
  expect(h.lastRevision()).toBe(0);
  h.receive(adoption);
  expect(authorize).toHaveBeenCalledTimes(1);
  expect(area.readOnly).toBe(false);
  h.receive({ ...adoption, requestID: "reconcile-image-and-formula" });
  decide(true);
  await Promise.resolve();
  expect(h.stateMessages().at(-1)?.state).toMatchObject({ revision: 1, dirty: false, canUndo: true });
  h.receive({ type: "createSnapshot", requestID: "committed-image-and-formula", ...binding, revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ text: candidate.text, imageOwnership: { revision: 1, imageURIs: [to] } });
});

it("只读图片描述符请求可读已加载源文件，普通保存仍要求投影证明", async () => {
  const h = await bootMain();
  const text = "  a\n===\n\n![图](Copy.assets/image.png)\n";
  const binding = { documentID: "descriptor-only", revision: 0 };
  h.receive({ type: "loadDocument", requestID: "load-older-source", ...binding, text });
  h.receive({ type: "createSnapshot", requestID: "reject-ordinary-snapshot", ...binding });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "editor_not_ready" });
  h.receive({ type: "createSnapshot", requestID: "read-image-descriptors", ...binding, imageDescriptorsOnly: true });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", ...binding, text,
    imageOwnership: { ...binding, raw: text, imageURIs: ["Copy.assets/image.png"] } });
  expect(h.lastRevision()).toBe(0);
});

it("公式可写状态只更新当前加载代际，状态变化时不提交公式", async () => {
  const h = await bootMain();
  const document = h.dom.window.document;
  const documentID = "math-policy";
  const raw = "甲段";
  const load = (requestID: string, blockMathEditingAllowed: boolean) =>
    h.receive({ type: "loadDocument", requestID, documentID, revision: 0, text: raw, blockMathEditingAllowed });
  const permissions = (requestID: string, loadRequestID: string, blockMathEditingAllowed: boolean, doc = documentID) =>
    h.receive({ type: "setBlockMathEditingAllowed", requestID, loadRequestID, documentID: doc, blockMathEditingAllowed });
  const query = (requestID: string) => {
    h.receive({ type: "queryState", requestID, verifyMathBlock: true });
    return h.sent.at(-1)!.state!;
  };
  load("math-writable-old", true);
  load("math-readonly-current", false);
  permissions("math-invalid-load", "math-writable-old", true);
  permissions("math-invalid-doc", "math-readonly-current", true, "old-document");
  expect(query("math-query-readonly").availableCommands).not.toContain("insertMathBlock");
  permissions("math-writable", "math-readonly-current", true);
  const target = query("math-query-writable");
  expect(target.availableCommands).toContain("insertMathBlock");
  h.receive({ type: "executeCommand", requestID: "math-open-writable", documentID, revision: 0,
    command: "insertMathBlock", selectionAnchor: target.selectionAnchor, selectionHead: target.selectionHead });
  const area = document.querySelector<HTMLTextAreaElement>(".block-math-editor textarea")!;
  permissions("math-revoked", "math-readonly-current", false);
  permissions("math-writable", "math-readonly-current", true);
  area.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", { bubbles: true, key: "Enter", metaKey: true }));
  expect(document.querySelector(".block-math-error")?.textContent).toContain("只读");
  area.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", { bubbles: true, key: "Escape" }));
  expect(query("math-query-cancel").availableCommands).not.toContain("insertMathBlock");
  h.receive({ type: "createSnapshot", requestID: "math-policy-snapshot", documentID, revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw, revision: 0 });
});

it("普通状态查询和选区广播只复用已有的块公式落点证明", async () => {
  const h = await bootMain();
  const { SourceAuthoritySession } = await import("./source-authority");
  const prove = vi.spyOn(SourceAuthoritySession.prototype, "captureBlockMathInsertion");
  try {
    const document = h.dom.window.document;
    h.receive({ type: "loadDocument", requestID: "math-proof-load", documentID: "math-proof", revision: 0,
      text: "中文正文\n\n后文" });
    const view = document.querySelector<HTMLElement>("#editor")!;
    const text = view.querySelector("p")!.firstChild!;
    const select = (anchor: number, head: number) => {
      view.focus();
      h.dom.window.getSelection()!.setBaseAndExtent(text, anchor, text, head);
      document.dispatchEvent(new h.dom.window.Event("selectionchange"));
    };
    select(2, 0);
    h.receive({ type: "queryState", requestID: "math-proof-ordinary", observeCommands: true });
    expect(prove).not.toHaveBeenCalled();
    h.receive({ type: "queryState", requestID: "math-proof-explicit", verifyMathBlock: true });
    expect(prove).toHaveBeenCalledTimes(1);
    expect(h.sent.at(-1)?.state?.availableCommands).toContain("insertMathBlock");
    h.receive({ type: "queryState", requestID: "math-proof-reuse" });
    expect(prove).toHaveBeenCalledTimes(1);
    expect(h.sent.at(-1)?.state?.availableCommands).toContain("insertMathBlock");
    select(0, 2);
    await settle();
    expect(h.sent.filter(message => message.type === "commandsChanged").at(-1)?.availableCommands)
      .not.toContain("insertMathBlock");
    expect(prove).toHaveBeenCalledTimes(1);
  } finally {
    prove.mockRestore();
  }
});

it.each(["insertMathBlock", "insertHorizontalRule"])("%s 没有可证明的顶层边界时禁用", async command => {
  const h = await bootMain();
  const document = h.dom.window.document;
  const raw = "前文\n\n```js\n没有结束的代码围栏";
  const doc = { documentID: "math-unsafe" };
  h.receive({ type: "loadDocument", requestID: "unsafe-load", ...doc, revision: 0, text: raw });
  const view = document.querySelector<HTMLElement>("#editor")!;
  view.focus();
  h.dom.window.getSelection()!.collapse(view.querySelector("code")!.firstChild!, 2);
  document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  h.receive({ type: "queryState", requestID: "unsafe-query", verifyMathBlock: true, verifyHorizontalRule: true });
  const target = h.sent.at(-1)!.state!;
  expect(target.selectionAnchor).toBe(raw.indexOf("没有") + 2);
  expect(target.availableCommands).not.toContain(command);
  h.receive({ type: "executeCommand", requestID: "unsafe-open", ...doc, revision: 0, command,
    selectionAnchor: target.selectionAnchor, selectionHead: target.selectionHead });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  const paragraph = view.querySelector("p")!.firstChild!;
  const code = view.querySelector("code")!.firstChild!;
  h.dom.window.getSelection()!.setBaseAndExtent(code, 2, paragraph, 0);
  document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  h.receive({ type: "queryState", requestID: "fallback-query", verifyMathBlock: true, verifyHorizontalRule: true });
  const fallback = h.sent.at(-1)!.state!;
  expect(fallback.availableCommands).toContain(command);
  h.receive({ type: "executeCommand", requestID: "fallback-open", ...doc, revision: 0, command,
    selectionAnchor: fallback.selectionAnchor, selectionHead: fallback.selectionHead });
  if (command === "insertMathBlock") {
    const area = document.querySelector<HTMLTextAreaElement>(".block-math-editor textarea")!;
    expect(area.closest("section")?.previousElementSibling?.tagName).toBe("P");
    area.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    h.receive({ type: "createSnapshot", requestID: "unsafe-snapshot", ...doc, revision: 0 });
    expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", revision: 0, text: raw });
  } else {
    expect(view.querySelector("hr")?.previousElementSibling?.tagName).toBe("P");
    h.receive({ type: "createSnapshot", requestID: "safe-snapshot", ...doc, revision: 1 });
    expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", revision: 1,
      text: "前文\n\n---\n\n\n\n```js\n没有结束的代码围栏" });
  }
});

it.each([
  ...["formatBold", "insertLink", "insertCodeBlock", "insertInlineMath", "insertMathBlock", "insertHorizontalRule", "insertMermaid"]
    .map(command => ({ command, raw: "中文正文\r\n", selector: "p" })),
  ...["formatTaskList", "formatIndentList", "formatOutdentList"]
    .map(command => ({ command, raw: "- 父项\r\n  - 邻项\n  - [X] 中文正文  \r\n", selector: "li[data-task-state] p" })),
])("$command 拒绝焦点、文档、修订、选区及草稿失配", async ({ command, raw, selector }) => {
  const h = await bootMain();
  const document = h.dom.window.document;
  const start = raw.indexOf("中文正文");
  const binding = { documentID: "format", revision: 0, selectionAnchor: start + 2, selectionHead: start };
  const attempt = (id: string, expected = "command_rejected", overrides: Record<string, unknown> = {}) => {
    h.receive({ type: "executeCommand", requestID: id, command, ...binding, ...overrides });
    expect(h.sent.find(message => message.requestID === id)).toMatchObject({ type: "editorError", code: expected });
  };
  const unavailable = (id: string) => {
    h.receive({ type: "queryState", requestID: id, verifyFormats: true, verifyInlineMath: true,
      verifyMathBlock: true, verifyHorizontalRule: true, verifyMermaid: true });
    expect(h.sent.at(-1)?.state).toMatchObject({ availableCommands: expect.not.arrayContaining([command]) });
  };
  attempt("no-document", "editor_not_ready");
  h.receive({ type: "loadDocument", requestID: "guard-load", documentID: "format", revision: 0, text: raw });
  const view = h.editorHost().querySelector<HTMLElement>("#editor")!;
  view.focus();
  const text = view.querySelector(selector)!.firstChild!;
  const selection = h.dom.window.getSelection()!;
  selection.setBaseAndExtent(text, 2, text, 0);
  document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  h.receive({ type: "queryState", requestID: "guard-target", observeCommands: true, verifyFormats: true,
    verifyInlineMath: true, verifyMathBlock: true, verifyHorizontalRule: true, verifyMermaid: true });
  expect(h.sent.at(-1)?.state).toMatchObject({ ...binding, availableCommands: expect.arrayContaining([command]) });
  attempt("wrong-document", "stale_revision", { documentID: "previous" });
  attempt("wrong-revision", "stale_revision", { revision: 1 });
  attempt("swapped-direction", "command_rejected", { selectionAnchor: start, selectionHead: start + 2 });

  selection.collapse(text, 4);
  // The live selection has moved, and PM has not consumed its selectionchange yet.
  attempt("pending-selection");
  selection.setBaseAndExtent(text, 2, text, 0);
  document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  if ((command.startsWith("format") && command !== "formatBold") || command === "insertInlineMath") {
    const permission = { type: "setBlockMathEditingAllowed", documentID: "format", loadRequestID: "guard-load" };
    h.receive({ ...permission, requestID: "guard-revoke", blockMathEditingAllowed: false });
    unavailable("permission-availability");
    attempt("permission-revoked");
    h.receive({ ...permission, requestID: "guard-restore", blockMathEditingAllowed: true });
  }
  view.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true }));
  unavailable("composing-availability");
  attempt("active-composition");
  view.dispatchEvent(new h.dom.window.CompositionEvent("compositionend", { bubbles: true }));
  await settle();
  h.searchButton().click();
  unavailable("search-availability");
  attempt("search-focus");
  h.searchClose().click();
  h.toggle().focus();
  unavailable("button-availability");
  attempt("button-focus");

  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.setSelectionRange(0, 2, "backward");
  const sourceVerification = {
    verifyFormats: command === "formatBold" || command === "formatTaskList",
    verifyHorizontalRule: command === "insertHorizontalRule",
    verifySourceLink: command === "insertLink",
    verifyInlineMath: command === "insertInlineMath",
    verifyMathBlock: command === "insertMathBlock",
    verifyMermaid: command === "insertMermaid",
  };
  const supportsSource = Object.values(sourceVerification).some(Boolean);
  if (supportsSource) {
    h.receive({ type: "queryState", requestID: "source-availability", ...sourceVerification });
    expect(h.sent.at(-1)?.state).toMatchObject({ availableCommands: expect.arrayContaining([command]),
      sourceDraftBinding: { viewMode: "source" } });
  } else unavailable("source-availability");
  attempt("source-mode");
  h.receive({ type: "executeCommand", requestID: "format-split", documentID: "format", revision: 0, command: "splitMode" });
  area.value = "保留草稿\n";
  area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true, inputType: "insertText" }));
  area.setSelectionRange(0, 2, "backward");
  if (supportsSource) {
    h.receive({ type: "queryState", requestID: "split-availability", ...sourceVerification });
    expect(h.sent.at(-1)?.state).toMatchObject({ availableCommands: expect.arrayContaining([command]),
      sourceDraftBinding: { viewMode: "split" } });
  } else unavailable("split-availability");
  attempt("split-draft");
  expect(area.value).toBe("保留草稿\n");
  expect(h.lastRevision()).toBe(0);
  h.sourceCancel().click();
  h.receive({ type: "createSnapshot", requestID: "guard-snapshot", documentID: "format", revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw, revision: 0 });

  const readOnly = "中文\r正文";
  h.receive({ type: "loadDocument", requestID: "read-only-load", documentID: "read-only", revision: 0, text: readOnly });
  expect(h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")?.readOnly).toBe(true);
  unavailable("readonly-availability");
  attempt("read-only", "command_rejected", { documentID: "read-only", selectionAnchor: 0 });
  h.receive({ type: "createSnapshot", requestID: "read-only-snapshot", documentID: "read-only", revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: readOnly, revision: 0 });
});

it.each([
  {
    command: "insertHorizontalRule",
    verification: { verifyHorizontalRule: true },
    expected: "\uFEFF甲段\r\n\r\n---\r\n\r\n\r\n\n乙段\r\n",
  },
  {
    command: "insertMathBlock",
    verification: { verifyMathBlock: true },
    expected: "\uFEFF甲段\r\n\r\n$$\r\n\r\n$$\r\n\n乙段\r\n",
  },
  {
    command: "insertInlineMath",
    verification: { verifyInlineMath: true },
    expected: "\uFEFF$甲$段\r\n\n乙段\r\n",
  },
  {
    command: "insertMermaid",
    verification: { verifyMermaid: true },
    expected: "\uFEFF甲段\r\n\r\n```mermaid\r\nflowchart TD\r\nA --> B\r\n```\r\n\n乙段\r\n",
  },
] as const)("源码 $command 拒绝相同修订下旧的加载与草稿版本", async ({ command, verification, expected }) => {
  const h = await bootMain();
  const documentID = "source-insertion";
  const raw = "\uFEFF甲段\r\n\n乙段\r\n";
  const load = (requestID: string) => {
    h.receive({ type: "loadDocument", requestID, documentID, revision: 0, text: raw });
    h.sourceMode().click();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("#editor")!;
    area.setSelectionRange(1, 2, "backward");
    return area;
  };
  const query = (requestID: string) => {
    h.receive({ type: "queryState", requestID, ...verification });
    const state = h.sent.at(-1)!.state!;
    expect(state.availableCommands).toContain(command);
    const { selectionAnchor, selectionHead, sourceDraftBinding } = state;
    return { documentID, revision: state.revision, selectionAnchor, selectionHead, sourceDraftBinding };
  };
  const execute = (requestID: string, binding: ReturnType<typeof query>) => {
    h.receive({ type: "executeCommand", requestID, command, ...binding });
    return h.sent.find(message => message.requestID === requestID);
  };
  load("first-source-load");
  const previousLoad = query("first-source-query");
  const area = load("second-source-load");
  const previousDraft = query("second-source-query");
  expect(execute("stale-source-load", previousLoad)).toMatchObject({ code: "command_rejected" });
  expect(execute("other-document", { ...previousDraft, documentID: "other" })).toMatchObject({ code: "stale_revision" });

  for (const text of ["\uFEFF新段\n\n乙段\n", "\uFEFF甲段\n\n乙段\n"]) {
    area.value = text;
    area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
    area.setSelectionRange(1, 2, "backward");
  }
  const current = query("current-source-query");
  expect(execute("stale-source-draft", previousDraft)).toMatchObject({ code: "command_rejected" });
  expect(execute("missing-source-binding", { ...current, sourceDraftBinding: undefined }))
    .toMatchObject({ code: "command_rejected" });
  expect(execute("new-source-draft", current)).toMatchObject({ type: "stateChanged", state: { revision: 0, dirty: false } });
  expect(area.value).toBe(expected.replaceAll("\r\n", "\n"));
  h.sourceApply().click();
  h.receive({ type: "createSnapshot", requestID: "source-insertion-snapshot", documentID, revision: 1 });
  expect(h.sent.find(message => message.requestID === "source-insertion-snapshot")).toMatchObject({
    type: "snapshotReady", text: expected, revision: 1,
  });
});

it("在分栏预览渲染只读任务复选框，并将嵌套列表放在任务正文内", async () => {
  const h = await bootMain();
  const text = "- 普通项\r\n- [ ] 未完成  \r\n  - [x] 已完成\r\n- [X] 大写标记\r\n";
  h.receive({ type: "loadDocument", requestID: "task-preview-load", documentID: "task-preview", revision: 0, text });
  h.dom.window.document.querySelector<HTMLButtonElement>(".editor-mode-split")!.click();

  const list = h.editorHost().querySelector(".source-split-preview > ul")!;
  const plainItem = list.querySelector(":scope > li:first-child")!;
  expect(plainItem.querySelector(":scope > p")?.textContent).toBe("普通项");
  expect(plainItem.querySelector("input")).toBeNull();
  const items = Array.from(list.querySelectorAll("li[data-task-state]"));
  expect(items.map(item => item.getAttribute("data-task-state"))).toEqual([" ", "x", "X"]);
  for (const [index, item] of items.entries()) {
    const checkbox = item.querySelector<HTMLInputElement>(":scope > .inkora-task-control > input.inkora-task-checkbox");
    expect(checkbox).toMatchObject({ type: "checkbox", disabled: true, checked: index > 0 });
    expect(checkbox?.hasAttribute("checked")).toBe(index > 0);
    expect(checkbox?.getAttribute("aria-hidden")).toBe("true");
    expect(item.querySelector(":scope > .inkora-task-content > p")?.textContent?.trim())
      .toBe(["未完成", "已完成", "大写标记"][index]);
  }
  expect(items[0].querySelector(":scope > .inkora-task-content > p + ul > li")).toBe(items[1]);
  expect(items[0].textContent?.trim()).toBe("未完成已完成");
  h.sourceCancel().click();
  h.receive({ type: "createSnapshot", requestID: "task-preview-snapshot", documentID: "task-preview", revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", revision: 0, text });
});

it("从分栏源码插入最小可用脚注编号，保留反向选区内容及相邻原文字节", async () => {
  const h = await bootMain();
  const documentID = "footnote";
  const loadRequestID = "footnote-load";
  const text = "\uFEFF中文段落[^1]\r\n# 保留  \n\n[^3]: 三";
  const expected = "\uFEFF中文[^2]段落[^1]\r\n\r\n[^2]: \r\n\r\n# 保留  \n\n[^3]: 三";
  h.receive({ type: "loadDocument", requestID: loadRequestID, documentID, revision: 0, text });
  h.dom.window.document.querySelector<HTMLButtonElement>(".editor-mode-split")!.click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.setSelectionRange(1, 3, "backward");
  h.receive({ type: "queryState", requestID: "footnote-query", verifyFootnote: true });
  const { availableCommands, selectionAnchor, selectionHead, sourceDraftBinding } = h.sent.at(-1)!.state!;
  expect(availableCommands).toContain("insertFootnote");
  expect([selectionAnchor, selectionHead]).toEqual([3, 1]);
  expect(sourceDraftBinding).toMatchObject({ viewMode: "split", loadRequestID });
  h.receive({ type: "executeCommand", requestID: "footnote-insert", command: "insertFootnote",
    documentID, revision: 0, loadRequestID, selectionAnchor, selectionHead, sourceDraftBinding });
  await vi.waitFor(() => {
    expect(area.value).toBe(expected.replaceAll("\r\n", "\n"));
  });
  const caret = area.value.indexOf("[^2]: ") + "[^2]: ".length;
  expect([area.selectionStart, area.selectionEnd]).toEqual([caret, caret]);
  const preview = h.dom.window.document.querySelector(".source-split-preview")!;
  expect(preview.querySelector(".footnote-reference[data-footnote-label='2']")).not.toBeNull();
  expect(preview.querySelector(".footnote-definition[data-footnote-label='2']")).not.toBeNull();
  expect(h.lastRevision()).toBe(0);
  h.receive({ type: "createSnapshot", requestID: "uncommitted-footnote-snapshot", documentID, revision: 0 });
  expect(h.sent.find(m => m.requestID === "uncommitted-footnote-snapshot")).toMatchObject({ code: "editor_not_ready" });
  h.receive({ type: "executeCommand", requestID: "footnote-undo", command: "undo", documentID, revision: 0 });
  expect(area.value).toBe(text.replaceAll("\r\n", "\n"));
  expect([area.selectionStart, area.selectionEnd, area.selectionDirection]).toEqual([1, 3, "backward"]);
  h.receive({ type: "executeCommand", requestID: "footnote-redo", command: "redo", documentID, revision: 0 });
  expect([area.selectionStart, area.selectionEnd]).toEqual([caret, caret]);
  h.sourceApply().click();
  h.receive({ type: "createSnapshot", requestID: "footnote-snapshot", documentID, revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", revision: 1, text: expected });
});

it("脚注编号和撤销使用已有源码草稿，取消后仍是当前原文", async () => {
  const h = await bootMain();
  const documentID = "edited-footnote";
  const loadRequestID = "edited-footnote-load";
  const text = "当前原文\n";
  const draft = "中文段落[^1]\n\n[^3]: 三";
  h.receive({ type: "loadDocument", requestID: loadRequestID, documentID, revision: 0, text });
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.value = draft;
  area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
  area.setSelectionRange(0, 2, "forward");
  h.receive({ type: "queryState", requestID: "edited-footnote-query", verifyFootnote: true });
  const { selectionAnchor, selectionHead, sourceDraftBinding } = h.sent.at(-1)!.state!;
  h.receive({ type: "executeCommand", requestID: "edited-footnote-insert", command: "insertFootnote",
    documentID, revision: 0, loadRequestID, selectionAnchor, selectionHead, sourceDraftBinding });
  await vi.waitFor(() => expect(area.value).toBe("中文[^2]段落[^1]\n\n[^2]: \n\n[^3]: 三"));
  h.receive({ type: "executeCommand", requestID: "edited-footnote-undo", command: "undo", documentID, revision: 0 });
  expect(area.value).toBe(draft);
  expect([area.selectionStart, area.selectionEnd, area.selectionDirection]).toEqual([0, 2, "forward"]);
  h.sourceCancel().click();
  h.receive({ type: "createSnapshot", requestID: "canceled-footnote-snapshot", documentID, revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", revision: 0, text });
});

it.each([
  ["", 0, "[^1]\n\n[^1]: "],
  ["\uFEFF", 1, "\uFEFF[^1]\n\n[^1]: "],
  ["\r\n  \r\n", 2, "\r\n [^1] \r\n\r\n[^1]: \r\n"],
  ["前段\r\n\r\n后段", 3, "前段\r\n\r\n[^1]\r\n\r\n[^1]: \r\n\r\n后段"],
  ["甲行\r\n乙行\n\n尾段", 1, "甲[^1]行\r\n乙行\n\n[^1]: \n\n尾段"],
  ["正文\n\n`[^1]`", 2, "正文[^1]\n\n[^1]: \n\n`[^1]`"],
])("源码脚注支持空段并只避让已解析标签 %j", async (text, offset, expected) => {
  const h = await bootMain();
  const documentID = "source-footnote";
  const loadRequestID = "source-footnote-load";
  h.receive({ type: "loadDocument", requestID: loadRequestID, documentID, revision: 0, text });
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.setSelectionRange(offset, offset);
  h.receive({ type: "queryState", requestID: "source-footnote-query", verifyFootnote: true });
  const { availableCommands, selectionAnchor, selectionHead, sourceDraftBinding } = h.sent.at(-1)!.state!;
  expect(availableCommands).toContain("insertFootnote");
  h.receive({ type: "executeCommand", requestID: "source-footnote-insert", command: "insertFootnote",
    documentID, revision: 0, loadRequestID, selectionAnchor, selectionHead, sourceDraftBinding });
  await vi.waitFor(() => expect(area.value).toBe(expected.replaceAll("\r\n", "\n")));
  expect(area.selectionStart).toBe(area.value.indexOf("[^1]: ") + 6);
  h.sourceApply().click();
  h.receive({ type: "createSnapshot", requestID: "source-footnote-snapshot", documentID, revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", revision: 1, text: expected });
});

it.each([
  ["正文 `代码` 尾", 5, 5],
  ["正文 `代码` 尾", 1, 9],
  ["正文 [链接](./x) 尾", 5, 5],
  ["正文 [链接](./x) 尾", 1, 14],
  ["正文 [^1] 尾", 5, 5],
  ["正文 [^1] 尾", 1, 8],
  ["正文 ![图](./x) 尾", 5, 5],
  ["正文\n\n后段", 1, 5],
  ["正文\n\n[^1]: 保护", 12, 12],
  ["正文\n\n[^坏]: 诊断", 1, 1],
  ["正文\n\n    缩进代码", 1, 1],
  ["正文\r末段", 1, 1],
  ["```\n代码\n```", 5, 5],
  ["| 表 |\n| - |\n| 格 |", 14, 14],
  ["# 标题", 3, 3],
  ["> 引用", 3, 3],
  ["- 列表", 3, 3],
  [": 不是脚注定义", 0, 0],
])("源码脚注拒绝不安全选区 %j (%i → %i)", async (text, start, end) => {
  const authorize = vi.fn(async () => true);
  const h = await bootMain(authorize);
  const documentID = "unsafe-footnote";
  const loadRequestID = "unsafe-footnote-load";
  h.receive({ type: "loadDocument", requestID: loadRequestID, documentID, revision: 0, text });
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  const original = area.value;
  area.setSelectionRange(start, end);
  h.receive({ type: "queryState", requestID: "unsafe-footnote-query", verifyFootnote: true });
  const state = h.sent.at(-1)!.state!;
  expect(state.availableCommands).not.toContain("insertFootnote");
  h.receive({ type: "executeCommand", requestID: "unsafe-footnote-insert", command: "insertFootnote",
    documentID, revision: 0, loadRequestID, selectionAnchor: start, selectionHead: end,
    sourceDraftBinding: state.sourceDraftBinding });
  expect(h.sent.find(m => m.requestID === "unsafe-footnote-insert")).toMatchObject({ code: "command_rejected" });
  expect(authorize).not.toHaveBeenCalled();
  expect(area.value).toBe(original);
});

it.each(["draft", "selection", "preview", "composition", "permission", "window"] as const)(
  "源码脚注授权等待期间拒绝 %s 变化", async change => {
    let resolve!: (allowed: boolean) => void;
    const reply = new Promise<boolean>(finish => { resolve = finish; });
    const authorize = vi.fn(() => reply);
    const h = await bootMain(authorize);
    const documentID = "pending-footnote";
    const loadRequestID = "pending-footnote-load";
    const text = "正文";
    h.receive({ type: "loadDocument", requestID: loadRequestID, documentID, revision: 0, text });
    h.dom.window.document.querySelector<HTMLButtonElement>(".editor-mode-split")!.click();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
    area.setSelectionRange(0, 1, "forward");
    h.receive({ type: "queryState", requestID: "pending-footnote-query", verifyFootnote: true });
    const { selectionAnchor, selectionHead, sourceDraftBinding } = h.sent.at(-1)!.state!;
    const requestID = "pending-footnote-insert";
    const command = { type: "executeCommand", requestID, command: "insertFootnote",
      documentID, revision: 0, loadRequestID, selectionAnchor, selectionHead, sourceDraftBinding };
    h.receive({ ...command, requestID: "missing-footnote-binding", sourceDraftBinding: undefined });
    expect(h.sent.at(-1)).toMatchObject({ code: "command_rejected" });
    h.receive(command);
    expect(authorize).toHaveBeenCalledExactlyOnceWith(requestID);
    if (change === "draft") {
      for (const value of ["改稿", text]) {
        area.value = value;
        area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
      }
      area.setSelectionRange(0, 1, "forward");
    } else if (change === "selection") {
      area.setSelectionRange(0, 1, "backward");
    } else if (change === "preview") {
      h.dom.window.document.querySelector<HTMLElement>(".source-split-preview")!.focus();
    } else if (change === "composition") {
      area.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true }));
    } else {
      const permission = { type: "setBlockMathEditingAllowed", documentID, loadRequestID };
      if (change === "permission") {
        h.receive({ ...permission, requestID: "revoke-footnote", blockMathEditingAllowed: false });
      }
      // Native also republishes an unchanged writable state when the window loses key.
      h.receive({ ...permission, requestID: "refresh-footnote", blockMathEditingAllowed: true });
    }
    resolve(true);
    await vi.waitFor(() => {
      expect(h.sent.find(m => m.requestID === requestID)).toMatchObject({ code: "command_rejected" });
    });
    expect(area.value).toBe(text);
    expect(h.lastRevision()).toBe(0);
    h.receive(command);
    expect(authorize).toHaveBeenCalledTimes(1);
  },
);

it("分栏源码的粗体菜单保留反向选区和草稿历史，并立即更新预览", async () => {
  const h = await bootMain();
  const documentID = "source-inline";
  const raw = "\uFEFF前 中文 后\r\n\r\n尾段  \n";
  h.receive({ type: "loadDocument", requestID: "load-inline", documentID, revision: 0, text: raw });
  h.dom.window.document.querySelector<HTMLButtonElement>(".editor-mode-split")!.click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.setSelectionRange(3, 5, "backward");
  h.receive({ type: "queryState", requestID: "query-inline", verifyFormats: true });
  const { selectionAnchor, selectionHead, sourceDraftBinding, availableCommands } = h.sent.at(-1)!.state!;
  expect(availableCommands).toContain("formatBold");
  h.receive({ type: "executeCommand", requestID: "bold-inline", command: "formatBold", documentID, revision: 0,
    selectionAnchor, selectionHead, sourceDraftBinding });
  expect(area.value).toBe("\uFEFF前 **中文** 后\n\n尾段  \n");
  expect([area.selectionStart, area.selectionEnd, area.selectionDirection]).toEqual([5, 7, "backward"]);
  expect(h.dom.window.document.querySelector(".source-split-preview strong")?.textContent).toBe("中文");
  h.receive({ type: "executeCommand", requestID: "undo-inline", command: "undo", documentID, revision: 0 });
  expect(area.value).toBe(raw.replaceAll("\r\n", "\n"));
  expect([area.selectionStart, area.selectionEnd, area.selectionDirection]).toEqual([3, 5, "backward"]);
  h.sourceCancel().click();
  h.receive({ type: "createSnapshot", requestID: "canceled-inline", documentID, revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw, revision: 0 });
});

it("源码行内命令拒绝过期草稿、权限代次变化、组合输入和预览焦点", async () => {
  const h = await bootMain();
  const documentID = "inline-guards";
  const loadRequestID = "inline-guards-load";
  const revision = 0;
  const raw = "正文和 [链接](./目标)\r\n";
  h.receive({ type: "loadDocument", requestID: loadRequestID, documentID, revision, text: raw });
  const dom = h.dom.window;
  dom.document.querySelector<HTMLButtonElement>(".editor-mode-split")!.click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  let request = 0;
  const query = () => {
    h.receive({ type: "queryState", requestID: `inline-query-${request++}`, verifyFormats: true, verifySourceLink: true });
    return h.sent.at(-1)!.state!;
  };
  const command = "formatBold";
  const execute = ({ selectionAnchor, selectionHead, sourceDraftBinding }: ReturnType<typeof query>) => {
    const requestID = `inline-execute-${request++}`;
    h.receive({ type: "executeCommand", requestID, command, documentID, revision,
      selectionAnchor, selectionHead, sourceDraftBinding });
    expect(h.sent.find(message => message.requestID === requestID)).toMatchObject({ code: "command_rejected" });
  };
  area.setSelectionRange(1, 1);
  expect(query().availableCommands).not.toContain(command);
  area.setSelectionRange(0, 2, "backward");
  const beforeTyping = query();
  expect(beforeTyping.availableCommands).toContain(command);
  area.value = "新段和 [链接](./目标)\n";
  area.dispatchEvent(new dom.InputEvent("input", { bubbles: true }));
  area.setSelectionRange(0, 2, "backward");
  const beforePermission = query();
  expect(beforePermission.availableCommands).toContain(command);
  execute(beforeTyping);

  for (const allowed of [false, true]) {
    h.receive({ type: "setBlockMathEditingAllowed", requestID: `inline-permission-${allowed}`,
      documentID, loadRequestID, blockMathEditingAllowed: allowed });
    expect(query().availableCommands?.includes(command)).toBe(allowed);
  }
  execute(beforePermission);
  const beforeComposition = query();
  area.dispatchEvent(new dom.CompositionEvent("compositionstart", { bubbles: true }));
  expect(query().availableCommands).not.toContain(command);
  execute(beforeComposition);
  area.dispatchEvent(new dom.CompositionEvent("compositionend", { bubbles: true }));
  await settle();
  const beforePreview = query();
  expect(beforePreview.availableCommands).toContain(command);
  dom.document.querySelector<HTMLElement>(".source-split-preview")!.focus();
  expect(query().availableCommands).not.toContain(command);
  execute(beforePreview);
  expect(area.value).toBe("新段和 [链接](./目标)\n");
  expect(h.lastRevision()).toBe(revision);
});

it.each([
  ["-", "[ ] "], ["*", "[ ] "], ["+", "[ ] "], ["007)", "[ ] "], ["3.", "[ ] "],
  ["*", ""],
])("分栏任务列表保留 %s 标记和混合换行，并可撤销重做", async (marker, checkbox) => {
  const h = await bootMain();
  const documentID = "source-task";
  const originalCheckbox = checkbox ? "" : "[X] ";
  const raw = `\uFEFF${marker} ${originalCheckbox}甲正文  \r\n\r\n保留  \n`;
  const expected = `\uFEFF${marker} ${checkbox}甲正文  \r\n\r\n保留  \n`;
  const document = h.dom.window.document;
  h.receive({ type: "loadDocument", requestID: "load-task", documentID, revision: 0, text: raw });
  document.querySelector<HTMLButtonElement>(".editor-mode-split")!.click();
  const area = document.querySelector<HTMLTextAreaElement>("textarea#editor")!;
  const start = area.value.indexOf("甲正文");
  area.setSelectionRange(start, start + 2, "backward");
  h.receive({ type: "queryState", requestID: "format-menu-task", verifyFormats: true });
  const state = h.sent.at(-1)!.state!;
  expect(state.availableCommands).toContain("formatTaskList");
  expect(state.taskListActive ?? false).toBe(!checkbox);
  const { selectionAnchor, selectionHead, sourceDraftBinding } = state;
  h.receive({ type: "executeCommand", requestID: "toggle-source-task", command: "formatTaskList", documentID,
    revision: 0, selectionAnchor, selectionHead, sourceDraftBinding });
  const newStart = expected.indexOf("甲正文");
  expect(area.value).toBe(expected.replaceAll("\r\n", "\n"));
  expect([area.selectionStart, area.selectionEnd, area.selectionDirection]).toEqual([newStart, newStart + 2, "backward"]);
  expect(!!document.querySelector(".source-split-preview li[data-task-state]")).toBe(!!checkbox);
  for (const [command, text, offset] of [["undo", raw, start], ["redo", expected, newStart]] as const) {
    h.receive({ type: "executeCommand", requestID: command, command, documentID, revision: 0 });
    expect(area.value).toBe(text.replaceAll("\r\n", "\n"));
    expect([area.selectionStart, area.selectionEnd, area.selectionDirection]).toEqual([offset, offset + 2, "backward"]);
  }
  h.sourceApply().click();
  h.receive({ type: "createSnapshot", requestID: "task-snapshot", documentID, revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", revision: 1, text: expected });
});

it.each([
  ["formatHeading1", "正文", "# 正文", "h1"],
  ["formatHeading2", "  #\t正文 ###  ", "  ##\t正文 ###  ", "h2"],
  ["formatHeading2", "正文  \r\n次行", "正文  \r\n次行\r\n---", "h2"],
  ["formatHeading3", "正文\r\n====", "### 正文\r\n", "h3"],
  ["formatHeading4", "正文", "#### 正文", "h4"],
  ["formatHeading5", "正文", "##### 正文", "h5"],
  ["formatHeading6", "正文", "###### 正文", "h6"],
  ["formatIncreaseHeading", "__正文__ &amp; ", "###### __正文__ &amp; ", "h6"],
  ["formatDecreaseHeading", "__正文__  \r\n====\t", "__正文__  \r\n----\t", "h2"],
  ["formatDecreaseHeading", "__正文__  \r\n----\t", "### __正文__  \r\n\t", "h3"],
  ["formatDecreaseHeading", "###### 正文 ###  ", "正文  ", "p"],
  ["formatDecreaseHeading", "前段\r\n###### 正文", "前段\r\n\r\n正文", "p"],
  ["formatDecreaseHeading", "前段\n###### 正文\r\n后段", "前段\n\r\n正文\r\n\r\n后段", "p"],
  ["formatIncreaseHeading", "正文 ##  ", "###### 正文 \\##  ", "h6"],
  ["formatDecreaseHeading", "###### - 正文", "\\- 正文", "p"],
  ["formatDecreaseHeading", "###### 1. 正文", "1\\. 正文", "p"],
  ["formatIncreaseHeading", "- 首段\r\n\r\n  正文", "- 首段\r\n\r\n  ###### 正文", "li h6"],
  ["formatDecreaseHeading", "- 首段\r\n\r\n  ###### 正文", "- 首段\r\n\r\n  正文", "li p"],
  ["formatParagraph", "### 正文 ###  ", "正文  ", "p"],
  ["formatParagraph", "## 正文\r\n下段", "正文\r\n\r\n下段", "p"],
  ["formatParagraph", "> ## 正文\n> 下段", "> 正文\n> \n> 下段", "blockquote p"],
  ["formatParagraph", "正文\r\n---", "正文\r\n", "p"],
  ["formatParagraph", "正文  \r\n=== \t", "正文  \r\n \t", "p"],
  ["formatParagraph", "正文\r\n---\n下段", "正文\r\n\n下段", "p"],
  ["formatBulletList", "正文", "- 正文", "ul li"],
  ["formatBulletList", "正文\n\n- 后段", "+ 正文\n\n- 后段", "ul li"],
  ["formatTaskList", "正文\n\n- 后段", "+ [ ] 正文\n\n- 后段", "li[data-task-state]"],
  ["formatOrderedList", "正文\n\n1. 后段", "1) 正文\n\n1. 后段", "ol li"],
  ["formatOrderedList", "+ [X] 正文", "1. [X] 正文", "ol li"],
  ["formatOrderedList", "- 正文\r\n  - 子项", "1. 正文\r\n   - 子项", "ol li ul"],
  ["formatBulletList", "3) 前项\r\n8) 正文\r\n9) 后项", "3) 前项\r\n- 正文\r\n9) 后项", "ul li"],
  ["formatBulletList", "- 前项\n\n1. 正文\n\n- 后项", "- 前项\n\n+ 正文\n\n- 后项", "ul li"],
  ["formatIndentList", "+ 父项\r\n  + 子项\n  + [X] 正文", "+ 父项\r\n  + 子项\n    + [X] 正文", "ul ul ul li"],
  ["formatOutdentList", "1. 父项\r\n   1. [X] 正文", "1. 父项\r\n1. [X] 正文", "ol li:nth-child(2)"],
  ["formatQuote", "正文  \r\n次行\t", "> 正文  \r\n> 次行\t", "blockquote"],
] as const)("源码格式 %s 只改 %j 的目标定界符", async (command, initial, transformed, selector) => {
  const h = await bootMain();
  const documentID = "source-block-format";
  const raw = `\uFEFF${initial}\r\n\n尾段  \r\n`;
  const expected = `\uFEFF${transformed}\r\n\n尾段  \r\n`;
  const document = h.dom.window.document;
  h.receive({ type: "loadDocument", requestID: "load-block", documentID, revision: 0, text: raw });
  document.querySelector<HTMLButtonElement>(".editor-mode-split")!.click();
  const area = document.querySelector<HTMLTextAreaElement>("textarea#editor")!;
  const start = area.value.indexOf("正文");
  area.setSelectionRange(start, start + 2, "backward");
  h.receive({ type: "queryState", requestID: "format-menu-block", verifyFormats: true });
  const { availableCommands, selectionAnchor, selectionHead, sourceDraftBinding } = h.sent.at(-1)!.state!;
  expect(availableCommands).toContain(command);
  h.receive({ type: "executeCommand", requestID: "format-block", command, documentID, revision: 0,
    selectionAnchor, selectionHead, sourceDraftBinding });
  expect(h.sent.find(message => message.requestID === "format-block")).toMatchObject({
    type: "stateChanged", state: { revision: 0, dirty: false },
  });
  expect(area.value).toBe(expected.replaceAll("\r\n", "\n"));
  expect(area.value.slice(area.selectionStart, area.selectionEnd)).toBe("正文");
  expect(area.selectionDirection).toBe("backward");
  expect(document.querySelector(`.source-split-preview ${selector}`)).not.toBeNull();
  h.sourceApply().click();
  h.receive({ type: "createSnapshot", requestID: "block-snapshot", documentID, revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", revision: 1, text: expected });
});

it.each([
  "```js\r\n普通正文\n```", "> [!NOTE] 普通正文", "正文\n\n普通正文\n\n==诊断==", "a | b\n--- | ---\n普通正文 | c",
])("不在诊断或受保护结构中执行源码格式 %j", async raw => {
  const h = await bootMain();
  const documentID = "source-format-refusal";
  h.receive({ type: "loadDocument", requestID: "load-format-refusal", documentID, revision: 0, text: raw });
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  const start = area.value.indexOf("普通正文");
  area.setSelectionRange(start, start + 2, "backward");
  h.receive({ type: "queryState", requestID: "verify-format-refusal", verifyFormats: true });
  const { sourceDraftBinding, selectionAnchor, selectionHead, availableCommands } = h.sent.at(-1)!.state!;
  const blockFormatCommands: readonly string[] = SOURCE_BLOCK_FORMAT_COMMANDS;
  expect(availableCommands?.filter(command => blockFormatCommands.includes(command))).toEqual([]);
  h.receive({ type: "executeCommand", requestID: "execute-format-refusal", documentID, revision: 0,
    command: "formatHeading2", sourceDraftBinding, selectionAnchor, selectionHead });
  expect(h.sent.find(message => message.requestID === "execute-format-refusal")).toMatchObject({ code: "command_rejected" });
  expect(area.value).toBe(raw.replaceAll("\r\n", "\n"));
});

it.each([
  ["\uFEFF", 1, "formatHeading2", "\uFEFF## "],
  ["", 0, "formatTaskList", "- [ ] "],
  ["", 0, "formatQuote", "> "],
  ["\n\n- 后段", 0, "formatTaskList", "+ [ ] \n\n- 后段"],
  ["\uFEFF## 正文  \r\n", 1, "formatHeading1", "\uFEFF# 正文  \r\n"],
  ["正文\n====\n", 5, "formatHeading2", "正文\n----\n"],
  ["正文\r\n====", 5, "formatParagraph", "正文"],
  ["# ###", 3, "formatParagraph", ""],
  ["## \t", 0, "formatParagraph", " \t"],
  ["##  \r\n\r\n后段", 0, "formatParagraph", "  \r\n\r\n后段"],
  ["前段\r\n###### 正文", 11, "formatDecreaseHeading", "前段\r\n\r\n正文"],
  ["######", 6, "formatIncreaseHeading", "##### "],
  ["- [X] 正文", 2, "formatTaskList", "- 正文"],
])("源码光标可在已归属的块前缀和空行应用格式 %j @ %d", async (raw, offset, command, expected) => {
  const h = await bootMain();
  const documentID = "source-format-marker";
  h.receive({ type: "loadDocument", requestID: "load-marker", documentID, revision: 0, text: raw });
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.setSelectionRange(offset, offset);
  h.receive({ type: "queryState", requestID: "verify-marker", verifyFormats: true });
  const { sourceDraftBinding, selectionAnchor, selectionHead, availableCommands } = h.sent.at(-1)!.state!;
  expect(availableCommands).toContain(command);
  h.receive({ type: "executeCommand", requestID: "format-marker", documentID, revision: 0,
    command, sourceDraftBinding, selectionAnchor, selectionHead });
  expect(area.value).toBe(expected.replaceAll("\r\n", "\n"));
});

it("源码格式命令拒绝旧权限、选区、模式及加载代次，取消草稿零写入", async () => {
  const h = await bootMain();
  const document = h.dom.window.document;
  const documentID = "source-format-permission";
  const raw = "* [X] 正文\r\n\r\n保留  \n";
  function load(loadRequestID: string) {
    h.receive({ type: "loadDocument", requestID: loadRequestID, documentID, revision: 0, text: raw });
    document.querySelector<HTMLButtonElement>(".editor-mode-split")!.click();
    return document.querySelector<HTMLTextAreaElement>("textarea#editor")!;
  }
  let area = load("format-first-load");
  const select = () => area.setSelectionRange(6, 8, "backward");
  const verify = (id: string) => {
    h.receive({ type: "queryState", requestID: id, verifyFormats: true });
    return h.sent.at(-1)!.state!;
  };
  const execute = (requestID: string, { sourceDraftBinding, selectionAnchor, selectionHead }: NonNullable<SentMessage["state"]>) => {
    h.receive({ type: "executeCommand", requestID, documentID, revision: 0, command: "formatTaskList",
      sourceDraftBinding, selectionAnchor, selectionHead });
    return h.sent.find(message => message.requestID === requestID);
  };
  select();
  const initial = verify("initial-format-proof");
  expect(initial).toMatchObject({ taskListActive: true, availableCommands: expect.arrayContaining(["formatTaskList"]) });
  for (const blockMathEditingAllowed of [false, true]) {
    h.receive({ type: "setBlockMathEditingAllowed", requestID: `format-writable-${blockMathEditingAllowed}`,
      documentID, loadRequestID: "format-first-load", blockMathEditingAllowed });
    if (!blockMathEditingAllowed) {
      expect(verify("permission-refusal").availableCommands).not.toContain("formatTaskList");
      expect(execute("readonly-format", initial)).toMatchObject({ code: "command_rejected" });
    }
  }
  const restored = verify("restored-permission");
  expect(execute("stale-permission", initial)).toMatchObject({ code: "command_rejected" });
  h.receive({ type: "setBlockMathEditingAllowed", requestID: "format-window-lost-key",
    documentID, loadRequestID: "format-first-load", blockMathEditingAllowed: true });
  expect(execute("after-key-loss", restored)).toMatchObject({ code: "command_rejected" });
  const afterKeyLoss = verify("after-key-loss-proof");
  area.setSelectionRange(6, 8, "forward");
  expect(execute("stale-direction", afterKeyLoss)).toMatchObject({ code: "command_rejected" });
  select();
  const beforePreview = verify("before-preview");
  document.querySelector<HTMLElement>(".source-split-preview")!.focus();
  const preview = verify("preview-focus");
  expect(preview.availableCommands).not.toContain("formatTaskList");
  expect(preview.taskListActive).toBeUndefined();
  expect(execute("stale-preview", beforePreview)).toMatchObject({ code: "command_rejected" });
  area.focus();
  const beforeComposition = verify("before-source-composition");
  area.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true }));
  expect(verify("active-source-composition").availableCommands).not.toContain("formatTaskList");
  expect(execute("stale-composition", beforeComposition)).toMatchObject({ code: "command_rejected" });
  area.dispatchEvent(new h.dom.window.CompositionEvent("compositionend", { bubbles: true }));
  expect(verify("settling-source-composition").availableCommands).not.toContain("formatTaskList");
  await settle();
  const beforeReload = verify("before-new-load");
  area = load("format-second-load");
  select();
  const secondLoad = verify("after-new-load");
  expect(execute("stale-format-load", beforeReload)).toMatchObject({ code: "command_rejected" });
  expect(execute("fresh-format-load", secondLoad)).toMatchObject({ type: "stateChanged", state: { revision: 0, dirty: false } });
  expect(area.value).toBe("* 正文\n\n保留  \n");
  h.sourceCancel().click();
  h.receive({ type: "createSnapshot", requestID: "source-format-cancelled", documentID, revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", revision: 0, text: raw });
});

it("表格链接仅在 Command 左键单击时发送一次打开请求", async () => {
  const h = await bootMain();
  const href = "https://example.test/table";
  h.receive({ type: "loadDocument", requestID: "link-load", documentID: "link-doc", revision: 0,
    text: `| 标题 |\n| --- |\n| [详情](${href}) |\n` });
  const link = h.editorHost().querySelector("td a[href]")!;
  Object.defineProperty(h.dom.window.document, "elementFromPoint", { configurable: true, value: () => link });
  const press = (type: string, options: MouseEventInit) => link.dispatchEvent(
    new h.dom.window.MouseEvent(type, { bubbles: true, cancelable: true, button: 0, ...options }),
  );
  press("click", {});
  press("click", { metaKey: true, shiftKey: true });
  expect(h.openedLinks).toEqual([]);
  expect(press("mousedown", { metaKey: true })).toBe(false);
  expect(press("click", { metaKey: true })).toBe(false);
  expect(h.openedLinks).toEqual([{ documentID: "link-doc", loadRequestID: "link-load", href }]);
  expect(h.lastRevision()).toBe(0);
});

it.each([
  ["p a", "[正文](https://example.test/text)", "https://example.test/text"],
  ["a .image-resource", "[![图片](./image.png)](https://example.test/image)", "https://example.test/image"],
  ["a", "<https://example.test/auto>", "https://example.test/auto"],
  ["a", "[引用][ref]\n\n[ref]: https://example.test/ref", "https://example.test/ref"],
])("可视模式命中 %s 且组合输入期间不打开", async (selector, text, href) => {
  const h = await bootMain();
  h.receive({ type: "loadDocument", requestID: "links", documentID: "visual", revision: 0, text });
  const editor = h.editorHost().querySelector("#editor")!;
  const target = editor.querySelector(selector)!;
  const click = () => target.dispatchEvent(new h.dom.window.MouseEvent("click", {
    bubbles: true, cancelable: true, metaKey: true,
  }));
  editor.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true }));
  expect(click()).toBe(false);
  expect(h.openedLinks).toEqual([]);
  h.receive({ type: "loadDocument", requestID: "links-next", documentID: "visual-next", revision: 0, text });
  const next = h.editorHost().querySelector(selector)!;
  expect(next.dispatchEvent(new h.dom.window.MouseEvent("click", {
    bubbles: true, cancelable: true, metaKey: true,
  }))).toBe(false);
  expect(h.openedLinks).toEqual([{ documentID: "visual-next", loadRequestID: "links-next", href }]);
});

it("分栏预览保留链接目标，普通点击不导航", async () => {
  const h = await bootMain();
  const href = "./笔记.md#安装";
  h.receive({ type: "loadDocument", requestID: "split-load", documentID: "links", revision: 0,
    text: `[文档](<${href}>)` });
  h.dom.window.document.querySelector<HTMLButtonElement>(".editor-mode-split")!.click();
  const link = h.editorHost().querySelector(".source-split-preview a")!;
  expect(link.getAttribute("href")).toBeNull();
  const click = (metaKey: boolean) => link.dispatchEvent(
    new h.dom.window.MouseEvent("click", { bubbles: true, cancelable: true, metaKey }),
  );
  expect(click(false)).toBe(true);
  expect(h.openedLinks).toEqual([]);
  expect(link.dispatchEvent(new h.dom.window.MouseEvent("contextmenu", {
    bubbles: true, cancelable: true, button: 2,
  }))).toBe(true);
  expect(h.contextMenus.at(-1)).toMatchObject({ previewLink: true, viewMode: "split", availableCommands: [],
    clickedLinkHref: "./%E7%AC%94%E8%AE%B0.md#%E5%AE%89%E8%A3%85" });
  expect(click(true)).toBe(false);
  expect(h.openedLinks).toEqual([{ documentID: "links", loadRequestID: "split-load",
    href: "./%E7%AC%94%E8%AE%B0.md#%E5%AE%89%E8%A3%85" }]);
});

it.each([
  ["[正文](https://example.test/inline)", "正文", "inline"],
  ["<https://example.test/auto>", "https://", "auto"],
  ["[引用][ref]\r\n\r\n[ref]: https://example.test/ref", "引用", "ref"],
])("源码按坐标在 %s 内打开并识别右键链接", async (markdown, label, destination) => {
  const h = await bootMain();
  const href = `https://example.test/${destination}`;
  const text = `引言\r\n\r\n${markdown}`;
  h.receive({ type: "loadDocument", requestID: "source-load", documentID: "links", revision: 0, text });
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  const document = h.dom.window.document;
  Object.defineProperties(area, { clientWidth: { value: 300 }, clientHeight: { value: 100 } });
  Object.defineProperty(document, "caretRangeFromPoint", { value: () => {
    const mirror = document.body.lastElementChild!;
    const range = document.createRange();
    range.setStart(mirror.firstChild!, area.value.indexOf(label) + 1);
    return range;
  } });
  area.setSelectionRange(0, 2, "backward");
  const mouse = { bubbles: true, cancelable: true, clientX: 10, clientY: 10 };
  expect(area.dispatchEvent(new h.dom.window.MouseEvent("click", { ...mouse, metaKey: true }))).toBe(false);
  expect(h.openedLinks).toEqual([{ documentID: "links", loadRequestID: "source-load", href }]);
  expect([area.selectionStart, area.selectionEnd, area.selectionDirection]).toEqual([0, 2, "backward"]);
  area.dispatchEvent(new h.dom.window.MouseEvent("contextmenu", { ...mouse, button: 2 }));
  expect(h.contextMenus.at(-1)).toMatchObject({ linkHref: href });
});

it("裸 CR 只读视图保留原文，Command 单击仍按命中位置打开链接", async () => {
  const h = await bootMain();
  const documentID = "read-only-link";
  const href = "https://example.test/read-only";
  const raw = `引言\r\r[正文](${href})\r`;
  h.receive({ type: "loadDocument", requestID: "read-only-load", documentID, revision: 0, text: raw });
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  expect(area.readOnly).toBe(true);
  const document = h.dom.window.document;
  Object.defineProperties(area, { clientWidth: { value: 300 }, clientHeight: { value: 100 } });
  Object.defineProperty(document, "caretRangeFromPoint", { value: () => {
    const range = document.createRange();
    range.setStart(document.body.lastElementChild!.firstChild!, area.value.indexOf("正文") + 1);
    return range;
  } });
  const click = (metaKey: boolean) => area.dispatchEvent(new h.dom.window.MouseEvent("click", {
    bubbles: true, cancelable: true, clientX: 10, clientY: 10, metaKey,
  }));
  expect(click(false)).toBe(true);
  expect(h.openedLinks).toEqual([]);
  expect(click(true)).toBe(false);
  expect(h.openedLinks).toEqual([{ documentID, loadRequestID: "read-only-load", href }]);
  h.receive({ type: "createSnapshot", requestID: "read-only-snapshot", documentID, revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw, revision: 0 });
});

it("中文、重复标题和脚注锚点只做页内定位，保持原文和编辑状态", async () => {
  const h = await bootMain();
  const documentID = "anchors";
  const text = "[中文](#中文标题) [重复](#标题-1) [脚注](#fn-note) [引用](#fnref-note) [缺失](#missing)\n\n" +
    "# 中文标题\n\n# 标题\n\n# 标题\n\n引用[^note]\n\n[^note]: 说明\n";
  h.receive({ type: "loadDocument", requestID: "anchors-load", documentID, revision: 0, text });
  const click = (link: Element) => link.dispatchEvent(new h.dom.window.MouseEvent("click", {
    bubbles: true, cancelable: true, metaKey: true,
  }));
  const links = h.editorHost().querySelectorAll("a[href]");
  expect(click(links[0])).toBe(false);
  expect(h.dom.window.getSelection()?.anchorNode?.parentElement?.closest("h1")?.textContent).toBe("中文标题");
  expect(click(links[1])).toBe(false);
  const headings = h.editorHost().querySelectorAll("h1");
  expect(headings[2].contains(h.dom.window.getSelection()?.anchorNode ?? null)).toBe(true);
  const definition = h.editorHost().querySelector<HTMLElement>(".footnote-definition")!;
  const reference = h.editorHost().querySelector<HTMLElement>(".footnote-reference")!;
  definition.scrollIntoView = vi.fn();
  reference.scrollIntoView = vi.fn();
  expect(click(links[2])).toBe(false);
  expect(definition.scrollIntoView).toHaveBeenCalledOnce();
  expect(click(links[3])).toBe(false);
  expect(reference.scrollIntoView).toHaveBeenCalledOnce();
  expect(click(links[4])).toBe(false);
  expect(h.openedLinks).toEqual([]);
  h.receive({ type: "queryState", requestID: "anchor-state" });
  expect(h.sent.at(-1)?.state).toMatchObject({ revision: 0, dirty: false, canUndo: false, canRedo: false });
  h.receive({ type: "createSnapshot", requestID: "anchor-snapshot", documentID, revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", revision: 0, text });
});

it("分栏预览锚点以当前源码草稿为准并保留草稿撤销", async () => {
  const h = await bootMain();
  const documentID = "draft-anchors";
  const text = "[跳转](#新标题)\n";
  h.receive({ type: "loadDocument", requestID: "draft-anchors-load", documentID, revision: 0, text });
  h.dom.window.document.querySelector<HTMLButtonElement>(".editor-mode-split")!.click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  const draft = text + "\n# 新标题\n";
  area.value = draft;
  area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true, inputType: "insertText" }));
  const preview = h.editorHost().querySelector(".source-split-preview")!;
  await vi.waitFor(() => expect(preview.querySelector("h1")).not.toBeNull());
  const heading = preview.querySelector("h1")!;
  heading.scrollIntoView = vi.fn();
  preview.querySelector("a")!.dispatchEvent(new h.dom.window.MouseEvent("click", {
    bubbles: true, cancelable: true, metaKey: true,
  }));
  expect(heading.scrollIntoView).toHaveBeenCalledOnce();
  expect(area.value).toBe(draft);
  expect(h.openedLinks).toEqual([]);
  expect(h.lastRevision()).toBe(0);
  h.receive({ type: "executeCommand", requestID: "draft-anchors-undo", command: "undo", documentID, revision: 0 });
  expect(area.value).toBe(text);
});

it("原生锚点定位核对加载身份，源码模式使用最新草稿偏移", async () => {
  const h = await bootMain();
  const documentID = "source-anchors";
  const text = "# 原标题\n";
  h.receive({ type: "loadDocument", requestID: "source-anchor-load", documentID, revision: 0, text });
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  const draft = text + "\n# 新标题！\n";
  area.value = draft;
  area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true, inputType: "insertText" }));
  area.setSelectionRange(0, 0);
  h.dom.window.darter.navigateLinkFragment(documentID, "stale-load", "#新标题", false);
  expect(area.selectionStart).toBe(0);
  h.dom.window.darter.navigateLinkFragment(documentID, "source-anchor-load", "#新标题", false);
  expect(area.selectionStart).toBe(draft.indexOf("# 新标题"));
  expect(h.openedLinks).toEqual([]);
  expect(area.value).toBe(draft);
  expect(h.lastRevision()).toBe(0);
});

it("分栏右键立即发布已验证的有向源码选区，右侧预览清除快照", async () => {
  const h = await bootMain();
  h.receive({ type: "loadDocument", requestID: "context-load", documentID: "context", revision: 0,
    text: "## **正文**\r\n" });
  h.dom.window.document.querySelector<HTMLButtonElement>(".editor-mode-split")!.click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.setSelectionRange(5, 7, "backward");
  const menuEvent = () => new h.dom.window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, button: 2 });
  const selectStart = () => new h.dom.window.Event("selectstart", { bubbles: true, cancelable: true });
  area.dispatchEvent(new h.dom.window.MouseEvent("mousedown", { bubbles: true, button: 2 }));
  expect(area.dispatchEvent(selectStart())).toBe(false);
  expect(area.dispatchEvent(menuEvent())).toBe(true);
  expect(area.dispatchEvent(selectStart())).toBe(true);
  expect(h.contextMenus.at(-1)).toMatchObject({ documentID: "context", revision: 0, loadRequestID: "context-load",
    viewMode: "split", selectionAnchor: 7, selectionHead: 5, headingLevel: 2, activeInlineMarks: ["bold"],
    sourceDraftBinding: { viewMode: "split" }, availableCommands: expect.arrayContaining(["formatBold"]) });

  area.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true }));
  expect(area.dispatchEvent(menuEvent())).toBe(true);
  expect(h.contextMenus.at(-1)).toMatchObject({ composing: true, selectionAnchor: 7, selectionHead: 5, availableCommands: [] });
  expect(area.selectionDirection).toBe("backward");
  const preview = h.dom.window.document.querySelector(".source-split-preview")!;
  expect(preview.dispatchEvent(menuEvent())).toBe(false);
  expect(h.contextMenus.at(-1)).toBeNull();
});

it("可视表格右键同步证明命令，落在单元格起点或保留该格内的有向选区", async () => {
  const h = await bootMain();
  const raw = "正文\r\n\r\n|A||\r\n|---|---|\r\n|甲|乙丙|\r\n|丁||\r\n";
  const documentID = "table-context-selection";
  h.receive({ type: "loadDocument", requestID: "table-context-load", documentID, revision: 0, text: raw });
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  const paragraph = editor.querySelector("p")!.firstChild!;
  const cells = editor.querySelectorAll("td");
  const first = cells[0].firstChild!;
  const second = cells[1].firstChild!;
  const selection = h.dom.window.getSelection()!;
  const menu = (target: Element) => {
    Object.defineProperty(h.dom.window.document, "elementFromPoint", { configurable: true, value: () => target });
    target.dispatchEvent(new h.dom.window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, button: 2 }));
    return h.contextMenus.at(-1);
  };
  const select = (anchor: Node, anchorOffset: number, head = anchor, headOffset = anchorOffset) => {
    selection.setBaseAndExtent(anchor, anchorOffset, head, headOffset);
    h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  };
  editor.focus();
  select(paragraph, 1);
  const collapse = { inTable: true, revision: 0, selectionAnchor: raw.indexOf("乙"), selectionHead: raw.indexOf("乙") };
  const body = menu(cells[1]);
  const applicable = Object.keys(TABLE_MENU_COMMANDS).filter(command => command !== "tableAlignNone");
  expect(body).toMatchObject({ ...collapse, tableCommandBinding: expect.any(String),
    availableCommands: expect.arrayContaining(applicable) });
  expect(body).not.toMatchObject({ availableCommands: expect.arrayContaining(["tableAlignNone"]) });
  expect(selection.anchorNode).toBe(second);
  expect(selection.anchorOffset).toBe(0);

  select(first, 0, second, 2);
  expect(menu(cells[1])).toMatchObject(collapse);
  expect(selection.isCollapsed).toBe(true);
  select(second, 2, second, 1);
  expect(menu(cells[1])).toMatchObject({ inTable: true,
    selectionAnchor: raw.indexOf("乙") + 2, selectionHead: raw.indexOf("乙") + 1 });
  expect(selection.anchorOffset).toBe(2);
  expect(selection.focusOffset).toBe(1);

  const header = editor.querySelector("th:last-child")!;
  const headerMenu = menu(header);
  expect(headerMenu).toMatchObject({ inTable: true, tableCommandBinding: expect.any(String),
    availableCommands: expect.arrayContaining(["tableAddRowAfter", "tableFormat"]) });
  expect(headerMenu).not.toMatchObject({ availableCommands: expect.arrayContaining(["tableDeleteRow"]) });
  expect(header.contains(selection.anchorNode)).toBe(true);
  const empty = menu(cells[3]);
  expect(empty).toMatchObject({ inTable: true, tableCommandBinding: expect.any(String),
    availableCommands: expect.arrayContaining(["tableDeleteRow", "tableAlignAllRight"]) });
  expect(cells[3].contains(selection.anchorNode)).toBe(true);
  expect(selection.isCollapsed).toBe(true);
  expect(menu(editor.querySelector("p")!)).toMatchObject({ inTable: false });

  select(paragraph, 2, paragraph, 0);
  editor.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true }));
  const composing = menu(cells[1]);
  expect(composing).toMatchObject({ inTable: true, composing: true, availableCommands: [] });
  expect(composing).not.toHaveProperty("tableCommandBinding");
  expect(selection.anchorNode).toBe(paragraph);
  expect(selection.anchorOffset).toBe(2);
  expect(selection.focusOffset).toBe(0);
  editor.dispatchEvent(new h.dom.window.CompositionEvent("compositionend", { bubbles: true }));
  await settle();
  h.receive({ type: "queryState", requestID: "table-context-history", verifyTables: true });
  expect(h.sent.at(-1)).toMatchObject({ state: { revision: 0, dirty: false, canUndo: false } });
});

it("从源码右键上下文编辑已有行内链接，原地保留标签、标题与相邻字节", async () => {
  const h = await bootMain();
  const documentID = "source-context-link";
  const raw = '前 [**标签**](<./old> \'原标题\') 后  \r\n';
  h.receive({ type: "loadDocument", requestID: "source-context-link-load", documentID, revision: 0, text: raw });
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  const destination = area.value.indexOf("old");
  area.setSelectionRange(destination, destination);
  area.dispatchEvent(new h.dom.window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, button: 2 }));
  const context = h.contextMenus.at(-1) as Record<string, unknown>;
  expect(context).toMatchObject({ linkHref: "./old", availableCommands: expect.arrayContaining(["insertLink", "removeLink"]) });
  h.receive({ ...context, type: "executeCommand", requestID: "source-context-link-edit", command: "insertLink" });
  const editor = h.linkEditor()!;
  const href = editor.querySelector<HTMLInputElement>(".link-editor-href")!;
  expect(href.value).toBe("./old");
  href.value = "./new";
  editor.querySelector<HTMLButtonElement>(".link-editor-save")!.click();
  h.sourceApply().click();
  h.receive({ type: "createSnapshot", requestID: "source-context-link-snapshot", documentID, revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", revision: 1,
    text: '前 [**标签**](<./new> \'原标题\') 后  \r\n' });
});

it.each(["", "前尾\r\n\r\n保留  \n"])("源码光标使用确认 URL 作为链接文字，保留相邻字节 %j", async raw => {
  const h = await bootMain();
  const documentID = "source-link";
  h.receive({ type: "loadDocument", requestID: "load-link-draft", documentID, revision: 0, text: raw });
  h.dom.window.document.querySelector<HTMLButtonElement>(".editor-mode-split")!.click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  const offset = raw ? 1 : 0;
  area.setSelectionRange(offset, offset);
  h.receive({ type: "queryState", requestID: "query-link-draft", verifySourceLink: true });
  const { selectionAnchor, selectionHead, sourceDraftBinding, availableCommands } = h.sent.at(-1)!.state!;
  expect(availableCommands).toContain("insertLink");
  h.receive({ type: "executeCommand", requestID: "open-link-draft", command: "insertLink", documentID,
    revision: 0, selectionAnchor, selectionHead, sourceDraftBinding });
  const form = h.linkEditor()!;
  const href = String.raw`./路径(a)\项?x=&amp;`;
  form.querySelector<HTMLInputElement>(".link-editor-href")!.value = href;
  form.querySelector<HTMLButtonElement>(".link-editor-save")!.click();
  const link = h.dom.window.document.querySelector<HTMLAnchorElement>(".source-split-preview a");
  expect(link?.textContent).toBe(href);
  expect(h.lastRevision()).toBe(0);
  h.sourceApply().click();
  h.receive({ type: "createSnapshot", requestID: "accepted-link-draft", documentID, revision: 1 });
  const expectedLink = String.raw`[\.\/路径\(a\)\\项\?x\=\&amp\;](./路径\(a\)\\项?x=\&amp;)`;
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", revision: 1,
    text: raw.slice(0, offset) + expectedLink + raw.slice(offset) });
  h.visualMode().click();
  expect(h.editorHost().querySelector("a")?.getAttribute("href"))
    .toBe("./%E8%B7%AF%E5%BE%84(a)%5C%E9%A1%B9?x=&amp;");
});

it.each([
  ["https://例子.test/路径(a)", "https://xn--fsqu00a.test/%E8%B7%AF%E5%BE%84(a)"],
  ["//example.test:443/路径(a)", "//example.test:443/%E8%B7%AF%E5%BE%84(a)"],
  ["http://localhost:8080/a", "http://localhost:8080/a"],
  ["mailto:author@example.test", "mailto:author@example.test"],
  ["xmpp:author@example.test", "xmpp:author@example.test"],
  ["ftp://example.test/file", "ftp://example.test/file"],
  ["ftp://[::1]:2121/file", "ftp://[::1]:2121/file"],
  ["https://[::1]:8443/path", "https://[::1]:8443/path"],
  ["//[2001:db8::1]:9443/share", "//[2001:db8::1]:9443/share"],
  ["ftp://127.0.0.1:2121/file", "ftp://127.0.0.1:2121/file"],
  ["https://[::1]/[p]?q=%5Ba%5D#[f]", "https://[::1]/%5Bp%5D?q=%5Ba%5D#%5Bf%5D"],
  ["https://example.test/%5B::1%5D?[q]#%5Bx%5D", "https://example.test/%5B::1%5D?%5Bq%5D#%5Bx%5D"],
  ["ftp://例子.test/路径(a)", "ftp://%E4%BE%8B%E5%AD%90.test/%E8%B7%AF%E5%BE%84(a)"],
  ["wss://example.test:8443/channel", "wss://example.test:8443/channel"],
  ["obsidian://open?vault=notes", "obsidian://open?vault=notes"],
  ["gopher://example.test:70/file", "gopher://example.test:70/file"],
])("源码链接保留可解析的地址 %s", async (href, expected) => {
  const h = await bootMain();
  const documentID = "supported-source-link";
  h.receive({ type: "loadDocument", requestID: "supported-load", documentID, revision: 0, text: "正文" });
  h.sourceMode().click();
  h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!.setSelectionRange(0, 2);
  h.receive({ type: "queryState", requestID: "supported-query", verifySourceLink: true });
  const { selectionAnchor, selectionHead, sourceDraftBinding } = h.sent.at(-1)!.state!;
  h.receive({ type: "executeCommand", requestID: "supported-insert", command: "insertLink", documentID, revision: 0,
    selectionAnchor, selectionHead, sourceDraftBinding });
  const form = h.linkEditor()!;
  form.querySelector<HTMLInputElement>(".link-editor-href")!.value = href;
  form.querySelector<HTMLButtonElement>(".link-editor-save")!.click();
  h.sourceApply().click();
  h.visualMode().click();
  const projected = h.editorHost().querySelector("a")!.getAttribute("href")!;
  expect(projected).toBe(expected);
  expect(new URL(projected, "https://base.test/").href).toBe(new URL(expected, "https://base.test/").href);
});

it.each([
  "//example.com:invalid", "//[broken", "///missing-host", "https://",
  "ftp://", "ftp://example.com:invalid", "ftp://example.test:70000/file", "ftp://[broken",
  "ftp://[::1]:invalid/file", "https://[::1]:70000/path", "//[::bad::1]/", "https://%5B::1%5D/",
  "ws://", "wss://example.test:invalid", "gopher://example.test:invalid",
])(
  "源码链接拒绝无效的服务器地址 %s", async href => {
    const h = await bootMain();
    const documentID = "invalid-source-link";
    const raw = "甲段正文\r\n";
    h.receive({ type: "loadDocument", requestID: "invalid-link-load", documentID, revision: 0, text: raw });
    h.sourceMode().click();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
    area.setSelectionRange(0, 2, "backward");
    h.receive({ type: "queryState", requestID: "invalid-link-target", verifySourceLink: true });
    const { selectionAnchor, selectionHead, sourceDraftBinding } = h.sent.at(-1)!.state!;
    h.receive({ type: "executeCommand", requestID: "invalid-link-open", command: "insertLink", documentID, revision: 0,
      selectionAnchor, selectionHead, sourceDraftBinding });
    const form = h.linkEditor()!;
    form.querySelector<HTMLInputElement>(".link-editor-href")!.value = href;
    form.querySelector<HTMLButtonElement>(".link-editor-save")!.click();
    expect(area.value).toBe("甲段正文\n");
    expect([area.selectionStart, area.selectionEnd, area.selectionDirection]).toEqual([0, 2, "backward"]);
    expect(h.linkEditor()?.querySelector(".link-editor-status")?.textContent).toBeTruthy();
    form.querySelector<HTMLButtonElement>(".link-editor-cancel")!.click();
    h.receive({ type: "queryState", requestID: "invalid-link-state" });
    expect(h.sent.at(-1)?.state).toMatchObject({ canUndo: false, canRedo: false, revision: 0, dirty: false,
      selectionAnchor: 2, selectionHead: 0 });
    h.receive({ type: "createSnapshot", requestID: "invalid-link-snapshot", documentID, revision: 0 });
    expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw });
  },
);

it("源码链接只在显式查询时证明落点，普通选区事件无需读取原文偏移", async () => {
  const h = await bootMain();
  const linkDraft = await import("./source-draft-link");
  const inlineDraft = await import("./source-draft-inline");
  const navigation = await import("./source-navigation");
  const build = vi.spyOn(inlineDraft, "sourceDraftInlineContext");
  const plan = vi.spyOn(linkDraft, "sourceDraftLinkPlan");
  const read = vi.spyOn(navigation, "readRawSelection");
  try {
    h.receive({ type: "loadDocument", requestID: "source-link-perf-load", documentID: "source-link-perf",
      revision: 0, text: "甲段正文\r\n\r\n保留" });
    h.sourceMode().click();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
    await Promise.resolve();
    build.mockClear(); plan.mockClear(); read.mockClear();
    area.setSelectionRange(0, 2, "backward");
    for (const event of ["selectionchange", "select"]) {
      area.dispatchEvent(new h.dom.window.Event(event, { bubbles: true }));
    }
    await Promise.resolve();
    expect.soft(read).not.toHaveBeenCalled();
    h.receive({ type: "queryState", requestID: "ordinary-source-link-query", observeCommands: true });
    expect.soft(build).not.toHaveBeenCalled();
    expect.soft(plan).not.toHaveBeenCalled();
    expect.soft(read).toHaveBeenCalledTimes(1);
    expect.soft(h.sent.at(-1)?.state).toMatchObject({ selectionAnchor: 2, selectionHead: 0 });
    expect.soft(h.sent.at(-1)?.state?.availableCommands).not.toContain("insertLink");

    h.receive({ type: "queryState", requestID: "verify-source-link-query", verifySourceLink: true });
    const verified = h.sent.at(-1)!.state!;
    expect(verified.availableCommands).toContain("insertLink");
    expect(build).toHaveBeenCalledTimes(1);
    expect(plan).toHaveBeenCalledTimes(1);
    read.mockClear();
    h.receive({ type: "queryState", requestID: "warm-source-link-query" });
    expect(h.sent.at(-1)?.state?.sourceDraftBinding).toEqual(verified.sourceDraftBinding);
    expect(read).not.toHaveBeenCalled();
    area.setSelectionRange(0, 2, "forward");
    area.dispatchEvent(new h.dom.window.Event("selectionchange", { bubbles: true }));
    await Promise.resolve();
    read.mockClear();
    h.receive({ type: "queryState", requestID: "changed-source-link-query" });
    expect.soft(h.sent.at(-1)?.state?.availableCommands).not.toContain("insertLink");
    expect.soft(plan).toHaveBeenCalledTimes(1);
    expect.soft(read).toHaveBeenCalledTimes(1);
    expect.soft(h.sent.at(-1)?.state).toMatchObject({ selectionAnchor: 0, selectionHead: 2 });
    h.receive({ type: "executeCommand", requestID: "old-source-link-query", command: "insertLink",
      documentID: verified.documentID, revision: verified.revision, selectionAnchor: verified.selectionAnchor,
      selectionHead: verified.selectionHead, sourceDraftBinding: verified.sourceDraftBinding });
    expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
    read.mockClear();
    const tail = area.value.indexOf("保留");
    area.setSelectionRange(tail, tail + 2, "forward");
    area.dispatchEvent(new h.dom.window.Event("selectionchange", { bubbles: true }));
    await Promise.resolve();
    expect(read).not.toHaveBeenCalled();
    h.receive({ type: "queryState", requestID: "crlf-source-link-query" });
    expect(h.sent.at(-1)?.state).toMatchObject({ selectionAnchor: 8, selectionHead: 10 });
    expect(read).toHaveBeenCalledTimes(1);
    expect(plan).toHaveBeenCalledTimes(1);
    area.value = "未结算";
    h.receive({ type: "queryState", requestID: "unmapped-source-link-query" });
    expect(h.sent.at(-1)?.state).not.toHaveProperty("selectionAnchor");
    expect(h.sent.at(-1)?.state).not.toHaveProperty("selectionHead");
  } finally {
    build.mockRestore(); plan.mockRestore(); read.mockRestore();
  }
});

it.each([
  ["前[旧](./old)后", 1, 1],
  ["前[旧](./old)后", 3, 4],
  ["前\\[后", 2, 3],
  ["前 `代码` 后", 3, 5],
  ["前\n\n后", 0, 4],
  ["```\n代码\n```", 5, 5],
])("源码链接拒绝不安全的有向选区 %j %d %d", async (raw, from, to) => {
  const h = await bootMain();
  const documentID = "unsafe-link";
  h.receive({ type: "loadDocument", requestID: "load-unsafe-link", documentID, revision: 0, text: raw });
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.setSelectionRange(from, to, "backward");
  h.receive({ type: "queryState", requestID: "query-unsafe-link", verifySourceLink: true });
  const { sourceDraftBinding, availableCommands } = h.sent.at(-1)!.state!;
  expect(availableCommands).not.toContain("insertLink");
  h.receive({ type: "executeCommand", requestID: "open-unsafe-link", command: "insertLink",
    documentID, revision: 0, selectionAnchor: to, selectionHead: from, sourceDraftBinding });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  expect(h.linkEditor()).toBeNull();
  expect(area.value).toBe(raw);
});

it.each([
  ["```", "```", 2, 0],
  ["```swift", "```", 1, 1],
  ["````swift", "````", 2, 0],
  ["~~~~~", "~~~~~", 2, 0],
])("已有围栏 %s 在菜单和快捷键下保持选区、历史与保存资格", async (opening, closing, anchor, head) => {
  const h = await bootMain();
  const text = `${opening}\r\n中文\r\n${closing}\r\n\r\n__保留__  \n`;
  h.receive({ type: "loadDocument", requestID: "code-load", documentID: "code", revision: 0, text });
  const view = h.editorHost().querySelector<HTMLElement>("#editor")!;
  view.focus();
  const code = view.querySelector("pre code")!.firstChild!;
  h.dom.window.getSelection()!.setBaseAndExtent(code, anchor, code, head);
  h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  h.receive({ type: "queryState", requestID: "code-target" });
  const state = h.sent.at(-1)!.state!;
  const endpoints = { selectionAnchor: opening.length + 2 + anchor, selectionHead: opening.length + 2 + head };
  expect(state).toMatchObject(endpoints);
  for (const command of ["insertLink", "insertCodeBlock"]) {
    expect.soft(state).toMatchObject({ availableCommands: expect.not.arrayContaining([command]) });
    const { documentID, revision, selectionAnchor, selectionHead } = state;
    h.receive({ type: "executeCommand", requestID: command, command,
      documentID, revision, selectionAnchor, selectionHead });
    expect.soft(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  }
  expect(h.linkEditor()).toBeNull();
  view.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
    key: "c", altKey: true, metaKey: true, bubbles: true, cancelable: true,
  }));
  h.receive({ type: "queryState", requestID: "code-history" });
  expect(h.sent.at(-1)).toMatchObject({ state: { ...endpoints, revision: 0,
    dirty: false, canUndo: false, canRedo: false, unresolved: false, saveEligible: true } });
  h.receive({ type: "createSnapshot", requestID: "code-unchanged", documentID: "code", revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text });
});

it.each([false, true])("Mermaid 保留跨块选区，并排除只触及起始光标的后块（反向：%s）", async backward => {
  const h = await bootMain();
  const { document } = h.dom.window;
  const prefix = "\uFEFF中文  \r\n\r\n# 已选标题";
  const suffix = "\r\n\r\n# 未选标题\r\n\r\n~~~~swift custom \r\nlet value = 1  \r\n~~~~\r\n";
  const raw = prefix + suffix;
  const doc = { documentID: "mermaid-boundary" };
  h.receive({ type: "loadDocument", requestID: "load", ...doc, revision: 0, text: raw });
  const editor = document.querySelector<HTMLElement>("#editor")!;
  editor.focus();
  const start = editor.querySelector("p")!.firstChild!;
  const end = editor.querySelectorAll("h1")[1].firstChild!;
  const selection = h.dom.window.getSelection()!;
  if (backward) selection.setBaseAndExtent(end, 0, start, 1);
  else selection.setBaseAndExtent(start, 1, end, 0);
  document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  h.receive({ type: "queryState", requestID: "target", verifyMermaid: true });
  const target = h.sent.at(-1)!.state!;
  const endpoints = [raw.indexOf("中文") + 1, raw.indexOf("未选标题")];
  const [selectionAnchor, selectionHead] = backward ? endpoints.reverse() : endpoints;
  expect(target).toMatchObject({ selectionAnchor, selectionHead,
    availableCommands: expect.arrayContaining(["insertMermaid"]) });
  h.receive({ type: "executeCommand", requestID: "insert", ...doc, revision: 0, command: "insertMermaid",
    selectionAnchor, selectionHead });
  const diagram = editor.querySelector(".is-mermaid")!;
  expect(diagram.previousElementSibling?.textContent).toBe("已选标题");
  expect(diagram.nextElementSibling?.textContent).toBe("未选标题");
  expect(selection.isCollapsed && diagram.querySelector("pre code")!.contains(selection.anchorNode)).toBe(true);
  h.receive({ type: "createSnapshot", requestID: "snapshot", ...doc, revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady",
    text: prefix + "\r\n\r\n```mermaid\r\nflowchart TD\r\nA --> B\r\n```" + suffix });
  h.receive({ type: "executeCommand", requestID: "undo", ...doc, revision: 1, command: "undo" });
  expect(h.sent.at(-1)?.state).toMatchObject({ canUndo: false, selectionAnchor, selectionHead });
  h.receive({ type: "createSnapshot", requestID: "restored", ...doc, revision: 2 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw });
});

it.each([
  ["普通闭合围栏", "~~~~swift custom \r\n中文  \r\n~~~~\r\n", "pre code"],
  ["文末未闭合围栏", "```js\n中文", "pre code"],
  ["嵌套围栏", "> ```js\n> 中文\n> ```", "pre code"],
  ["受保护块", "$$\r\nx^2\r\n$$\r\n", ".protected-block"],
])("Mermaid 拒绝在%s中启动", async (_, raw, selector) => {
  const h = await bootMain();
  const { document } = h.dom.window;
  const doc = { documentID: "mermaid-unsafe", revision: 0 };
  h.receive({ type: "loadDocument", requestID: "load", ...doc, text: raw });
  const editor = document.querySelector<HTMLElement>("#editor")!;
  editor.focus();
  const node = editor.querySelector(selector)!;
  const selection = h.dom.window.getSelection()!;
  selection.collapse(node.firstChild instanceof h.dom.window.Text ? node.firstChild : node, 0);
  document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  h.receive({ type: "queryState", requestID: "target", verifyMermaid: true });
  const { availableCommands, selectionAnchor, selectionHead } = h.sent.at(-1)!.state!;
  expect(availableCommands).not.toContain("insertMermaid");
  h.receive({ type: "executeCommand", requestID: "reject", ...doc, command: "insertMermaid",
    selectionAnchor, selectionHead });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  h.receive({ type: "createSnapshot", requestID: "unchanged", ...doc });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw, revision: 0 });
});

it("Mermaid 重验文件写权限并复用当前版本的落点证明", async () => {
  const h = await bootMain();
  const { SourceAuthoritySession } = await import("./source-authority");
  const proof = vi.spyOn(SourceAuthoritySession.prototype, "captureMermaidInsertion");
  try {
    const doc = { documentID: "mermaid-permission" };
    const raw = "正文\r\n";
    h.receive({ type: "loadDocument", requestID: "load", ...doc, revision: 0, text: raw });
    const query = (id: string, verifyMermaid = false) => {
      h.receive({ type: "queryState", requestID: id, verifyMermaid });
      return h.sent.at(-1)!.state!;
    };
    expect(query("ordinary").availableCommands).not.toContain("insertMermaid");
    expect(proof).not.toHaveBeenCalled();
    const { availableCommands, selectionAnchor, selectionHead } = query("explicit", true);
    expect(availableCommands).toContain("insertMermaid");
    expect(query("cached").availableCommands).toContain("insertMermaid");
    expect(proof).toHaveBeenCalledTimes(1);
    h.receive({ type: "setBlockMathEditingAllowed", requestID: "permission", ...doc,
      loadRequestID: "load", blockMathEditingAllowed: false });
    expect(query("readonly", true).availableCommands).not.toContain("insertMermaid");
    h.receive({ type: "executeCommand", requestID: "blocked", ...doc, revision: 0, command: "insertMermaid",
      selectionAnchor, selectionHead });
    expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
    h.receive({ type: "createSnapshot", requestID: "unchanged", ...doc, revision: 0 });
    expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw });
    expect(proof).toHaveBeenCalledTimes(1);
  } finally {
    proof.mockRestore();
  }
});

it("代码块转换不会跨过已有围栏改写其属性", async () => {
  const raw = "甲\r\n\r\n~~~~swift\r\n中文\r\n~~~~\r\n\r\n乙\n";
  const h = await bootFormatRegression(raw);
  h.select("p:last-child", 1, 0, "p:first-child");
  const before = h.state();
  expect(before).toMatchObject({ selectionAnchor: raw.length - 1, selectionHead: 0,
    availableCommands: expect.not.arrayContaining(["insertCodeBlock"]) });
  expect(h.execute("insertCodeBlock")).toMatchObject({ type: "editorError", code: "command_rejected" });
  h.format("快捷键", "insertCodeBlock", "c", true);
  expect(h.state()).toEqual(before);
  expect(h.snapshot()).toMatchObject({ type: "snapshotReady", revision: 0, text: raw });
});

it("原生链接动作取消后恢复有向选区，从选区创建并从链接光标编辑", async () => {
  const h = await bootMain();
  const documentID = "native-link";
  const suffix = "\r\n\r\n__保留__  \n";
  const raw = "前😀中文后" + suffix;
  h.receive({ type: "loadDocument", requestID: "link-load", documentID, revision: 0, text: raw });
  const view = h.editorHost().querySelector<HTMLElement>("#editor")!;
  const text = view.querySelector("p")!.firstChild!;
  const selection = h.dom.window.getSelection()!;
  view.focus();
  selection.setBaseAndExtent(text, 5, text, 3);
  h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  function openLink(id: string): HTMLFormElement {
    h.receive({ type: "queryState", requestID: `${id}-query` });
    const state = h.sent.at(-1)!.state!;
    expect(state).toMatchObject({ availableCommands: expect.arrayContaining(["insertLink"]) });
    const { revision, selectionAnchor, selectionHead } = state;
    h.receive({ type: "executeCommand", requestID: id, command: "insertLink",
      documentID, revision, selectionAnchor, selectionHead });
    expect(h.sent.at(-1)).toMatchObject({ type: "stateChanged", requestID: id, state: { revision: state.revision } });
    expect(h.dom.window.document.querySelectorAll(".link-editor")).toHaveLength(1);
    return h.linkEditor()!;
  }
  const snapshot = (revision: number, expected: string) => {
    h.receive({ type: "createSnapshot", requestID: `link-snapshot-${revision}`, documentID, revision });
    expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: expected, revision });
  };
  openLink("link-cancel").querySelector<HTMLButtonElement>(".link-editor-cancel")!.click();
  expect(h.linkEditor()).toBeNull();
  expect(h.dom.window.document.activeElement).toBe(view);
  expect([selection.anchorOffset, selection.focusOffset, selection.toString()]).toEqual([5, 3, "中文"]);
  h.receive({ type: "queryState", requestID: "link-cancel-history" });
  expect(h.sent.at(-1)).toMatchObject({ state: { revision: 0, dirty: false, canUndo: false, canRedo: false } });
  snapshot(0, raw);

  const create = openLink("link-create");
  create.querySelector<HTMLInputElement>(".link-editor-href")!.value = "./old";
  create.dispatchEvent(new h.dom.window.Event("submit", { bubbles: true, cancelable: true }));
  snapshot(1, "前😀[中文](./old)后" + suffix);
  const linkText = view.querySelector("a")!.firstChild!;
  selection.collapse(linkText, 1);
  h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  const edit = openLink("link-edit");
  const href = edit.querySelector<HTMLInputElement>(".link-editor-href")!;
  expect(href.value).toBe("./old");
  href.value = "./new";
  edit.dispatchEvent(new h.dom.window.Event("submit", { bubbles: true, cancelable: true }));
  snapshot(2, "前😀[中文](./new)后" + suffix);
});

it.each(["菜单桥接", "快捷键"])("%s 编辑已有图片链接，取消保留反向选区并可撤销重做", async via => {
  const h = await bootMain();
  const documentID = "image-link";
  const suffix = "\r\n\r\n__保留__  \n";
  const raw = "[![pic](./picture.png)](./old)" + suffix;
  const edited = "[![pic](./picture.png)](./new)" + suffix;
  const endpoints = { selectionAnchor: 22, selectionHead: 1 };
  h.receive({ type: "loadDocument", requestID: "image-link-load", documentID, revision: 0, text: raw });
  const view = h.editorHost().querySelector<HTMLElement>("#editor")!;
  const paragraph = view.querySelector("p")!;
  const selection = h.dom.window.getSelection()!;
  view.focus();
  selection.setBaseAndExtent(paragraph, 1, paragraph, 0);
  h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));

  const open = (id: string) => {
    if (via === "菜单桥接") {
      h.receive({ type: "queryState", requestID: `${id}-state` });
      const state = h.sent.at(-1)!.state!;
      expect(state).toMatchObject({ ...endpoints, revision: 0,
        availableCommands: expect.arrayContaining(["insertLink"]) });
      expect(h.linkEditor()).toBeNull();
      h.receive({ type: "executeCommand", requestID: id, command: "insertLink", documentID,
        revision: state.revision, selectionAnchor: state.selectionAnchor, selectionHead: state.selectionHead });
    } else {
      expect(view.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
        key: "k", metaKey: true, bubbles: true, cancelable: true,
      }))).toBe(false);
    }
    expect(h.dom.window.document.querySelectorAll(".link-editor")).toHaveLength(1);
    const form = h.linkEditor()!;
    expect(form.querySelector<HTMLInputElement>(".link-editor-href")!.value).toBe("./old");
    return form;
  };
  const snapshot = (revision: number, expected: string) => {
    h.receive({ type: "createSnapshot", requestID: `image-link-snapshot-${revision}`, documentID, revision });
    expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: expected, revision });
  };
  open("image-link-cancel").querySelector<HTMLButtonElement>(".link-editor-cancel")!.click();
  expect(h.dom.window.document.activeElement).toBe(view);
  h.receive({ type: "queryState", requestID: "image-link-cancel-history" });
  expect(h.sent.at(-1)).toMatchObject({ state: { ...endpoints, revision: 0,
    dirty: false, canUndo: false, canRedo: false } });
  snapshot(0, raw);

  const form = open("image-link-edit");
  form.querySelector<HTMLInputElement>(".link-editor-href")!.value = "./new";
  form.dispatchEvent(new h.dom.window.Event("submit", { bubbles: true, cancelable: true }));
  snapshot(1, edited);
  h.receive({ type: "executeCommand", requestID: "image-link-undo", documentID, revision: 1, command: "undo" });
  expect(h.sent.at(-1)).toMatchObject({ state: { canUndo: false, canRedo: true } });
  snapshot(2, raw);
  h.receive({ type: "executeCommand", requestID: "image-link-redo", documentID, revision: 2, command: "redo" });
  snapshot(3, edited);
});

it("原生插表只发布一次并可Undo，过期与组合输入动作原子拒绝", async () => {
  const h = await bootMain();
  const authorize = vi.fn(async () => true as const);
  h.dom.window.webkit!.messageHandlers!.darterTableInsertion = { postMessage: authorize };
  const commit = vi.fn(async (requestID: string) => h.dom.window.darter.commitTableInsertion(requestID));
  h.dom.window.webkit!.messageHandlers!.darterTableInsertionCommit = { postMessage: commit };
  const raw = "正文。\n";
  h.receive({ type: "loadDocument", requestID: "load-menu", documentID: "menu", revision: 0, text: raw });
  h.receive({ type: "queryState", requestID: "table-target" });
  const target = h.sent.at(-1)!.state!;
  h.receive({ type: "executeCommand", requestID: "table-menu", documentID: "menu", revision: 0,
    command: "insertTable", selectionAnchor: target.selectionAnchor, selectionHead: target.selectionHead });
  expect(h.editorHost().querySelector("table")).toBeNull();
  expect(h.lastRevision()).toBe(0);
  expect(h.stateMessages()).toHaveLength(3);
  h.editorHost().querySelector('dialog form')!.dispatchEvent(new h.dom.window.Event('submit', { bubbles: true, cancelable: true }));
  expect(authorize).toHaveBeenCalledExactlyOnceWith("table-menu");
  expect(h.editorHost().querySelector("table")).toBeNull();
  await settle();
  expect(commit).toHaveBeenCalledExactlyOnceWith("table-menu");
  expect(h.dom.window.darter.commitTableInsertion("table-menu")).toBe(false);
  expect(h.editorHost().querySelector("table")).not.toBeNull();
  expect(h.lastRevision()).toBe(1);
  expect(h.stateMessages()).toHaveLength(4);
  h.receive({ type: "executeCommand", requestID: "stale-menu", documentID: "menu", revision: 0, command: "sourceMode" });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "stale_revision" });
  h.receive({ type: "executeCommand", requestID: "undo-menu", documentID: "menu", revision: 1, command: "undo" });
  expect(h.editorHost().querySelector("table")).toBeNull();
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  editor.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true }));
  h.receive({ type: "queryState", requestID: "composition-menu" });
  expect(h.sent.at(-1)?.state).toMatchObject({ availableCommands: [] });
  for (const name of ["sourceMode", "insertTable", "readingWidth900", "find", "toggleOutline"]) {
    h.receive({ type: "executeCommand", requestID: `blocked-${name}`, documentID: "menu", revision: 2, command: name, selectionAnchor: 0, selectionHead: 0 });
    expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  }
  expect(h.lastRevision()).toBe(2);
  editor.dispatchEvent(new h.dom.window.CompositionEvent("compositionend", { bubbles: true }));
  await settle();
  h.receive({ type: "createSnapshot", requestID: "snap-menu", documentID: "menu", revision: 2 });
  await settle();
  expect(h.sent.find(message => message.requestID === "snap-menu")).toMatchObject({ text: raw });
});

it("原生插表拒绝旧caret，不迁移到同版本的新选区", async () => {
  const h = await bootMain();
  const authorize = vi.fn(async () => true as const);
  h.dom.window.webkit!.messageHandlers!.darterTableInsertion = { postMessage: authorize };
  h.dom.window.webkit!.messageHandlers!.darterTableInsertionCommit = { postMessage: async () => false };
  h.receive({ type: "loadDocument", requestID: "caret-load", documentID: "caret", revision: 0, text: "正文内容\n" });
  h.receive({ type: "queryState", requestID: "caret-before" });
  const original = h.sent.at(-1)!.state!;
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.setSelectionRange(2, 2);
  h.visualMode().click();
  h.receive({ type: "executeCommand", requestID: "caret-stale", documentID: "caret", revision: 0,
    command: "insertTable", selectionAnchor: original.selectionAnchor, selectionHead: original.selectionHead });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  expect(authorize).not.toHaveBeenCalled();
  expect(h.editorHost().querySelector("table")).toBeNull();
  expect(h.lastRevision()).toBe(0);
});

it.each([false, true])("插表回执不能代替同步提交，观察到权限往返时拒绝最终提交 (%s)", async (revoke) => {
  const h = await bootMain();
  const handlers = h.dom.window.webkit!.messageHandlers!;
  const documentID = "table-commit";
  const loadRequestID = "table-commit-load";
  const requestID = "table-commit-intent";
  handlers.darterTableInsertion = { postMessage: async () => true };
  let sendReceipt!: () => void;
  const receipt = new Promise<true>(resolve => { sendReceipt = () => resolve(true); });
  const requestCommit = vi.fn(() => receipt);
  handlers.darterTableInsertionCommit = { postMessage: requestCommit };
  h.receive({ type: "loadDocument", requestID: loadRequestID, documentID, revision: 0, text: "正文\n" });
  h.receive({ type: "queryState", requestID: "table-commit-selection" });
  const { selectionAnchor, selectionHead } = h.sent.at(-1)!.state!;
  h.receive({ type: "executeCommand", requestID, documentID, revision: 0, command: "insertTable",
    selectionAnchor, selectionHead });
  h.editorHost().querySelector("dialog form")!.dispatchEvent(new h.dom.window.Event("submit", {
    bubbles: true, cancelable: true,
  }));
  await settle();
  expect(requestCommit).toHaveBeenCalledExactlyOnceWith(requestID);
  expect(h.editorHost().querySelector("table")).toBeNull();
  if (revoke) {
    for (const blockMathEditingAllowed of [false, true]) {
      h.receive({ type: "setBlockMathEditingAllowed", requestID: "table-permission-" + blockMathEditingAllowed,
        documentID, loadRequestID, blockMathEditingAllowed });
    }
    expect(h.dom.window.darter.commitTableInsertion(requestID)).toBe("permissionDenied");
  }
  // The result of the IPC request is a receipt even if it is true.
  sendReceipt();
  await settle();
  expect(h.editorHost().querySelector("table")).toBeNull();
  expect(h.lastRevision()).toBe(0);
  expect(h.dom.window.darter.commitTableInsertion(requestID)).toBe(false);
});

it.each(["tableAlignRight", "tableAlignAllRight"])("%s 只在明确查询时验证表格选区，并拒绝位置、文档、版本和模式失效的请求", async command => {
  const h = await bootMain();
  const { SourceAuthoritySession } = await import("./source-authority");
  const verify = vi.spyOn(SourceAuthoritySession.prototype, "hasExactVisualSelection");
  try {
    const raw = "| A | B |\r\n| --- | --- |\r\n| 一 | 二 |\r\n\r\n| C |\r\n| --- |\r\n| 三 |";
    const documentID = "table-guard";
    let serial = 0;
    const receive = (type: string, fields: Record<string, unknown> = {}) => {
      const requestID = "table-guard-" + ++serial;
      h.receive({ type, requestID, documentID, revision: 0, ...fields });
      return h.sent.find(message => message.requestID === requestID);
    };
    receive("loadDocument", { text: raw });
    const select = (start: number, end: number) => {
      const view = h.editorHost().querySelector<HTMLElement>("#editor")!;
      const cells = view.querySelectorAll("td");
      view.focus();
      h.dom.window.getSelection()!.setBaseAndExtent(cells[start].firstChild!, 1, cells[end].firstChild!, 0);
      h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));
    };
    const query = (verifyTables = true) => receive("queryState", { verifyTables, observeCommands: true })!.state!;
    const action = (target: SentMessage["state"], overrides: Record<string, unknown> = {}) =>
      receive("executeCommand", { command,
        selectionAnchor: target!.selectionAnchor, selectionHead: target!.selectionHead,
        tableCommandBinding: target!.tableCommandBinding, ...overrides });
    const refused = (message: SentMessage | undefined, code = "command_rejected") =>
      expect(message).toMatchObject({ type: "editorError", code });
    const assertUnavailable = (state: ReturnType<typeof query>) =>
      expect(state.availableCommands!.some(command => command.startsWith("table"))).toBe(false);

    select(1, 0);
    assertUnavailable(query(false));
    receive("queryState", { verifyFormats: true });
    expect(verify).not.toHaveBeenCalled();
    const sameTable = query();
    expect(sameTable.availableCommands).toContain(command);
    expect(verify).toHaveBeenCalledTimes(1);
    query(false);
    expect(verify).toHaveBeenCalledTimes(1);

    select(2, 0);
    await settle();
    assertUnavailable(query(false));
    expect(verify).toHaveBeenCalledTimes(1);
    const crossTable = query();
    assertUnavailable(crossTable);
    refused(action(crossTable));
    refused(action(sameTable));
    select(0, 0);
    const current = query();
    refused(action(current, { documentID: "different" }), "stale_revision");
    refused(action(current, { revision: 1 }), "stale_revision");
    refused(action(current, { selectionAnchor: current.selectionHead, selectionHead: current.selectionAnchor }));
    if (command === "tableAlignAllRight") {
      refused(action(current, { tableCommandBinding: undefined }));
      select(2, 2);
      select(0, 0);
      const returned = query();
      expect(returned).toMatchObject({ selectionAnchor: current.selectionAnchor, selectionHead: current.selectionHead });
      expect(returned.tableCommandBinding).not.toBe(current.tableCommandBinding);
      refused(action(current));
    }

    h.searchButton().click();
    expect(h.dom.window.document.activeElement).toBe(h.searchQuery());
    assertUnavailable(query());
    refused(action(current));
    h.searchClose().click();
    select(0, 0);
    const beforeComposition = query();
    const view = h.editorHost().querySelector("#editor")!;
    view.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true, data: "zhong" }));
    assertUnavailable(query());
    refused(action(beforeComposition));
    view.dispatchEvent(new h.dom.window.CompositionEvent("compositionend", { bubbles: true }));
    await settle();

    h.sourceMode().click();
    assertUnavailable(query());
    refused(action(query()));
    receive("executeCommand", { command: "splitMode" });
    assertUnavailable(query());
    refused(action(query()));
    expect(query()).toMatchObject({ revision: 0, canUndo: false, canRedo: false, dirty: false });
    expect(receive("createSnapshot")).toMatchObject({ type: "snapshotReady", revision: 0, text: raw });
  } finally {
    verify.mockRestore();
  }
});

it.each([
  ["tableAlignRight", "A | B\n--- | ---:\n一 | 二\n"],
  ["tableAlignAllLeft", "A | B\n:--- | :---\n一 | 二\n"],
  ["tableAlignAllCenter", "A | B\n:---: | :---:\n一 | 二\n"],
  ["tableAlignAllRight", "A | B\n---: | ---:\n一 | 二\n"],
  ["tableAddRowAfter", "A | B\n--- | ---\n一 | 二\n|  |  |\n"],
  ["tableAddColumnBefore", "A |  | B\n--- | --- | ---\n一 |  | 二\n"],
  ["tableAddColumnAfter", "A | B |  |\n--- | --- | --- |\n一 | 二 |  |\n"],
  ["tableDeleteColumn", "A |\n--- |\n一 |\n"],
])("表格菜单 %s 保留无边缘竖线表格的未改动原文", async (command, expected) => {
  const h = await bootMain();
  const raw = "A | B\n--- | ---\n一 | 二\n";
  const documentID = "table-unpiped";
  h.receive({ type: "loadDocument", requestID: "load-unpiped", documentID, revision: 0, text: raw });
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  editor.focus();
  const text = editor.querySelector("td:last-child")!.firstChild!;
  h.dom.window.getSelection()!.setBaseAndExtent(text, 1, text, 0);
  h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  h.receive({ type: "queryState", requestID: "menu-unpiped", verifyTables: true });
  const target = h.sent.find(message => message.requestID === "menu-unpiped")!.state!;
  expect(target.availableCommands).toContain(command);
  const action = { type: "executeCommand", requestID: "edit-unpiped", command, documentID, revision: 0,
    selectionAnchor: target.selectionAnchor, selectionHead: target.selectionHead, tableCommandBinding: target.tableCommandBinding };
  h.receive(action);
  if (target.tableCommandBinding && command.startsWith("tableAlignAll")) {
    expect(h.lastRevision()).toBe(0);
    h.receive(action);
    await Promise.resolve();
    expect(h.sent.filter(message => message.requestID === action.requestID)).toHaveLength(1);
  }
  expect(h.sent.find(message => message.requestID === "edit-unpiped")).toMatchObject({
    type: "stateChanged", state: { revision: 1, canUndo: true },
  });
  h.receive({ type: "createSnapshot", requestID: "after-unpiped", documentID, revision: 1 });
  expect(h.sent.find(message => message.requestID === "after-unpiped")).toMatchObject({
    type: "snapshotReady", text: expected, revision: 1,
  });
  h.receive({ type: "executeCommand", requestID: "undo-unpiped", command: "undo", documentID, revision: 1 });
  expect(h.sent.find(message => message.requestID === "undo-unpiped")).toMatchObject({
    type: "stateChanged", state: { revision: 2, canUndo: false, canRedo: true },
  });
  h.receive({ type: "createSnapshot", requestID: "restored-unpiped", documentID, revision: 2 });
  expect(h.sent.find(message => message.requestID === "restored-unpiped")).toMatchObject({
    type: "snapshotReady", text: raw, revision: 2,
  });
});

it("表格子菜单停用会合并相邻列表的删除动作", async () => {
  const h = await bootMain();
  const raw = "- 上文\n\n| A |\n| --- |\n\n- 下文\n";
  const documentID = "table-between-lists";
  h.receive({ type: "loadDocument", requestID: "load-separated-lists", documentID, revision: 0, text: raw });
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  editor.focus();
  h.dom.window.getSelection()!.collapse(editor.querySelector("th")!.firstChild!, 1);
  h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  h.receive({ type: "queryState", requestID: "menu-separated-lists", verifyTables: true });
  const target = h.sent.find(message => message.requestID === "menu-separated-lists")!.state!;
  expect(target.availableCommands).toContain("tableAddRowAfter");
  expect(target.availableCommands).not.toContain("tableDelete");
  h.receive({ type: "executeCommand", requestID: "delete-separated-lists", command: "tableDelete",
    documentID, revision: 0, selectionAnchor: target.selectionAnchor, selectionHead: target.selectionHead });
  expect(h.sent.find(message => message.requestID === "delete-separated-lists")).toMatchObject({
    type: "editorError", code: "command_rejected",
  });
  h.receive({ type: "createSnapshot", requestID: "after-separated-lists", documentID, revision: 0 });
  expect(h.sent.find(message => message.requestID === "after-separated-lists")).toMatchObject({
    type: "snapshotReady", text: raw, revision: 0,
  });
});

it("独立表格冷查与换格只做一次整篇证明，热查及普通查询复用当前状态", async () => {
  const h = await bootMain();
  const { SourceAuthoritySession } = await import("./source-authority");
  const prove = vi.spyOn(SourceAuthoritySession.prototype, "provesDocumentChange");
  try {
    const prefix = "原文与表格分开。\n\n".repeat(80);
    const raw = prefix + "| A | B |\r\n| --- | --- |\r\n| 一 | 二 |\n\n下文  \r\n";
    const documentID = "scoped-table-proof";
    let serial = 0;
    const receive = (type: string, fields: Record<string, unknown> = {}) => {
      const requestID = "scoped-table-" + ++serial;
      h.receive({ type, documentID, requestID, revision: 0, ...fields });
      return h.sent.find(message => message.requestID === requestID);
    };
    receive("loadDocument", { text: raw });
    const select = (column: number) => {
      const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
      editor.focus();
      h.dom.window.getSelection()!.collapse(editor.querySelectorAll("td")[column].firstChild!, 1);
      h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));
    };
    const wholeDocumentProofs = () => prove.mock.calls.filter(([transaction]) =>
      transaction.before.childCount > 1);
    select(1);
    receive("queryState", { observeCommands: true });
    expect(prove).not.toHaveBeenCalled();
    const cold = receive("queryState", { verifyTables: true })!.state!;
    expect(cold.availableCommands).toEqual(expect.arrayContaining([
      "tableAlignRight", "tableAlignAllLeft", "tableAlignAllCenter", "tableAlignAllRight", "tableDeleteRow", "tableDelete",
    ]));
    expect(wholeDocumentProofs()).toHaveLength(1);
    prove.mockClear();
    receive("queryState", { verifyTables: true });
    receive("queryState");
    expect(prove).not.toHaveBeenCalled();
    select(0);
    const moved = receive("queryState", { verifyTables: true })!.state!;
    expect(moved.availableCommands).toContain("tableDeleteRow");
    expect(wholeDocumentProofs()).toHaveLength(1);
    receive("executeCommand", { command: "tableDeleteRow",
      selectionAnchor: moved.selectionAnchor, selectionHead: moved.selectionHead });
    expect(receive("createSnapshot", { revision: 1 })).toMatchObject({
      type: "snapshotReady", revision: 1, text: prefix + "| A | B |\r\n| --- | --- |\r\n\n下文  \r\n",
    });
  } finally {
    prove.mockRestore();
  }
});

it("表格同修订的能力查询沿用面板分析，普通状态查询仍刷新", async () => {
  const h = await bootMain();
  const { DocumentAnalysisPanel } = await import("./document-analysis-panel");
  const update = vi.spyOn(DocumentAnalysisPanel.prototype, "update");
  try {
    h.receive({ type: "loadDocument", requestID: "load-table-analysis", documentID: "table-analysis", revision: 0,
      text: "# 标题\n\n| A |\n| --- |\n| 一 |" });
    await settle();
    update.mockClear();
    h.receive({ type: "queryState", requestID: "table-analysis-read", verifyTables: true });
    await settle();
    expect(update).not.toHaveBeenCalled();
    h.receive({ type: "queryState", requestID: "table-analysis-ordinary" });
    await settle();
    expect(update).toHaveBeenCalled();
  } finally {
    update.mockRestore();
  }
});

it.each([
  { name: "相邻列表会接管缩进", prefix: "- upper\n\n", table: "A |  B\n--- |  ---\n一 |  二\n",
    command: "tableDeleteColumn", column: 0, enabled: false },
  { name: "有表外引用的候选仍可能进入相邻列表", prefix: "[ref]: /target\n\n- upper\n\n",
    table: "A |  [ref]\n--- |  ---\n一 |  二\n", command: "tableDeleteColumn", column: 0, enabled: false },
  { name: "表外源码诊断", prefix: "[^bad label]: /target\n\n", table: "| A | B |\n| --- | --- |\n| 一 | 二 |\n",
    command: "tableAlignRight", column: 1, enabled: false, sourceCommit: true },
  { name: "正常独立表", prefix: "上文\n\n", table: "| A | B |\n| --- | --- |\n| 一 | 二 |\n",
    command: "tableAlignRight", column: 1, enabled: true },
])("表格菜单预检与实际提交一致：$name", async ({ prefix, table, command, column, enabled, sourceCommit }) => {
  const h = await bootMain();
  const documentID = "table-differential";
  const raw = prefix + table;
  let serial = 0;
  const receive = (type: string, fields: Record<string, unknown> = {}) => {
    const requestID = "table-differential-" + ++serial;
    h.receive({ type, documentID, requestID, revision: h.lastRevision(), ...fields });
    return h.sent.find(message => message.requestID === requestID);
  };
  receive("loadDocument", { text: sourceCommit ? table : raw });
  if (sourceCommit) {
    h.sourceMode().click();
    const area = h.editorHost().querySelector("textarea")!;
    area.value = raw;
    area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
    h.sourceApply().click();
    h.visualMode().click();
  }
  const editor = h.editorHost().querySelector<HTMLElement>("#editor.ProseMirror")!;
  editor.focus();
  const text = editor.querySelectorAll("td")[column].firstChild!;
  h.dom.window.getSelection()!.setBaseAndExtent(text, 1, text, 0);
  h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  const basis = receive("queryState", { verifyTables: true })!.state!;
  const result = receive("executeCommand", { command,
    selectionAnchor: basis.selectionAnchor, selectionHead: basis.selectionHead });
  expect(basis.availableCommands!.includes(command)).toBe(result?.type === "stateChanged");
  expect(basis.availableCommands!.includes(command)).toBe(enabled);
  if (!enabled) {
    expect(result).toMatchObject({ type: "editorError", code: "command_rejected" });
    expect(receive("queryState")!.state).toMatchObject({
      revision: basis.revision, dirty: basis.dirty, canUndo: basis.canUndo, canRedo: basis.canRedo,
      selectionAnchor: basis.selectionAnchor, selectionHead: basis.selectionHead,
    });
    expect(receive("createSnapshot")).toMatchObject({ type: "snapshotReady", text: raw, revision: basis.revision });
  } else {
    expect(receive("createSnapshot")).toMatchObject({
      type: "snapshotReady", text: raw.replace("| --- | --- |", "| --- | ---: |"), revision: basis.revision + 1,
    });
    receive("executeCommand", { command: "undo" });
    expect(receive("queryState")!.state).toMatchObject({
      canUndo: false, canRedo: true, selectionAnchor: basis.selectionAnchor, selectionHead: basis.selectionHead,
    });
    expect(receive("createSnapshot")).toMatchObject({ type: "snapshotReady", text: raw });
  }
});

it.each([
  ["行内代码", "`[ref]`", undefined, undefined, 0],
  ["普通链接", "[一](/direct)", "td a", "/direct", 1],
  ["转义方括号", "\\[ref\\]", undefined, undefined, 0],
  ["普通未匹配方括号", "[unknown]", undefined, undefined, 0],
  ["完整引用", "[一][ref]", "td a", "/target", 1],
  ["折叠引用", "[ref][]", "td a", "/target", 1],
  ["快捷引用", "[ref]", "td a", "/target", 1],
  ["重复使用有效引用", "[一][ref] [二][ref]", "td a", "/target", 2],
  ["引用图片", "![一][ref]", "td [data-image-href]", "/target", 1],
] as const)("表格沿用有效引用且避免重复整篇证明：%s", async (_name, cell, selector, target, count) => {
  const h = await bootMain();
  const { SourceAuthoritySession } = await import("./source-authority");
  const prove = vi.spyOn(SourceAuthoritySession.prototype, "provesDocumentChange");
  try {
    const raw = "上文  \r\n\r\n[ref]: /target \"题名\"  \n[REF]: /duplicate\r\n\r\n| A | B |\n| --- | --- |\n| " +
      cell + " | 二 |\n\n相邻段  \r\n";
    const documentID = "table-links-proof";
    h.receive({ type: "loadDocument", requestID: "load-table-links", documentID, revision: 0, text: raw });
    const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
    editor.focus();
    const verifyTarget = () => {
      if (!selector) {
        expect(editor.querySelector("td a")).toBeNull();
        return;
      }
      const resources = editor.querySelectorAll<HTMLElement>(selector);
      expect(resources).toHaveLength(count);
      for (const resource of resources) {
        expect(resource.getAttribute("href") ?? resource.dataset.imageHref).toBe(target);
        if (target === "/target" && selector === "td a") expect(resource.getAttribute("title")).toBe("题名");
      }
    };
    verifyTarget();
    const text = editor.querySelector("td:last-child")!.firstChild!;
    h.dom.window.getSelection()!.setBaseAndExtent(text, 1, text, 0);
    h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));
    h.receive({ type: "queryState", requestID: "table-links-state", verifyTables: true });
    const basis = h.sent.find(message => message.requestID === "table-links-state")!.state!;
    expect(basis.availableCommands).toContain("tableAlignRight");
    const whole = prove.mock.calls.filter(([transaction]) => transaction.before.childCount > 1).length;
    expect(whole).toBe(1);
    h.receive({ type: "executeCommand", requestID: "table-links-align", documentID, revision: 0,
      command: "tableAlignRight", selectionAnchor: basis.selectionAnchor, selectionHead: basis.selectionHead });
    h.receive({ type: "createSnapshot", requestID: "table-links-snapshot", documentID, revision: 1 });
    expect(h.sent.find(message => message.requestID === "table-links-snapshot")).toMatchObject({
      type: "snapshotReady", text: raw.replace("| --- | --- |", "| --- | ---: |"), revision: 1,
    });
    verifyTarget();
    h.receive({ type: "executeCommand", requestID: "table-links-undo", documentID, revision: 1, command: "undo" });
    h.receive({ type: "queryState", requestID: "table-links-undone-state" });
    expect(h.sent.find(message => message.requestID === "table-links-undone-state")!.state).toMatchObject({
      revision: 2, canUndo: false, canRedo: true, selectionAnchor: basis.selectionAnchor, selectionHead: basis.selectionHead,
    });
    h.receive({ type: "createSnapshot", requestID: "table-links-undone", documentID, revision: 2 });
    expect(h.sent.find(message => message.requestID === "table-links-undone")).toMatchObject({
      type: "snapshotReady", text: raw, revision: 2,
    });
  } finally {
    prove.mockRestore();
  }
});

it("显示菜单模式随分栏快捷键、源码命令和编辑器控件同步，保留源码草稿与方向", async () => {
  const h = await bootMain();
  const raw = "# 原题\r\n\r\n正文  \n";
  h.receive({ type: "loadDocument", requestID: "view-load", documentID: "view", revision: 0, text: raw });
  h.receive({ type: "queryState", requestID: "view-observe", observeCommands: true });
  expect(h.sent.at(-1)).toMatchObject({ type: "stateChanged", state: { viewMode: "visual" } });

  const shortcut = new h.dom.window.KeyboardEvent("keydown", {
    key: "F6", shiftKey: true, bubbles: true, cancelable: true,
  });
  h.editorHost().querySelector("#editor")!.dispatchEvent(shortcut);
  expect(shortcut.defaultPrevented).toBe(true);
  expect(h.sent.at(-1)).toMatchObject({ type: "commandsChanged", revision: 0, viewMode: "split" });

  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.value = "# 新题\n\n正文  \n";
  area.setSelectionRange(2, 4, "backward");
  area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true, inputType: "insertText" }));
  const command = (name: string) => h.receive({ type: "executeCommand", requestID: `view-${name}`,
    documentID: "view", revision: h.lastRevision(), command: name });
  command("sourceMode");
  expect(h.editorHost().querySelector("textarea#editor")).toBe(area);
  expect(h.editorHost().querySelector(".source-split-preview")).toBeNull();
  expect([area.value, area.selectionStart, area.selectionEnd, area.selectionDirection])
    .toEqual(["# 新题\n\n正文  \n", 2, 4, "backward"]);
  expect(h.sent.at(-1)).toMatchObject({ type: "stateChanged", state: { viewMode: "source", revision: 0 } });
  command("visualMode");
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  expect(area.value).toBe("# 新题\n\n正文  \n");

  const split = h.dom.window.document.querySelector<HTMLButtonElement>(".editor-mode-split")!;
  split.click();
  expect(h.sent.at(-1)).toMatchObject({ type: "commandsChanged", revision: 0, viewMode: "split" });
  h.sourceMode().click();
  expect(h.sent.at(-1)).toMatchObject({ type: "commandsChanged", revision: 0, viewMode: "source" });
  h.sourceCancel().click();
  expect(h.sent.at(-1)).toMatchObject({ type: "commandsChanged", revision: 0, viewMode: "visual" });
  h.receive({ type: "createSnapshot", requestID: "view-original", documentID: "view", revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw, revision: 0 });
});

it("Native订阅后草稿资格即时同步，UI资格事件不冒充正文发布", async () => {
  const h = await bootMain();
  h.receive({ type: "loadDocument", requestID: "observe-load", documentID: "observe", revision: 0, text: "正文\n" });
  expect(h.dom.window.document.documentElement.classList.contains("native-chrome")).toBe(false);
  h.receive({ type: "queryState", requestID: "observe-state", observeCommands: true });
  expect(h.dom.window.document.documentElement.classList.contains("native-chrome")).toBe(true);
  h.receive({ type: "executeCommand", requestID: "observe-source", documentID: "observe", revision: 0, command: "sourceMode" });
  const before = h.stateMessages().length;
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.value = "新草稿\n";
  area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true, inputType: "insertText", data: "新草稿" }));
  expect(h.sent.at(-1)).toMatchObject({ type: "commandsChanged", documentID: "observe", revision: 0,
    availableCommands: expect.arrayContaining(["applySource", "cancelSource"]) });
  expect(h.stateMessages()).toHaveLength(before);
  h.sourceCancel().click();
  expect(h.sent.at(-1)).toMatchObject({ type: "commandsChanged", revision: 0,
    availableCommands: expect.arrayContaining(["sourceMode"]) });
  expect(h.lastRevision()).toBe(0);
});

it("取消正文composition后菜单资格自动恢复且不发布内容版本", async () => {
  const h = await bootMain();
  h.receive({ type: "loadDocument", requestID: "cancel-load", documentID: "cancel", revision: 0, text: "正文\n" });
  h.receive({ type: "queryState", requestID: "cancel-observe", observeCommands: true });
  const before = h.stateMessages().length;
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  editor.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true }));
  await settle(1);
  expect(h.sent.at(-1)).toMatchObject({ type: "commandsChanged", availableCommands: [] });
  editor.dispatchEvent(new h.dom.window.CompositionEvent("compositionend", { bubbles: true }));
  await settle();
  expect(h.sent.at(-1)).toMatchObject({ type: "commandsChanged", revision: 0,
    availableCommands: expect.arrayContaining(["sourceMode", "find"]) });
  expect(h.stateMessages()).toHaveLength(before);
});

it("原生模式入口保留未提交草稿，取消后恢复可信正文和future", async () => {
  const h = await bootMain();
  const raw = "正文\n";
  h.receive({ type: "loadDocument", requestID: "draft-load", documentID: "draft", revision: 0, text: raw });
  const command = (name: string) => h.receive({ type: "executeCommand", requestID: `draft-${name}`,
    documentID: "draft", revision: 0, command: name });
  command("sourceMode");
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.value = "草稿\n";
  area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true, inputType: "insertText", data: "草稿" }));
  command("visualMode");
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  expect(area.value).toBe("草稿\n");
  expect(h.sourceApply().hidden).toBe(false);
  expect(h.sourceCancel().hidden).toBe(false);
  command("cancelSource");
  expect(h.editorHost().querySelector("#editor")?.textContent).toBe("正文");
  expect(h.sent.at(-1)).toMatchObject({ type: "stateChanged", state: { revision: 0, dirty: false, canUndo: false } });
});

it("原生查找跳转立即使用最新分栏草稿，收起后重开也保留源码焦点", async () => {
  const h = await bootMain();
  const documentID = "draft-navigation";
  h.receive({ type: "loadDocument", requestID: "draft-load", documentID, revision: 3, text: "原文\r\n" });
  const execute = (command: string, requestID = command) => h.receive({
    type: "executeCommand", requestID, documentID, revision: 3, command,
  });
  execute("splitMode");
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  execute("showReplace");
  const replacement = h.replacement();
  replacement.focus();
  h.typeSearchQuery("hit");
  area.value = "前言\nhit 尾 hit\n";
  area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true, inputType: "insertText" }));
  area.setSelectionRange(0, 0);
  execute("findNext");
  expect([area.selectionStart, area.selectionEnd]).toEqual([3, 6]);
  expect(h.dom.window.document.activeElement).toBe(replacement);
  h.searchClose().click();
  execute("findPrevious");
  expect([area.selectionStart, area.selectionEnd]).toEqual([9, 12]);
  expect(h.searchBody().hidden).toBe(false);
  expect(h.dom.window.document.querySelector<HTMLSelectElement>(".search-panel-mode")?.value).toBe("find");
  expect(h.dom.window.document.activeElement).toBe(area);
  execute("findNext", "wrap-forward");
  expect([area.selectionStart, area.selectionEnd]).toEqual([3, 6]);
  area.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true }));
  area.dispatchEvent(new h.dom.window.CompositionEvent("compositionend", { bubbles: true }));
  execute("findNext", "during-source-settlement");
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  expect([area.selectionStart, area.selectionEnd]).toEqual([3, 6]);
  await settle();
  execute("findNext", "after-source-settlement");
  expect([area.selectionStart, area.selectionEnd]).toEqual([9, 12]);
  expect(area.value).toBe("前言\nhit 尾 hit\n");
  expect(h.lastRevision()).toBe(3);
  execute("cancelSource");
  h.receive({ type: "createSnapshot", requestID: "original", documentID, revision: 3 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: "原文\r\n", revision: 3 });
});

it.each([
  { name: "只读文档", raw: "原文\r第二行", draft: undefined },
  { name: "源码草稿", raw: "原文\r\n", draft: "草稿\n" },
])("原生替换入口在$name中可查找且保留写入限制", async ({ raw, draft }) => {
  const h = await bootMain();
  h.receive({ type: "loadDocument", requestID: "load", documentID: "doc", revision: 4, text: raw });
  if (draft !== undefined) {
    h.sourceMode().click();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
    area.value = draft;
    area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true, inputType: "insertText" }));
  }

  h.receive({ type: "executeCommand", requestID: "replace", documentID: "doc", revision: 4,
    command: "showReplace" });
  expect(h.searchBody().hidden).toBe(false);
  expect(h.dom.window.document.activeElement).toBe(h.searchQuery());
  expect(h.dom.window.document.querySelector<HTMLSelectElement>(".search-panel-mode")?.value).toBe("replace");
  h.typeSearchQuery(draft === undefined ? "原文" : "草稿");
  await settle();
  expect(h.searchMatches()).toHaveLength(1);
  const replacement = h.dom.window.document.querySelector<HTMLInputElement>(".search-panel-replacement")!;
  replacement.value = "改写";
  replacement.dispatchEvent(new h.dom.window.Event("input", { bubbles: true }));
  h.replaceAll().click();
  expect(h.lastRevision()).toBe(4);
  if (draft !== undefined) {
    expect(h.dom.window.document.querySelector(".search-panel-status")?.textContent).toContain("请先提交或取消源码草稿");
    expect(h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")?.value).toBe(draft);
    h.searchClose().click();
    h.sourceCancel().click();
  } else {
    expect(h.replaceAll().disabled).toBe(true);
  }
  h.receive({ type: "createSnapshot", requestID: "snapshot", documentID: "doc", revision: 4 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw, revision: 4 });
});

it("V2：真实DOM邻接输入、可视查找、图片proof和源码往返保持同一原文", async () => {
  const h = await bootMain();
  const raw = '\uFEFFBefore [[![fake](fake.png)]] after.\r\n\r\n![real](real.png)\r\n';
  const changed = '\uFEFFNew Before [[![fake](fake.png)]] after.\r\n\r\n![real](real.png)\r\n';
  h.receive({ type: 'loadDocument', requestID: 'v2-load', documentID: 'v2-inline', revision: 0, text: raw });
  const editor = h.editorHost().querySelector<HTMLElement>('#editor')!;
  const atom = editor.querySelector<HTMLElement>('.protected-inline')!;
  expect(atom.textContent).toBe('[[![fake](fake.png)]]');
  expect(atom.getAttribute('contenteditable')).toBe('false');
  expect(editor.querySelectorAll('.image-node')).toHaveLength(1);
  const text = editor.querySelector('p')!.firstChild as Text;
  text.insertData(0, 'New ');
  editor.dispatchEvent(new h.dom.window.Event('input', { bubbles: true }));
  await settle(150);
  expect(h.lastRevision()).toBe(1);
  h.receive({ type: 'createSnapshot', requestID: 'v2-snapshot', documentID: 'v2-inline', revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ type: 'snapshotReady', text: changed,
    imageOwnership: { raw: changed, imageURIs: ['real.png'] } });
  h.searchButton().click(); h.typeSearchQuery('fake'); await settle();
  expect(h.searchMatches()).toHaveLength(0);
  h.searchClose().click();
  h.sourceMode().click();
  expect(h.editorHost().querySelector<HTMLTextAreaElement>('textarea')!.value).toBe(changed.replace(/\r\n/g, '\n'));
  h.sourceApply().click();
  expect(h.lastRevision()).toBe(1);
  h.visualMode().click(); h.editorHost().querySelector<HTMLElement>('#editor')!.focus();
  h.receive({ type: 'executeCommand', requestID: 'v2-undo', documentID: 'v2-inline', revision: 1, command: 'undo' });
  h.receive({ type: 'createSnapshot', requestID: 'v2-original', documentID: 'v2-inline', revision: h.lastRevision() });
  expect(h.sent.at(-1)).toMatchObject({ type: 'snapshotReady', text: raw });
  h.receive({ type: 'executeCommand', requestID: 'v2-redo', documentID: 'v2-inline', revision: h.lastRevision(), command: 'redo' });
  h.receive({ type: 'createSnapshot', requestID: 'v2-restored', documentID: 'v2-inline', revision: h.lastRevision() });
  expect(h.sent.at(-1)).toMatchObject({ type: 'snapshotReady', text: changed });
});

it("V2：大纲统计排除canonical保护片段中的伪标题与预览字串", async () => {
  const h = await bootMain();
  const raw = '---\n# Hidden\n---\n\n# Visible\n\nBefore [[secret]] after.\n';
  h.receive({ type: 'loadDocument', requestID: 'v2-analysis-load', documentID: 'v2-analysis', revision: 0, text: raw });
  await settle();
  expect(h.panelHeadings()).toEqual(['Visible']);
  expect(h.panelStat('字符数')).toBe('19');
  expect(h.panelStat('字数')).toBe('3');
});

const frozenVisualSearch = JSON.parse(readFileSync(
  new URL("../../docs/acceptance/visual-search/cases.json", import.meta.url),
  "utf8",
)) as {
  cases: Array<{
    id: number;
    name: string;
    kind: "replace-all" | "no-op" | "reject-partial-grapheme" | "reject-stale-epoch";
    query: string;
    replacement: string;
    safeVisibleMatches: number;
    input: string;
    expected: string;
  }>;
};

function frozenCaseText(path: string): string {
  return readFileSync(new URL(`../../docs/acceptance/visual-search/${path}`, import.meta.url), "utf8");
}

function visualRecoveryButton(h: Harness, name: string): HTMLButtonElement {
  const button = Array.from(h.dom.window.document.querySelectorAll<HTMLButtonElement>(".editor-topbar button"))
    .find(item => item.textContent === name);
  if (!button) throw new Error(`缺少顶栏恢复按钮：${name}`);
  return button;
}

it.each([
  ["add_row_after", "| A | B |\r\n| --- | --- |\r\n| 甲 | 乙 |\r\n|  |  |\r\n"],
  ["add_column_after", "| A | B |  |\r\n| --- | --- | --- |\r\n| 甲 | 乙 |  |\r\n"],
  ["align_right", "| A | B |\r\n| --- | ---: |\r\n| 甲 | 乙 |\r\n"],
  ["delete_row", "| A | B |\r\n| --- | --- |\r\n"],
  ["tableFormat", "| A | B |\r\n| --- | --- |\r\n| 甲 | 乙 |\r\n"],
  ["formatBold", "| A | B |\r\n| --- | --- |\r\n| 甲 | **乙** |\r\n"],
  ["formatClearInline", "| A | B |\r\n| --- | --- |\r\n| 甲 | 乙 |\r\n"],
])("回滚后合法表格编辑 %s 恢复保存及顶栏状态", async (command, expected) => {
  const h = await bootMain();
  const prefix = "\uFEFF保留 [[target]] 字节。\r\n\r\n";
  const table = "| A | B |\r\n| --- | --- |\r\n| 甲 | 乙 |\r\n";
  const tablesToEdit: Record<string, string> = {
    tableFormat: "|A|B|\r\n|---|---|\r\n|甲|乙|\r\n",
    formatClearInline: table.replace("乙", "**乙**"),
  };
  const raw = prefix + (tablesToEdit[command] ?? table);
  const documentID = "table-intent-recovery";
  h.receive({ type: "loadDocument", requestID: "load-table-recovery", documentID, revision: 0, text: raw });
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  const modeStatus = document.querySelector(".editor-mode-status")!;
  const snapshot = (requestID: string) => {
    h.receive({ type: "createSnapshot", requestID, documentID, revision: h.lastRevision() });
    return h.sent.find(message => message.requestID === requestID);
  };
  expect(snapshot("before-rejection")).toMatchObject({ type: "snapshotReady", text: raw, revision: 0 });
  editor.querySelector(".protected-inline")!.remove();
  await settle();
  expect(editor.querySelector(".protected-inline")?.textContent).toBe("[[target]]");
  expect(snapshot("during-rejection")).toMatchObject({ type: "editorError", code: "editor_not_ready" });
  expect(modeStatus.textContent).toBe("当前原文需要源码修复，保存已阻断");

  editor.focus();
  const inlineFormat = command.startsWith("format");
  const cell = editor.querySelector(command === "formatClearInline" ? "td:last-child strong" : "td:last-child")!.firstChild!;
  h.dom.window.getSelection()!.setBaseAndExtent(cell, 1, cell, inlineFormat ? 0 : 1);
  document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  if (command === "tableFormat" || inlineFormat) {
    h.receive({ type: "queryState", requestID: "table-recovery-menu", verifyTables: true, verifyFormats: true });
    const target = h.sent.find(message => message.requestID === "table-recovery-menu")!.state!;
    expect(target.availableCommands).toContain(command);
    const { selectionAnchor, selectionHead, tableCommandBinding } = target;
    h.receive({ type: "executeCommand", requestID: "table-recovery-edit", documentID, revision: 0, command,
      selectionAnchor, selectionHead, tableCommandBinding });
    await Promise.resolve();
  } else {
    const button = h.editorHost().querySelector<HTMLButtonElement>(`[data-table-command="${command}"]`)!;
    if (button.getAttribute("role") === "menuitem") {
      h.editorHost().querySelector<HTMLButtonElement>("[aria-label='更多表格操作'][aria-haspopup='menu']")!.click();
    }
    button.click();
  }

  expect(snapshot("after-table-recovery")).toMatchObject({ type: "snapshotReady", text: prefix + expected, revision: 1 });
  expect(modeStatus.textContent).toBe("");
  expect(visualRecoveryButton(h, "忽略未生效操作").hidden).toBe(true);
});

it("可视编辑回滚后可忽略未生效操作并按原文保存", async () => {
  const h = await bootMain();
  const raw = "\uFEFFBefore [[target]] after.\r\n";
  const documentID = "visual-recovery";
  h.receive({ type: "loadDocument", requestID: "load", documentID, revision: 4, text: raw });
  h.receive({ type: "queryState", requestID: "observe", observeCommands: true });
  const { document } = h.dom.window;
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  const status = document.querySelector(".editor-mode-status")!;
  const snapshot = (requestID: string) => {
    h.receive({ type: "createSnapshot", requestID, documentID, revision: 4 });
    return h.sent.at(-1);
  };
  expect(snapshot("before-edit")).toMatchObject({ type: "snapshotReady", text: raw });
  const text = editor.querySelector("p")!.firstChild!;
  h.dom.window.getSelection()!.setBaseAndExtent(text, 4, text, 2);
  document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  await settle();
  h.receive({ type: "queryState", requestID: "before-selection" });
  const selection = h.sent.at(-1)?.state;
  expect(selection).toMatchObject({ selectionAnchor: 5, selectionHead: 3 });

  editor.querySelector(".protected-inline")!.remove();
  await settle();
  expect(editor.querySelector(".protected-inline")?.textContent).toBe("[[target]]");
  expect(snapshot("after-rejection")).toMatchObject({ type: "editorError", code: "editor_not_ready" });
  expect(status.textContent).toBe("当前原文需要源码修复，保存已阻断");

  const ignore = visualRecoveryButton(h, "忽略未生效操作");
  expect(ignore).toMatchObject({ type: "button", hidden: false, disabled: false });
  const blockedCommands = h.sent.filter(message => message.type === "commandsChanged").at(-1);
  expect(blockedCommands?.availableCommands).toContain("sourceMode");
  expect(blockedCommands?.availableCommands).not.toContain("insertLink");
  const before = h.stateMessages().length;
  const pointerDown = new h.dom.window.MouseEvent("pointerdown", { bubbles: true, cancelable: true });
  ignore.dispatchEvent(pointerDown);
  expect(pointerDown.defaultPrevented).toBe(true);
  ignore.click();
  expect(document.activeElement).toBe(editor);
  expect(ignore.hidden).toBe(true);
  expect(status.textContent).toBe("");
  expect(h.stateMessages()).toHaveLength(before);
  expect(h.sent.at(-1)).toMatchObject({ type: "commandsChanged", revision: 4,
    availableCommands: expect.arrayContaining(["insertLink"]) });
  expect(snapshot("after-ignore")).toMatchObject({ type: "snapshotReady", revision: 4, text: raw });
  h.receive({ type: "queryState", requestID: "final-state" });
  expect(h.sent.at(-1)).toMatchObject({
    type: "stateChanged", state: { revision: 4, dirty: false, canUndo: false, canRedo: false,
      selectionAnchor: 5, selectionHead: 3 },
  });
});

it("可视恢复动作等待组合输入结算，打开源码后保留草稿和保存屏障", async () => {
  const h = await bootMain();
  const raw = "Before [[target]] after.\n";
  const documentID = "recovery-composition";
  h.receive({ type: "loadDocument", requestID: "load", documentID, revision: 0, text: raw });
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  editor.querySelector(".protected-inline")!.remove();
  await settle();
  const openSource = visualRecoveryButton(h, "打开源码模式");
  const ignore = visualRecoveryButton(h, "忽略未生效操作");
  expect(openSource).toMatchObject({ type: "button", hidden: false, disabled: false });

  const { document, CompositionEvent, MouseEvent } = h.dom.window;
  editor.dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true }));
  await Promise.resolve();
  for (const button of [openSource, ignore]) {
    expect(button.disabled).toBe(true);
    button.dispatchEvent(new MouseEvent("click", { bubbles: true }));
  }
  expect(document.activeElement).toBe(editor);
  expect(h.editorHost().querySelector("textarea")).toBeNull();
  editor.dispatchEvent(new CompositionEvent("compositionend", { bubbles: true }));
  await settle();
  expect(openSource.disabled).toBe(false);
  expect(ignore.disabled).toBe(false);
  h.receive({ type: "createSnapshot", requestID: "after-composition", documentID, revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "editor_not_ready" });

  h.searchButton().click();
  const query = h.searchQuery();
  query.dispatchEvent(new CompositionEvent("compositionstart"));
  await Promise.resolve();
  expect(openSource.disabled).toBe(true);
  expect(ignore.disabled).toBe(true);
  ignore.dispatchEvent(new MouseEvent("click", { bubbles: true }));
  expect(document.activeElement).toBe(query);
  query.dispatchEvent(new CompositionEvent("compositionend"));
  await Promise.resolve();
  expect(openSource.disabled).toBe(false);
  h.searchClose().click();

  openSource.focus();
  openSource.click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  expect(document.activeElement).toBe(area);
  expect(area.value).toBe(raw);
  expect(openSource.hidden).toBe(true);
  expect(ignore.hidden).toBe(true);
  area.value = "未提交草稿\n";
  area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
  ignore.dispatchEvent(new MouseEvent("click", { bubbles: true }));
  expect(area.value).toBe("未提交草稿\n");
  h.receive({ type: "createSnapshot", requestID: "after-draft", documentID, revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "editor_not_ready", message: "源码草稿尚未提交" });
  h.sourceCancel().click();
  expect(ignore.hidden).toBe(false);
});

it("忽略未生效操作后仍按语法诊断阻断未证明的原文", async () => {
  const h = await bootMain();
  const raw = "Before [[target]] after.\n\nBefore ^x^ after.\n";
  const documentID = "recovery-diagnostic";
  h.receive({ type: "loadDocument", requestID: "load", documentID, revision: 0, text: raw });
  const openSource = visualRecoveryButton(h, "打开源码模式");
  const ignore = visualRecoveryButton(h, "忽略未生效操作");
  expect(openSource.hidden).toBe(true);
  expect(ignore.hidden).toBe(true);
  const { document } = h.dom.window;
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  editor.querySelector(".protected-inline")!.remove();
  await settle();
  expect(ignore.hidden).toBe(false);
  ignore.focus();
  ignore.click();
  expect(document.activeElement).toBe(editor);
  expect(ignore.hidden).toBe(true);
  expect(document.querySelector(".editor-mode-status")?.textContent).toBe("当前原文需要源码修复，保存已阻断");
  h.receive({ type: "createSnapshot", requestID: "after-ignore", documentID, revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "editor_not_ready" });

  h.sourceMode().click();
  h.sourceApply().click();
  h.receive({ type: "createSnapshot", requestID: "after-proof", documentID, revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", revision: 0, text: raw });
});

it("显式源码提交保留未知语法诊断并按完整原文快照与撤销重做", async () => {
  const h = await bootMain();
  const raw = "\uFEFFBefore ^x^ after.\r\n";
  const committed = "\uFEFFBefore ^y^ after.\r\n";
  h.receive({ type: "loadDocument", requestID: "explicit-load", documentID: "explicit", revision: 0, text: raw });
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea")!;
  area.value = area.value.replace("^x^", "^y^");
  area.setSelectionRange(9, 10, "backward");
  area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
  h.sourceApply().click();
  h.receive({ type: "createSnapshot", requestID: "explicit-snapshot", documentID: "explicit", revision: h.lastRevision() });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: committed });
  expect(h.dom.window.document.querySelector(".editor-mode-status")?.textContent).not.toContain("保存已阻断");
  const revision = h.lastRevision();
  h.receive({ type: "markSaved", requestID: "explicit-saved", documentID: "explicit", revision, text: committed });
  expect(h.stateMessages().at(-1)?.state?.dirty).toBe(false);
  h.visualMode().click();
  h.editorHost().querySelector<HTMLElement>("#editor")!.focus();
  h.receive({ type: "executeCommand", requestID: "explicit-undo", documentID: "explicit", revision, command: "undo" });
  h.receive({ type: "createSnapshot", requestID: "explicit-before", documentID: "explicit", revision: h.lastRevision() });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "editor_not_ready" });
  h.receive({ type: "executeCommand", requestID: "explicit-redo", documentID: "explicit", revision: h.lastRevision(), command: "redo" });
  h.receive({ type: "createSnapshot", requestID: "explicit-after", documentID: "explicit", revision: h.lastRevision() });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: committed });
  expect(h.stateMessages().at(-1)?.state?.dirty).toBe(false);
});

it("已提交的行内代码只在已有链接内提供链接编辑，命令探测保留快照和历史", async () => {
  const h = await bootMain();
  const documentID = "unresolved-link-owner";
  const original = "正文\n";
  const committed = "# 标题\n\n`plain` [`symbol`](./old)\n";
  h.receive({ type: "loadDocument", requestID: "owner-load", documentID, revision: 0, text: original });
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.value = committed;
  area.setSelectionRange(3, 3);
  area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
  h.sourceApply().click();
  h.visualMode().click();

  const select = (selector: string) => {
    const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
    editor.focus();
    const text = editor.querySelector(selector)!.firstChild!;
    h.dom.window.getSelection()!.collapse(text, 1);
    h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));
    return editor;
  };
  const query = (id: string, observeCommands = false) => {
    h.receive({ type: "queryState", requestID: id, observeCommands });
    return h.sent.find(message => message.requestID === id);
  };
  const snapshot = (id: string, revision: number, text: string) => {
    h.receive({ type: "createSnapshot", requestID: id, documentID, revision });
    expect.soft(h.sent.find(message => message.requestID === id)).toMatchObject({ type: "snapshotReady", revision, text });
  };

  select("h1");
  const heading = query("owner-heading", true);
  expect.soft(heading).toMatchObject({ type: "stateChanged", state: { revision: 1, saveEligible: true, canUndo: true,
    availableCommands: expect.arrayContaining(["undo", "find"]) } });
  expect(heading?.state?.availableCommands ?? []).toContain("insertLink");
  snapshot("owner-heading-snapshot", 1, committed);

  h.searchButton().click();
  await settle(1);
  expect(h.searchBody().hidden).toBe(false);
  const beforeSelection = h.sent.length;
  h.searchClose().click();
  const editor = select("code");
  await settle(1);
  expect(h.sent.slice(beforeSelection).find(message => message.type === "commandsChanged"))
    .toMatchObject({ documentID, revision: 1, availableCommands: expect.arrayContaining(["undo", "find"]) });
  const link = query("owner-inline-code");
  expect.soft(link).toMatchObject({ type: "stateChanged", state: { revision: 1, saveEligible: true, canUndo: true } });
  expect(link?.state?.availableCommands ?? []).not.toContain("insertLink");
  h.receive({ type: "executeCommand", requestID: "owner-rejected-link", documentID, revision: 1,
    command: "insertLink", selectionAnchor: link?.state?.selectionAnchor, selectionHead: link?.state?.selectionHead });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  editor.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
    key: "k", metaKey: true, bubbles: true, cancelable: true,
  }));
  expect(h.linkEditor()).toBeNull();
  snapshot("owner-inline-code-snapshot", 1, committed);

  select("a code");
  expect(query("owner-existing-code-link")?.state?.availableCommands).toContain("insertLink");
  editor.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
    key: "k", metaKey: true, bubbles: true, cancelable: true,
  }));
  expect(h.linkEditor()?.querySelector<HTMLInputElement>(".link-editor-href")?.value).toBe("./old");
  h.linkEditor()?.querySelector<HTMLButtonElement>(".link-editor-cancel")?.click();
  snapshot("owner-wrapped-code-snapshot", 1, committed);

  h.receive({ type: "executeCommand", requestID: "owner-undo", documentID, revision: 1, command: "undo" });
  snapshot("owner-undone", 2, original);
  expect(query("owner-undone-state")).toMatchObject({ type: "stateChanged", state: {
    saveEligible: true, canUndo: false, canRedo: true, availableCommands: expect.arrayContaining(["insertLink"]),
  } });
  h.receive({ type: "executeCommand", requestID: "owner-redo", documentID, revision: 2, command: "redo" });
  snapshot("owner-redone", 3, committed);
  expect(query("owner-redone-state")).toMatchObject({ type: "stateChanged", state: {
    saveEligible: true, canUndo: true, canRedo: false,
  } });
});

it("允许明确提交未改动的未知源码且不制造文档历史", async () => {
  const h = await bootMain();
  const raw = "^x^\n";
  h.receive({ type: "loadDocument", requestID: "explicit-noop-load", documentID: "explicit-noop", revision: 0, text: raw });
  const states = h.stateMessages().length;
  h.sourceMode().click();
  expect(h.sourceApply().disabled).toBe(false);
  h.sourceApply().click();
  expect(h.stateMessages()).toHaveLength(states);
  expect(h.lastRevision()).toBe(0);
  h.receive({ type: "createSnapshot", requestID: "explicit-noop-snapshot", documentID: "explicit-noop", revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw });
  expect(h.stateMessages().at(-1)?.state).toMatchObject({ dirty: false, canUndo: false, canRedo: false });
});

it("可视查找仅计可编辑内容，不计链接目标、标题和代码语言", async () => {
  const h = await bootMain();
  const raw = '[alpha](alpha "alpha") alpha\n\n```alpha\nalpha\n```\n';
  h.receive({
    type: "loadDocument", requestID: "visible-content", documentID: "visible-content",
    revision: 0, text: raw,
  });
  h.searchButton().click();
  const before = h.stateMessages().length;
  h.typeSearchQuery("alpha");
  await settle();
  expect(h.searchMatches()).toHaveLength(3);
  expect(Array.from(h.dom.window.document.querySelectorAll(".search-panel-match mark"), item => item.textContent))
    .toEqual(["alpha", "alpha", "alpha"]);
  expect(h.searchResultsText()).toContain("可编辑内容");
  expect(h.stateMessages()).toHaveLength(before);
  expect(h.editorHost().querySelector(".ProseMirror")).not.toBeNull();
  h.sourceMode().click();
  await settle();
  expect(h.searchMatches()).toHaveLength(6);
  h.visualMode().click();
  await settle();
  expect(h.searchMatches()).toHaveLength(3);
  expect(h.stateMessages()).toHaveLength(before);
});

it("可视查找按位置定位第二个同文结果，保留查询焦点与正文历史", async () => {
  const h = await bootMain();
  const raw = "[alpha](target) alpha\n";
  h.receive({ type: "loadDocument", requestID: "visible-navigation", documentID: "visible-nav", revision: 0, text: raw });
  h.searchButton().click();
  h.typeSearchQuery("alpha");
  await settle();
  h.searchQuery().focus();
  const messages = h.sent.length;
  const buttons = h.dom.window.document.querySelectorAll<HTMLButtonElement>(".search-panel-match-button");
  expect(buttons).toHaveLength(2);
  const pointer = new h.dom.window.MouseEvent("pointerdown", { bubbles: true, cancelable: true });
  buttons[1].dispatchEvent(pointer);
  expect(pointer.defaultPrevented).toBe(true);
  buttons[1].click();
  expect(h.dom.window.document.activeElement).toBe(h.searchQuery());
  expect(h.sent).toHaveLength(messages);
  h.sourceMode().click();
  const source = h.editorHost().querySelector<HTMLTextAreaElement>("textarea")!;
  expect(source.selectionStart).toBe(raw.lastIndexOf("alpha"));
  expect(source.selectionEnd).toBe(raw.lastIndexOf("alpha") + 5);
  expect(h.sent).toHaveLength(messages);
});

it("可视全部替换超过显示上限仍完整提交且只需一次Undo", async () => {
  const h = await bootMain();
  const raw = "\uFEFF" + Array.from({length:140}, () => "alpha").join(" ") + "\r\n";
  const expected = "\uFEFF" + Array.from({length:140}, () => "beta").join(" ") + "\r\n";
  h.receive({type:"loadDocument",requestID:"visible-all-load",documentID:"visible-all",revision:0,text:raw});
  h.searchButton().click();
  h.typeSearchQuery("alpha");
  await settle();
  expect(h.searchMatches()).toHaveLength(100);
  const replacement = h.replacement();
  expect(replacement).not.toBeNull();
  replacement.value = "beta";
  replacement.dispatchEvent(new h.dom.window.Event("input", {bubbles:true}));
  const before = h.stateMessages().length;
  expect(h.replaceAll().disabled).toBe(false);
  h.replaceAll().click();
  expect(h.stateMessages()).toHaveLength(before+1);
  h.receive({type:"createSnapshot",requestID:"visible-all-snapshot",documentID:"visible-all",revision:h.lastRevision()});
  expect(h.sent.at(-1)).toMatchObject({type:"snapshotReady",text:expected});
  // Document history is intentionally isolated while query/replacement has focus.
  h.editorHost().querySelector<HTMLElement>("#editor")!.focus();
  h.receive({type:"executeCommand",requestID:"visible-all-undo",documentID:"visible-all",revision:h.lastRevision(),command:"undo"});
  h.receive({type:"createSnapshot",requestID:"visible-all-after-undo",documentID:"visible-all",revision:h.lastRevision()});
  expect(h.sent.at(-1)).toMatchObject({type:"snapshotReady",text:raw});
  h.editorHost().querySelector<HTMLElement>("#editor")!.focus();
  h.receive({type:"executeCommand",requestID:"visible-all-redo",documentID:"visible-all",revision:h.lastRevision(),command:"redo"});
  h.receive({type:"createSnapshot",requestID:"visible-all-after-redo",documentID:"visible-all",revision:h.lastRevision()});
  expect(h.sent.at(-1)).toMatchObject({type:"snapshotReady",text:expected});
});

it("源码全部替换超过显示上限时重新完整搜索并一次提交", async () => {
  const h = await bootMain();
  const raw = `<x>${Array.from({ length: 140 }, () => "alpha").join(" ")}</x>\r\n`;
  const expected = `<x>${Array.from({ length: 140 }, () => "beta").join(" ")}</x>\r\n`;
  h.receive({ type: "loadDocument", requestID: "source-all-load", documentID: "source-all", revision: 0, text: raw });
  h.sourceMode().click();
  h.searchButton().click();
  h.typeSearchQuery("alpha");
  await settle();
  expect(h.searchMatches()).toHaveLength(100);
  const replacement = h.replacement();
  expect(h.searchResultsText()).toContain("重新校验完整结果");
  replacement.value = "beta";
  replacement.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
  expect(h.replaceAll().disabled).toBe(false);
  const before = h.stateMessages().length;
  h.replaceAll().click();
  expect(h.stateMessages()).toHaveLength(before + 1);
  h.receive({ type: "createSnapshot", requestID: "source-all-snapshot", documentID: "source-all", revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: expected });
  h.editorHost().querySelector<HTMLTextAreaElement>("textarea")!.focus();
  h.receive({ type: "executeCommand", requestID: "source-all-undo", documentID: "source-all", revision: 1, command: "undo" });
  h.receive({ type: "createSnapshot", requestID: "source-all-undo-snapshot", documentID: "source-all", revision: 2 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw });
});

it("源码完整搜索达到硬上限时整批拒绝并保留替换意图", async () => {
  const h = await bootMain();
  const raw = `<x>${Array.from({ length: 10_001 }, () => "alpha").join(" ")}</x>\n`;
  h.receive({ type: "loadDocument", requestID: "source-cap-load", documentID: "source-cap", revision: 0, text: raw });
  h.sourceMode().click();
  h.searchButton().click();
  h.typeSearchQuery("alpha");
  await settle();
  h.replacement().value = "beta";
  h.replacement().dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
  const before = h.stateMessages().length;
  h.replaceAll().click();
  expect(h.stateMessages()).toHaveLength(before);
  expect(h.dom.window.document.querySelector(".search-panel-status")?.textContent).toContain("安全上限");
  expect(h.searchQuery().value).toBe("alpha");
  expect(h.replacement().value).toBe("beta");
  h.receive({ type: "createSnapshot", requestID: "source-cap-snapshot", documentID: "source-cap", revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw });
  expect(h.stateMessages().at(-1)?.state).toMatchObject({ revision: 0, dirty: false, canUndo: false });
});

it("可视单个替换经结果选择只改目标并把源码 caret 放在插入末尾", async () => {
  const h = await bootMain();
  const raw = "alpha alpha\n";
  h.receive({ type: "loadDocument", requestID: "visual-one-load", documentID: "visual-one", revision: 0, text: raw });
  h.searchButton().click();
  h.typeSearchQuery("alpha");
  await settle();
  h.dom.window.document.querySelectorAll<HTMLButtonElement>(".search-panel-match-button")[1]!.click();
  h.replacement().value = "beta";
  h.replacement().dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
  h.replacement().focus();
  const before = h.stateMessages().length;
  h.replaceSelected().click();
  expect(h.stateMessages()).toHaveLength(before + 1);
  expect(h.lastRevision()).toBe(1);
  expect(h.dom.window.document.activeElement).toBe(h.replacement());
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea")!;
  expect(area.value).toBe("alpha beta\n");
  expect([area.selectionStart, area.selectionEnd]).toEqual([10, 10]);
});

it("可视替换在 replacement/body composition 期间保留候选且不消费 Enter/Esc", async () => {
  const h = await bootMain();
  const raw = "alpha alpha\n";
  h.receive({ type: "loadDocument", requestID: "visual-ime-load", documentID: "visual-ime", revision: 0, text: raw });
  h.searchButton().click();
  h.typeSearchQuery("alpha");
  await settle();
  const replacement = h.replacement();
  replacement.focus();
  replacement.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true }));
  replacement.value = "zhong";
  replacement.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true, isComposing: true }));
  const before = h.stateMessages().length;
  const enter = new h.dom.window.KeyboardEvent("keydown", {
    key: "Enter", bubbles: true, cancelable: true, isComposing: true,
  });
  const escape = new h.dom.window.KeyboardEvent("keydown", {
    key: "Escape", bubbles: true, cancelable: true, isComposing: true,
  });
  replacement.dispatchEvent(enter);
  replacement.dispatchEvent(escape);
  h.receive({ type: "executeCommand", requestID: "replace-during-panel-ime", documentID: "visual-ime", revision: 0,
    command: "showReplace" });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  expect(h.dom.window.document.activeElement).toBe(replacement);
  h.replaceAll().click();
  expect(enter.defaultPrevented).toBe(false);
  expect(escape.defaultPrevented).toBe(false);
  expect(replacement.value).toBe("zhong");
  expect(h.stateMessages()).toHaveLength(before);

  replacement.value = "beta";
  replacement.dispatchEvent(new h.dom.window.CompositionEvent("compositionend", { bubbles: true }));
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  editor.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true }));
  h.receive({ type: "executeCommand", requestID: "replace-during-editor-ime", documentID: "visual-ime", revision: 0,
    command: "showReplace" });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  h.replaceAll().click();
  expect(h.stateMessages()).toHaveLength(before);
  editor.dispatchEvent(new h.dom.window.CompositionEvent("compositionend", { bubbles: true }));
  await settle();
  h.replaceAll().click();
  expect(h.stateMessages()).toHaveLength(before + 1);
  h.receive({ type: "createSnapshot", requestID: "visual-ime-snapshot", documentID: "visual-ime", revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: "beta beta\n" });
});

it.each(frozenVisualSearch.cases.filter(item => item.kind === "replace-all"))(
  "冻结可视替换 $id: $name 经真实面板一次发布并可 Undo/Redo",
  async fixture => {
    const h = await bootMain();
    const raw = frozenCaseText(fixture.input);
    const expected = frozenCaseText(fixture.expected);
    const documentID = `frozen-${fixture.id}`;
    h.receive({ type: "loadDocument", requestID: `load-${fixture.id}`, documentID, revision: 0, text: raw });
    h.searchButton().click();
    h.typeSearchQuery(fixture.query);
    await settle();

    expect(h.searchMatches()).toHaveLength(Math.min(fixture.safeVisibleMatches, 100));
    expect(h.searchResultsText()).toContain("可编辑内容");
    h.replacement().value = fixture.replacement;
    h.replacement().dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
    h.replacement().focus();
    const before = h.stateMessages().length;
    expect(h.replaceAll().disabled).toBe(false);
    h.replaceAll().click();
    expect(h.stateMessages()).toHaveLength(before + 1);
    expect(h.lastRevision()).toBe(1);
    expect(h.dom.window.document.activeElement).toBe(h.replacement());

    h.receive({
      type: "createSnapshot", requestID: `snapshot-${fixture.id}`,
      documentID, revision: h.lastRevision(),
    });
    expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: expected });
    expect(h.stateMessages().at(-1)?.state).toMatchObject({ dirty: true, canUndo: true, canRedo: false });

    h.editorHost().querySelector<HTMLElement>("#editor")!.focus();
    h.receive({
      type: "executeCommand", requestID: `undo-${fixture.id}`,
      documentID, revision: h.lastRevision(), command: "undo",
    });
    h.receive({
      type: "createSnapshot", requestID: `undo-snapshot-${fixture.id}`,
      documentID, revision: h.lastRevision(),
    });
    expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw });

    h.editorHost().querySelector<HTMLElement>("#editor")!.focus();
    h.receive({
      type: "executeCommand", requestID: `redo-${fixture.id}`,
      documentID, revision: h.lastRevision(), command: "redo",
    });
    h.receive({
      type: "createSnapshot", requestID: `redo-snapshot-${fixture.id}`,
      documentID, revision: h.lastRevision(),
    });
    expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: expected });
  },
);

it("冻结可视替换 12: no-op 保留 future、保存点和替换意图", async () => {
  const fixture = frozenVisualSearch.cases.find(item => item.id === 12)!;
  const h = await bootMain();
  const raw = frozenCaseText(fixture.input);
  h.receive({ type: "loadDocument", requestID: "noop-load", documentID: "noop", revision: 0, text: raw });
  h.searchButton().click();
  h.typeSearchQuery(fixture.query);
  await settle();
  h.replacement().value = "beta";
  h.replacement().dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
  h.replaceAll().click();
  await settle();
  h.editorHost().querySelector<HTMLElement>("#editor")!.focus();
  h.receive({ type: "executeCommand", requestID: "noop-undo", documentID: "noop", revision: 1, command: "undo" });
  await settle();
  expect(h.stateMessages().at(-1)?.state).toMatchObject({ revision: 2, dirty: false, canRedo: true });

  h.replacement().value = fixture.replacement;
  h.replacement().dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
  h.replacement().focus();
  const before = h.stateMessages().length;
  h.replaceAll().click();
  expect(h.stateMessages()).toHaveLength(before);
  expect(h.lastRevision()).toBe(2);
  expect(h.dom.window.document.querySelector(".search-panel-status")?.textContent).toContain("未产生更改");
  expect(h.replacement().value).toBe(fixture.replacement);
  expect(h.stateMessages().at(-1)?.state).toMatchObject({ dirty: false, canRedo: true });

  h.editorHost().querySelector<HTMLElement>("#editor")!.focus();
  h.receive({ type: "executeCommand", requestID: "noop-redo", documentID: "noop", revision: 2, command: "redo" });
  h.receive({ type: "createSnapshot", requestID: "noop-snapshot", documentID: "noop", revision: 3 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw.replace("alpha", "beta") });
});

it("冻结可视替换 13: 部分 ZWJ 查询在真实面板不可替换", async () => {
  const fixture = frozenVisualSearch.cases.find(item => item.id === 13)!;
  const h = await bootMain();
  const raw = frozenCaseText(fixture.input);
  h.receive({ type: "loadDocument", requestID: "zwj-load", documentID: "zwj", revision: 0, text: raw });
  h.searchButton().click();
  h.typeSearchQuery(fixture.query);
  await settle();
  expect(h.searchMatches()).toHaveLength(0);
  expect(h.replaceAll().disabled).toBe(true);
  expect(h.searchResultsText()).toContain("0 处匹配");
  h.receive({ type: "createSnapshot", requestID: "zwj-snapshot", documentID: "zwj", revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw });
  expect(h.stateMessages().at(-1)?.state).toMatchObject({ revision: 0, dirty: false, canUndo: false });
});

it("冻结可视替换 14: 同身份新 load 后旧结果按钮按 epoch 拒绝", async () => {
  const fixture = frozenVisualSearch.cases.find(item => item.id === 14)!;
  const h = await bootMain();
  const raw = frozenCaseText(fixture.input);
  h.receive({ type: "loadDocument", requestID: "epoch-load-1", documentID: "epoch", revision: 0, text: raw });
  h.searchButton().click();
  h.typeSearchQuery(fixture.query);
  await settle();
  h.replacement().value = fixture.replacement;
  h.replacement().dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
  const staleResult = h.dom.window.document.querySelector<HTMLButtonElement>(".search-panel-match-button")!;
  const staleReplace = h.replaceAll();

  h.receive({ type: "loadDocument", requestID: "epoch-load-2", documentID: "epoch", revision: 0, text: raw });
  await settle();
  const before = h.stateMessages().length;
  staleReplace.click();
  expect(h.dom.window.document.querySelector(".search-panel-status")?.textContent).toBe("");
  staleResult.click();
  expect(h.dom.window.document.querySelector(".search-panel-status")?.textContent).toContain("过期");
  expect(h.stateMessages()).toHaveLength(before);
  expect(h.searchResultsText()).toContain("输入查询");
  expect(h.dom.window.document.querySelector(".search-panel-replacement")).not.toBeNull();
  expect(h.replaceAll().disabled).toBe(true);
  h.receive({ type: "createSnapshot", requestID: "epoch-snapshot", documentID: "epoch", revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw });
  expect(h.stateMessages().at(-1)?.state).toMatchObject({ revision: 0, dirty: false, canUndo: false });
});

function openLinkEditorAtCaret(h: Harness, offset = 1): HTMLFormElement {
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  const label = editor.querySelector("a")!.firstChild!;
  const range = h.dom.window.document.createRange();
  range.setStart(label, offset);
  range.collapse(true);
  h.dom.window.getSelection()!.removeAllRanges();
  h.dom.window.getSelection()!.addRange(range);
  h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));
  editor.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
    key: "k", metaKey: true, bubbles: true, cancelable: true,
  }));
  const form = h.linkEditor();
  if (!form) throw new Error("Expected link editor");
  return form;
}

async function rootLinkHarness(
  withHistory = false,
  text = "[alpha](./old)\n\nbody\n",
): Promise<Harness> {
  const h = await bootMain();
  h.receive({ type: "loadDocument", requestID: "root-link-load", documentID: "root-link", revision: 0,
    text });
  if (withHistory) {
    h.sourceMode().click();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea")!;
    area.value = text.replace(/\n$/, "!\n");
    area.dispatchEvent(new h.dom.window.Event("input", { bubbles: true }));
    h.sourceApply().click();
    h.visualMode().click();
  }
  await settle();
  openLinkEditorAtCaret(h);
  return h;
}

it("edits a bare URL through the real Mod-K form and restores its spelling on Undo", async () => {
  const raw = "www.example.org\r\n";
  const h = await rootLinkHarness(false, raw);
  const form = h.linkEditor()!;
  expect(form.querySelector<HTMLInputElement>('.link-editor-href')!.value).toBe('http://www.example.org');
  form.querySelector<HTMLInputElement>('.link-editor-href')!.value = './new';
  form.dispatchEvent(new h.dom.window.Event('submit', { bubbles: true, cancelable: true }));
  expect(h.lastRevision()).toBe(1);
  h.receive({ type: 'createSnapshot', requestID: 'bare-link-edited', documentID: 'root-link', revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ type: 'snapshotReady', text: '[www.example.org](./new)\r\n' });
  h.receive({ type: 'executeCommand', requestID: 'bare-link-undo', documentID: 'root-link', revision: 1, command: 'undo' });
  expect(h.lastRevision()).toBe(2);
  h.receive({ type: 'createSnapshot', requestID: 'bare-link-restored', documentID: 'root-link', revision: 2 });
  expect(h.sent.at(-1)).toMatchObject({ type: 'snapshotReady', text: raw });
});

it("replaces bare email labels through the real search panel as one Bridge edit", async () => {
  const raw = '\uFEFFwriter@example.org and writer@example.net\r\n';
  const h = await bootMain();
  h.receive({ type: 'loadDocument', requestID: 'email-load', documentID: 'email', revision: 0, text: raw });
  h.searchButton().click();
  h.typeSearchQuery('writer');
  await settle();
  expect(h.searchMatches()).toHaveLength(2);
  h.replacement().value = 'author';
  h.replacement().dispatchEvent(new h.dom.window.InputEvent('input', { bubbles: true }));
  const before = h.stateMessages().length;
  h.replaceAll().click();
  expect(h.stateMessages()).toHaveLength(before + 1);
  expect(h.lastRevision()).toBe(1);
  h.receive({ type: 'createSnapshot', requestID: 'email-replaced', documentID: 'email', revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ type: 'snapshotReady',
    text: '\uFEFF[author@example.org](<mailto:writer@example.org>) and [author@example.net](<mailto:writer@example.net>)\r\n' });
  h.editorHost().querySelector<HTMLElement>('#editor')!.focus();
  h.receive({ type: 'executeCommand', requestID: 'email-undo', documentID: 'email', revision: 1, command: 'undo' });
  h.receive({ type: 'createSnapshot', requestID: 'email-restored', documentID: 'email', revision: 2 });
  expect(h.sent.at(-1)).toMatchObject({ type: 'snapshotReady', text: raw });
});

it("root070: rejected image descriptors never update the current document DOM", async () => {
  const h = await bootMain();
  h.receive({ type: "loadDocument", requestID: "image-owner-load", documentID: "image-current",
    revision: 0, text: "![local](./a.png)\n" });
  const before = h.editorHost().innerHTML;
  const messages = h.stateMessages().length;
  h.receive({
    type: "setImageDescriptors", requestID: "image-stale-descriptors", documentID: "image-old",
    revision: 0, documentEpoch: "123e4567-e89b-12d3-a456-426614174000",
    imageOwnership: {
      documentID: "image-old", revision: 0, raw: "![local](./a.png)\n",
      imageURIs: ["./a.png"],
    },
    descriptors: [{ href: "./a.png", status: "ready",
      displayURL: "darter-asset://resource/123e4567-e89b-12d3-a456-426614174001" }],
  });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "stale_revision" });
  expect(h.editorHost().innerHTML).toBe(before);
  expect(h.stateMessages()).toHaveLength(messages);
  h.receive({
    type: "setImageDescriptors", requestID: "image-valid-descriptors", documentID: "image-current",
    revision: 0, documentEpoch: "123e4567-e89b-12d3-a456-426614174000",
    imageOwnership: {
      documentID: "image-current", revision: 0, raw: "![local](./a.png)\n",
      imageURIs: ["./a.png"],
    },
    descriptors: [{ href: "./a.png", status: "ready",
      displayURL: "darter-asset://resource/123e4567-e89b-12d3-a456-426614174003" }],
  });
  expect(h.sent.at(-1)).toMatchObject({ type: "stateChanged", state: { revision: 0, dirty: false } });
  expect(h.editorHost().querySelector(".image-node img")?.getAttribute("src"))
    .toBe("darter-asset://resource/123e4567-e89b-12d3-a456-426614174003");
});

it("INK-M1-090: descriptors independently reject same-revision raw and owner changes", async () => {
  const h = await bootMain();
  const raw = "![local](./a.png)\n";
  h.receive({
    type: "loadDocument", requestID: "proof-load", documentID: "proof-doc",
    revision: 4, text: raw,
  });
  const before = h.editorHost().innerHTML;
  for (const mismatch of [
    { requestID: "proof-raw-mismatch", proofRaw: "![changed](./a.png)\n", owners: ["./a.png"] },
    { requestID: "proof-owner-mismatch", proofRaw: raw, owners: ["./b.png"] },
  ]) {
    h.receive({
      type: "setImageDescriptors", requestID: mismatch.requestID, documentID: "proof-doc",
      revision: 4, documentEpoch: "123e4567-e89b-12d3-a456-426614174000",
      imageOwnership: {
        documentID: "proof-doc", revision: 4, raw: mismatch.proofRaw,
        imageURIs: mismatch.owners,
      },
      descriptors: [{
        href: mismatch.owners[0], status: "ready",
        displayURL: "darter-asset://resource/123e4567-e89b-12d3-a456-426614174000",
      }],
    });

    expect(h.sent.at(-1)).toMatchObject({
      type: "editorError", requestID: mismatch.requestID, code: "stale_revision",
    });
    expect(h.editorHost().innerHTML).toBe(before);
  }
});

it("INK-M1-090: descriptors reject a matching proof while composition is active", async () => {
  const h = await bootMain();
  const raw = "![local](./a.png)\n";
  h.receive({
    type: "loadDocument", requestID: "proof-composition-load", documentID: "proof-composition",
    revision: 2, text: raw,
  });
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  editor.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true }));
  const before = h.editorHost().innerHTML;
  h.receive({
    type: "setImageDescriptors", requestID: "proof-composition-descriptors",
    documentID: "proof-composition", revision: 2,
    documentEpoch: "123e4567-e89b-12d3-a456-426614174000",
    imageOwnership: {
      documentID: "proof-composition", revision: 2, raw, imageURIs: ["./a.png"],
    },
    descriptors: [{ href: "./a.png", status: "missing" }],
  });

  expect(h.sent.at(-1)).toMatchObject({
    type: "editorError", requestID: "proof-composition-descriptors",
    code: "editor_not_ready",
  });
  expect(h.editorHost().innerHTML).toBe(before);
});

it("INK-M1-090: descriptor proof cannot cross a load or asset epoch", async () => {
  const h = await bootMain();
  const firstRaw = "![first](./first.png)\n";
  const secondRaw = "![second](./second.png)\n";
  h.receive({
    type: "loadDocument", requestID: "proof-first-load", documentID: "proof-first",
    revision: 0, text: firstRaw,
  });
  h.receive({
    type: "loadDocument", requestID: "proof-second-load", documentID: "proof-second",
    revision: 0, text: secondRaw,
  });
  const afterLoad = h.editorHost().innerHTML;
  h.receive({
    type: "setImageDescriptors", requestID: "proof-cross-load", documentID: "proof-first",
    revision: 0, documentEpoch: "123e4567-e89b-12d3-a456-426614174020",
    imageOwnership: {
      documentID: "proof-first", revision: 0, raw: firstRaw, imageURIs: ["./first.png"],
    },
    descriptors: [{ href: "./first.png", status: "missing" }],
  });
  expect(h.sent.at(-1)).toMatchObject({
    type: "editorError", requestID: "proof-cross-load", code: "stale_revision",
  });
  expect(h.editorHost().innerHTML).toBe(afterLoad);

  const proof = {
    documentID: "proof-second", revision: 0, raw: secondRaw, imageURIs: ["./second.png"],
  };
  h.receive({
    type: "setImageDescriptors", requestID: "proof-epoch-bind", documentID: "proof-second",
    revision: 0, documentEpoch: "123e4567-e89b-12d3-a456-426614174021",
    imageOwnership: proof,
    descriptors: [{ href: "./second.png", status: "missing" }],
  });
  expect(h.sent.at(-1)).toMatchObject({ type: "stateChanged" });
  const bound = h.editorHost().innerHTML;
  h.receive({
    type: "setImageDescriptors", requestID: "proof-cross-epoch", documentID: "proof-second",
    revision: 0, documentEpoch: "123e4567-e89b-12d3-a456-426614174022",
    imageOwnership: proof,
    descriptors: [{ href: "./second.png", status: "unsupported" }],
  });
  expect(h.sent.at(-1)).toMatchObject({
    type: "editorError", requestID: "proof-cross-epoch", code: "command_rejected",
  });
  expect(h.editorHost().innerHTML).toBe(bound);
});

it("root070: image import preserves an active link-field composition", async () => {
  const h = await rootLinkHarness();
  h.receive({ type: "queryState", requestID: "image-selection-sample" });
  const selection = h.sent.at(-1)!.state!;
  const form = h.linkEditor()!;
  const input = form.querySelector<HTMLInputElement>(".link-editor-href")!;
  input.value = "zhong";
  input.focus();
  input.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true }));
  const messages = h.stateMessages().length;
  const revision = h.lastRevision();
  h.receive({
    type: "applyImageImport", requestID: "image-during-link-composition", documentID: "root-link",
    revision, documentEpoch: "123e4567-e89b-12d3-a456-426614174000",
    assetID: "123e4567-e89b-12d3-a456-426614174001",
    selectionAnchor: selection.selectionAnchor, selectionHead: selection.selectionHead,
    uri: "darter-draft://asset/123e4567-e89b-12d3-a456-426614174001",
    alt: "image", title: null,
    displayURL: "darter-asset://resource/123e4567-e89b-12d3-a456-426614174002",
  });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  expect(form.isConnected).toBe(true);
  expect(input.value).toBe("zhong");
  expect(h.dom.window.document.activeElement).toBe(input);
  expect(h.editorHost().querySelector(".image-node")).toBeNull();
  expect(h.stateMessages()).toHaveLength(messages);
  expect(h.lastRevision()).toBe(revision);
  input.dispatchEvent(new h.dom.window.CompositionEvent("compositionend", { bubbles: true }));
  form.querySelector<HTMLButtonElement>(".link-editor-cancel")!.click();
  h.receive({
    type: "applyImageImport", requestID: "image-after-link-composition", documentID: "root-link",
    revision, documentEpoch: "123e4567-e89b-12d3-a456-426614174000",
    assetID: "123e4567-e89b-12d3-a456-426614174001",
    selectionAnchor: selection.selectionAnchor, selectionHead: selection.selectionHead,
    uri: "darter-draft://asset/123e4567-e89b-12d3-a456-426614174001",
    alt: "image", title: null,
    displayURL: "darter-asset://resource/123e4567-e89b-12d3-a456-426614174002",
  });
  expect(h.sent.at(-1)).toMatchObject({ type: "stateChanged", state: { revision: revision + 1, dirty: true } });
  expect(h.editorHost().querySelector(".image-node")).not.toBeNull();
});

it("INK-M1-077: first-save retry follows the current asset owner through the bridge", async () => {
  const h = await bootMain();
  const documentID = "image-retry";
  const documentEpoch = "123e4567-e89b-12d3-a456-426614174010";
  const assetID = "123e4567-e89b-12d3-a456-426614174011";
  const draft = `darter-draft://asset/${assetID}`;
  h.receive({
    type: "loadDocument", requestID: "retry-load", documentID, revision: 0, text: "",
  });
  h.receive({ type: "queryState", requestID: "retry-selection" });
  const selection = h.sent.at(-1)!.state!;
  h.receive({
    type: "applyImageImport", requestID: "retry-import", documentID, revision: 0,
    documentEpoch, assetID, uri: draft, alt: "图", title: null,
    displayURL: "darter-asset://resource/123e4567-e89b-12d3-a456-426614174012",
    selectionAnchor: selection.selectionAnchor, selectionHead: selection.selectionHead,
  });
  expect(h.sent.at(-1)).toMatchObject({
    type: "stateChanged", state: { revision: 1, dirty: true },
  });
  h.receive({
    type: "prepareImageSave", requestID: "retry-first", documentID, revision: 1,
    imageOwnership: {
      documentID, revision: 1, raw: `![图](${draft})`, imageURIs: [draft],
    },
    documentEpoch, rewrites: [{ assetID, from: draft, to: "Note.assets/a.png" }],
  });
  expect(h.sent.at(-1)).toMatchObject({ type: "stateChanged", state: { revision: 2 } });

  h.receive({
    type: "prepareImageSave", requestID: "retry-same", documentID, revision: 2,
    imageOwnership: {
      documentID, revision: 2, raw: "![图](Note.assets/a.png)",
      imageURIs: ["Note.assets/a.png"],
    },
    documentEpoch, rewrites: [{ assetID, from: draft, to: "Note.assets/a.png" }],
  });
  expect(h.sent.at(-1)).toMatchObject({ type: "stateChanged", state: { revision: 2 } });
  h.receive({
    type: "prepareImageSave", requestID: "retry-other", documentID, revision: 2,
    imageOwnership: {
      documentID, revision: 2, raw: "![图](Note.assets/a.png)",
      imageURIs: ["Note.assets/a.png"],
    },
    documentEpoch, rewrites: [{ assetID, from: draft, to: "Other.assets/a.png" }],
  });
  expect(h.sent.at(-1)).toMatchObject({ type: "stateChanged", state: { revision: 3 } });
  h.receive({
    type: "createSnapshot", requestID: "retry-snapshot", documentID, revision: 3,
  });
  expect(h.sent.at(-1)).toMatchObject({
    type: "snapshotReady", revision: 3, text: "![图](Other.assets/a.png)",
  });
  h.receive({
    type: "executeCommand", requestID: "retry-undo", documentID, revision: 3, command: "undo",
  });
  h.receive({
    type: "createSnapshot", requestID: "retry-after-undo", documentID, revision: 4,
  });
  expect(h.sent.at(-1)).toMatchObject({
    type: "snapshotReady", revision: 4, text: "![图](Note.assets/a.png)",
  });
});

it("INK-M1-083: snapshot binds raw and canonical image owners atomically", async () => {
  const h = await bootMain();
  const raw = [
    "    ![code](Old.assets/missing-code.png)",
    "",
    "![real](Old.assets/real.png)",
    "",
  ].join("\n");
  h.receive({
    type: "loadDocument", requestID: "owners-load", documentID: "owners-doc",
    revision: 4, text: raw,
  });
  h.receive({
    type: "createSnapshot", requestID: "owners-snapshot", documentID: "owners-doc",
    revision: 4,
  });
  expect(h.sent.at(-1)).toMatchObject({
    type: "snapshotReady",
    requestID: "owners-snapshot",
    documentID: "owners-doc",
    revision: 4,
    text: raw,
    imageOwnership: {
      documentID: "owners-doc",
      revision: 4,
      raw,
      imageURIs: ["Old.assets/real.png"],
    },
  });
});

it("INK-M1-083: bare-CR snapshot keeps raw bytes while proving owners", async () => {
  const h = await bootMain();
  const raw = "![real](Old.assets/real.png)\rplain";
  h.receive({
    type: "loadDocument", requestID: "bare-cr-load", documentID: "bare-cr-doc",
    revision: 0, text: raw,
  });
  h.receive({
    type: "createSnapshot", requestID: "bare-cr-snapshot", documentID: "bare-cr-doc",
    revision: 0,
  });
  expect(h.sent.at(-1)).toMatchObject({
    type: "snapshotReady",
    text: raw,
    imageOwnership: { raw, imageURIs: ["Old.assets/real.png"] },
  });
});

it("INK-M1-083: image access carries the current canonical owner proof", async () => {
  const h = await bootMain();
  const raw = "![local](Old.assets/a.png)\n";
  h.receive({
    type: "loadDocument", requestID: "access-load", documentID: "access-doc",
    revision: 2, text: raw,
  });
  h.receive({
    type: "setImageDescriptors", requestID: "access-descriptor", documentID: "access-doc",
    revision: 2, documentEpoch: "123e4567-e89b-12d3-a456-426614174000",
    imageOwnership: {
      documentID: "access-doc", revision: 2, raw, imageURIs: ["Old.assets/a.png"],
    },
    descriptors: [{ href: "Old.assets/a.png", status: "denied", displayURL: null }],
  });
  h.editorHost().querySelector<HTMLButtonElement>(".image-access-button")!.click();

  expect(h.sent.at(-1)).toMatchObject({
    type: "imageAccessRequested",
    documentID: "access-doc",
    revision: 2,
    href: "Old.assets/a.png",
    imageOwnership: {
      documentID: "access-doc",
      revision: 2,
      raw,
      imageURIs: ["Old.assets/a.png"],
    },
  });
});

it("root062: link action pointerdown keeps an active candidate field focused", async () => {
  const h = await rootLinkHarness();
  const form = h.linkEditor()!;
  const href = form.querySelector<HTMLInputElement>(".link-editor-href")!;
  href.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", {bubbles:true}));
  href.value = "zhong";
  const cancel = form.querySelector<HTMLButtonElement>(".link-editor-cancel")!;
  const pointer = new h.dom.window.MouseEvent("pointerdown", {bubbles:true,cancelable:true});
  cancel.dispatchEvent(pointer);
  expect(pointer.defaultPrevented).toBe(true);
  expect(form.isConnected).toBe(true);
  expect(h.dom.window.document.activeElement).toBe(href);
  expect(href.value).toBe("zhong");
});

it("root062: link submit blocks form navigation without consuming an IME Enter key", async () => {
  const h = await rootLinkHarness();
  const form = h.linkEditor()!;
  const href = form.querySelector<HTMLInputElement>(".link-editor-href")!;
  href.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", {bubbles:true}));
  const before = h.sent.length;
  const enter = new h.dom.window.KeyboardEvent("keydown", {key:"Enter",isComposing:true,bubbles:true,cancelable:true});
  href.dispatchEvent(enter);
  expect(enter.defaultPrevented).toBe(false);
  const submit = new h.dom.window.Event("submit", {bubbles:true,cancelable:true});
  form.dispatchEvent(submit);
  expect(submit.defaultPrevented).toBe(true);
  expect(form.isConnected).toBe(true);
  expect(h.sent).toHaveLength(before);
});

it("root061: caret inside a link edits its existing target", async () => {
  const h = await rootLinkHarness();
  const form = h.linkEditor()!;
  const href = form.querySelector<HTMLInputElement>(".link-editor-href")!;
  expect(href.value).toBe("./old");
  href.value = "./new";
  form.dispatchEvent(new h.dom.window.Event("submit", {bubbles:true,cancelable:true}));
  h.receive({type:"createSnapshot",requestID:"root-link-snapshot",documentID:"root-link",revision:h.lastRevision()});
  expect(h.sent.at(-1)).toMatchObject({type:"snapshotReady",text:"[alpha](./new)\n\nbody\n"});
});

it("preserves a multiline reference title on form no-op and href-only edits", async () => {
  const raw = '[go][ref]\n\n> [ref]:\n>   <docs/old.md>\n>   "line one\n>   line &amp; two"\n';
  const h = await rootLinkHarness(false, raw);
  h.linkEditor()!.dispatchEvent(new h.dom.window.Event("submit", { bubbles: true, cancelable: true }));
  expect(h.lastRevision()).toBe(0);
  h.receive({ type: "createSnapshot", requestID: "multiline-no-op", documentID: "root-link", revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw });
  const form = openLinkEditorAtCaret(h);
  form.querySelector<HTMLInputElement>(".link-editor-href")!.value = "docs/new.md";
  form.dispatchEvent(new h.dom.window.Event("submit", { bubbles: true, cancelable: true }));
  expect(h.lastRevision()).toBe(1);
  h.receive({ type: "createSnapshot", requestID: "multiline-href", documentID: "root-link", revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw.replace("docs/old.md", "docs/new.md") });
});

it("root061: link input composition keeps the form and candidate on Cancel", async () => {
  const h = await rootLinkHarness();
  const form = h.linkEditor()!;
  const href = form.querySelector<HTMLInputElement>(".link-editor-href")!;
  href.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart",{bubbles:true}));
  href.value = "zhong";
  href.dispatchEvent(new h.dom.window.InputEvent("input",{bubbles:true,isComposing:true}));
  const before = h.sent.length;
  form.querySelector<HTMLButtonElement>(".link-editor-cancel")!.click();
  expect(form.isConnected).toBe(true);
  expect(h.dom.window.document.activeElement).toBe(href);
  expect(href.value).toBe("zhong");
  expect(h.sent).toHaveLength(before);
});

it("链接输入 composition 守卫表单动作、外部导航与跨 load 候选", async () => {
  const h = await rootLinkHarness(false, "# [alpha](./old)\n\nbody\n");
  const form = h.linkEditor()!;
  const title = form.querySelector<HTMLInputElement>(".link-editor-title")!;
  title.focus();
  title.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true }));
  title.value = "zhong";
  title.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true, isComposing: true }));
  const revision = h.lastRevision();
  const messages = h.stateMessages().length;

  // submit 取消的是表单导航；下方键盘 Esc 的输入法默认行为仍保留。
  expect(form.dispatchEvent(new h.dom.window.Event("submit", {
    bubbles: true, cancelable: true,
  }))).toBe(false);
  form.querySelector<HTMLButtonElement>(".link-editor-remove")!.click();
  form.querySelector<HTMLButtonElement>(".link-editor-cancel")!.click();
  expect(form.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
    key: "Escape", isComposing: true, bubbles: true, cancelable: true,
  }))).toBe(true);
  h.sourceMode().click();
  h.searchButton().click();
  h.headingButtons()[0]!.click();

  expect(form.isConnected).toBe(true);
  expect(h.dom.window.document.activeElement).toBe(title);
  expect(title.value).toBe("zhong");
  expect(h.editorHost().querySelector(".ProseMirror")).not.toBeNull();
  expect(h.findBar().classList.contains("is-open")).toBe(false);
  expect(h.stateMessages()).toHaveLength(messages);
  expect(h.lastRevision()).toBe(revision);

  h.receive({
    type: "loadDocument", requestID: "root-link-next", documentID: "root-link-next", revision: 0,
    text: "next\n",
  });
  expect(form.isConnected).toBe(true);
  expect(h.dom.window.document.activeElement).toBe(title);
  expect(title.value).toBe("zhong");
  title.dispatchEvent(new h.dom.window.CompositionEvent("compositionend", { bubbles: true }));
  expect(form.isConnected).toBe(false);
  form.dispatchEvent(new h.dom.window.Event("submit", { bubbles: true, cancelable: true }));
  expect(form.querySelector(".link-editor-status")?.textContent).toContain("过期");
  h.receive({
    type: "createSnapshot", requestID: "root-link-next-snapshot",
    documentID: "root-link-next", revision: 0,
  });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: "next\n" });
});

it("root061: Native document Undo is refused while a link field holds focus", async () => {
  const h = await rootLinkHarness(true);
  const revision = h.lastRevision();
  const messages = h.stateMessages().length;
  h.receive({type:"executeCommand",requestID:"root-link-undo",documentID:"root-link",revision,command:"undo"});
  expect(h.sent.at(-1)).toMatchObject({type:"editorError",code:"command_rejected"});
  expect(h.stateMessages()).toHaveLength(messages);
  expect(h.lastRevision()).toBe(revision);
});

it("链接取消和 no-op 不清除 future，回正文后 Native Redo 仍可用", async () => {
  const h = await rootLinkHarness(true);
  h.linkEditor()!.querySelector<HTMLButtonElement>(".link-editor-cancel")!.click();
  h.receive({
    type: "executeCommand", requestID: "root-link-future-undo", documentID: "root-link",
    revision: h.lastRevision(), command: "undo",
  });
  expect(h.stateMessages().at(-1)?.state?.canRedo).toBe(true);

  let form = openLinkEditorAtCaret(h);
  const afterUndoMessages = h.stateMessages().length;
  form.querySelector<HTMLButtonElement>(".link-editor-cancel")!.click();
  expect(h.stateMessages()).toHaveLength(afterUndoMessages);
  expect(h.stateMessages().at(-1)?.state?.canRedo).toBe(true);

  form = openLinkEditorAtCaret(h);
  form.dispatchEvent(new h.dom.window.Event("submit", { bubbles: true, cancelable: true }));
  expect(h.stateMessages()).toHaveLength(afterUndoMessages);
  expect(h.stateMessages().at(-1)?.state?.canRedo).toBe(true);
  h.receive({
    type: "executeCommand", requestID: "root-link-future-redo", documentID: "root-link",
    revision: h.lastRevision(), command: "redo",
  });
  expect(h.sent.at(-1)).toMatchObject({ type: "stateChanged", state: { canRedo: false } });
});

it("root061: flag-only composing document Cmd-Z does not consume the key", async () => {
  const h = await rootLinkHarness(true);
  h.linkEditor()!.querySelector<HTMLButtonElement>(".link-editor-cancel")!.click();
  const revision = h.lastRevision();
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  const event = new h.dom.window.KeyboardEvent("keydown",{key:"z",metaKey:true,isComposing:true,bubbles:true,cancelable:true});
  editor.dispatchEvent(event);
  expect(event.defaultPrevented).toBe(false);
  expect(h.lastRevision()).toBe(revision);
});

it("提供键盘可达的可视/源码切换和草稿提交取消入口", async () => {
  const h = await bootMain();
  h.receive({
    type: "loadDocument", requestID: "load-mode", documentID: "doc-mode", revision: 0,
    text: "# 标题\n\n正文\n",
  });
  await settle();
  expect(h.sourceMode().type).toBe("button");
  expect(h.sourceMode().getAttribute("aria-pressed")).toBe("false");
  h.sourceMode().click();
  expect(h.editorHost().querySelector("textarea#editor")).not.toBeNull();
  expect(h.sourceMode().getAttribute("aria-pressed")).toBe("true");
  expect(h.sourceApply().disabled).toBe(true);
  const draft = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  draft.value = "# 标题\n\n源码修改\n";
  draft.dispatchEvent(new h.dom.window.Event("input", { bubbles: true }));
  expect(h.sourceApply().disabled).toBe(false);
  h.sourceCancel().click();
  expect(h.editorHost().querySelector(".ProseMirror")).not.toBeNull();
  expect(h.visualMode().getAttribute("aria-pressed")).toBe("true");
  expect(h.stateMessages()).toHaveLength(1);
});

it("生产 main 工具栏新建两列表格并通过正式 Bridge 快照", async () => {
  const h = await bootMain();
  const expected = "| 列 1 | 列 2 |\n| --- | --- |\n|  |  |";
  h.receive({
    type: "loadDocument", requestID: "load-table", documentID: "doc-table", revision: 0,
    text: "",
  });
  expect(h.insertTable().type).toBe("button");

  h.insertTable().click();
  expect(h.lastRevision()).toBe(0);
  expect(h.editorHost().querySelector('dialog')).not.toBeNull();
  h.editorHost().querySelector('dialog form')!.dispatchEvent(new h.dom.window.Event('submit', { bubbles: true, cancelable: true }));

  expect(h.editorHost().querySelectorAll("table th")).toHaveLength(2);
  expect(h.editorHost().querySelectorAll("table td")).toHaveLength(2);
  expect(h.stateMessages().at(-1)?.state).toMatchObject({ revision: 1, dirty: true });
  h.receive({
    type: "createSnapshot", requestID: "snapshot-table", documentID: "doc-table", revision: 1,
  });
  expect(h.sent.find((message) => message.type === "snapshotReady" &&
    message.requestID === "snapshot-table")).toMatchObject({ text: expected, revision: 1 });
});

it("表格跳出创建的空段落可通过正式 Bridge 保存并撤销", async () => {
  const h = await bootMain();
  const raw = "\uFEFF| A |\r\n| --- |\r\n| 下 |\r\n";
  const documentID = "doc-table-escape";
  h.receive({ type: "loadDocument", requestID: "load-escape", documentID, revision: 0, text: raw });
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;

  const esc = new h.dom.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, bubbles: true, cancelable: true });
  expect(editor.dispatchEvent(esc)).toBe(false);
  expect(h.stateMessages().at(-1)?.state).toMatchObject({ revision: 1, saveEligible: true, canUndo: true });
  h.receive({ type: "createSnapshot", requestID: "save-escape", documentID, revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: `${raw}\r\n`, revision: 1,
    imageOwnership: { raw: `${raw}\r\n`, imageURIs: [] } });

  h.receive({ type: "executeCommand", requestID: "undo-escape", documentID, revision: 1, command: "undo" });
  h.receive({ type: "createSnapshot", requestID: "save-undo-escape", documentID, revision: 2 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw, revision: 2 });
});

it("生产 main 任务 checkbox 通过 Bridge 发布单字符切换与历史", async () => {
  const h = await bootMain();
  const input = "- [ ] 中文任务\r\n- [X] 保持\r\n";
  const expected = input.replace("[ ] 中文", "[x] 中文");
  h.receive({
    type: "loadDocument", requestID: "load-task", documentID: "doc-task", revision: 0,
    text: input,
  });
  const checkbox = h.editorHost().querySelector<HTMLInputElement>('input[type="checkbox"]')!;

  checkbox.click();

  expect(h.stateMessages().at(-1)?.state).toMatchObject({ revision: 1, dirty: true });
  h.receive({
    type: "createSnapshot", requestID: "snapshot-task", documentID: "doc-task", revision: 1,
  });
  expect(h.sent.find((message) => message.type === "snapshotReady" &&
    message.requestID === "snapshot-task")).toMatchObject({ text: expected });
  h.receive({
    type: "executeCommand", requestID: "undo-task", documentID: "doc-task",
    revision: 1, command: "undo",
  });
  h.receive({
    type: "createSnapshot", requestID: "snapshot-task-undo", documentID: "doc-task", revision: 2,
  });
  expect(h.sent.find((message) => message.type === "snapshotReady" &&
    message.requestID === "snapshot-task-undo")).toMatchObject({ text: input });
});

it("Mod-K 通过生产 DOM 入口创建链接，取消不改变文档", async () => {
  const h = await bootMain();
  h.receive({
    type: "loadDocument", requestID: "load-link", documentID: "doc-link", revision: 0,
    text: "正文\n",
  });
  await settle();
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  const paragraphText = editor.querySelector("p")!.firstChild!;
  const range = h.dom.window.document.createRange();
  range.setStart(paragraphText, 0);
  range.setEnd(paragraphText, 2);
  const selection = h.dom.window.getSelection()!;
  selection.removeAllRanges();
  selection.addRange(range);
  h.dom.window.document.dispatchEvent(new h.dom.window.Event("selectionchange"));

  const shortcut = new h.dom.window.KeyboardEvent("keydown", {
    key: "k", metaKey: true, bubbles: true, cancelable: true,
  });
  expect(editor.dispatchEvent(shortcut)).toBe(false);
  const form = h.linkEditor();
  expect(form).not.toBeNull();
  const href = form!.querySelector<HTMLInputElement>(".link-editor-href")!;
  expect(h.dom.window.document.activeElement).toBe(href);
  expect(form!.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
    key: "Escape", bubbles: true, cancelable: true,
  }))).toBe(false);
  expect(h.linkEditor()).toBeNull();
  expect(h.lastRevision()).toBe(0);

  expect(editor.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
    key: "k", metaKey: true, bubbles: true, cancelable: true,
  }))).toBe(false);
  const createForm = h.linkEditor()!;
  createForm.querySelector<HTMLInputElement>(".link-editor-href")!.value = "./target";
  createForm.querySelector<HTMLInputElement>(".link-editor-title")!.value = "标题";
  createForm.dispatchEvent(new h.dom.window.Event("submit", { bubbles: true, cancelable: true }));
  await settle();
  h.receive({
    type: "createSnapshot", requestID: "snapshot-link", documentID: "doc-link", revision: 1,
  });
  expect(h.sent.at(-1)).toMatchObject({
    type: "snapshotReady", requestID: "snapshot-link", text: '[正文](./target "标题")\n',
  });

  expect(editor.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
    key: "k", metaKey: true, bubbles: true, cancelable: true,
  }))).toBe(false);
  const noOpForm = h.linkEditor()!;
  expect(noOpForm.querySelector<HTMLInputElement>(".link-editor-href")!.value).toBe("./target");
  expect(noOpForm.querySelector<HTMLInputElement>(".link-editor-title")!.value).toBe("标题");
  noOpForm.dispatchEvent(new h.dom.window.Event("submit", { bubbles: true, cancelable: true }));
  expect(h.lastRevision()).toBe(1);

  expect(editor.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
    key: "k", metaKey: true, bubbles: true, cancelable: true,
  }))).toBe(false);
  const editForm = h.linkEditor()!;
  editForm.querySelector<HTMLInputElement>(".link-editor-href")!.value = "./edited";
  editForm.querySelector<HTMLInputElement>(".link-editor-title")!.value = "";
  editForm.dispatchEvent(new h.dom.window.Event("submit", { bubbles: true, cancelable: true }));
  expect(editForm.querySelector(".link-editor-status")?.textContent).toBe("");
  expect(h.linkEditor()).toBeNull();
  expect(h.lastRevision()).toBe(2);

  expect(editor.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
    key: "k", metaKey: true, bubbles: true, cancelable: true,
  }))).toBe(false);
  const removeForm = h.linkEditor()!;
  removeForm.querySelector<HTMLButtonElement>(".link-editor-remove")!.click();
  expect(h.lastRevision()).toBe(3);
  h.receive({
    type: "createSnapshot", requestID: "snapshot-unlinked", documentID: "doc-link", revision: 3,
  });
  expect(h.sent.at(-1)).toMatchObject({
    type: "snapshotReady", requestID: "snapshot-unlinked", text: "正文\n",
  });

  let activeEditor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  expect(activeEditor.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
    key: "z", metaKey: true, bubbles: true, cancelable: true,
  }))).toBe(false);
  expect(h.lastRevision()).toBe(4);
  h.receive({
    type: "createSnapshot", requestID: "snapshot-link-undo", documentID: "doc-link", revision: 4,
  });
  expect(h.sent.at(-1)).toMatchObject({
    type: "snapshotReady", requestID: "snapshot-link-undo", text: "[正文](./edited)\n",
  });
  activeEditor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  expect(activeEditor.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
    key: "z", metaKey: true, shiftKey: true, bubbles: true, cancelable: true,
  }))).toBe(false);
  expect(h.lastRevision()).toBe(5);
  h.receive({
    type: "createSnapshot", requestID: "snapshot-link-redo", documentID: "doc-link", revision: 5,
  });
  expect(h.sent.at(-1)).toMatchObject({
    type: "snapshotReady", requestID: "snapshot-link-redo", text: "正文\n",
  });
});

it("链接表单拒绝 composition、危险 href 与跨 load 的旧快照", async () => {
  const h = await bootMain();
  h.receive({
    type: "loadDocument", requestID: "load-link-a", documentID: "link-a", revision: 0,
    text: "alpha\n",
  });
  await settle();
  const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
  editor.dispatchEvent(new h.dom.window.Event("compositionstart", { bubbles: true }));
  expect(editor.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
    key: "k", metaKey: true, bubbles: true, cancelable: true,
  }))).toBe(true);
  expect(h.linkEditor()).toBeNull();
  editor.dispatchEvent(new h.dom.window.Event("compositionend", { bubbles: true }));
  await settle();

  expect(editor.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
    key: "k", metaKey: true, bubbles: true, cancelable: true,
  }))).toBe(false);
  const unsafe = h.linkEditor()!;
  unsafe.querySelector<HTMLInputElement>(".link-editor-href")!.value = "bad target";
  unsafe.dispatchEvent(new h.dom.window.Event("submit", { bubbles: true, cancelable: true }));
  expect(unsafe.querySelector(".link-editor-status")?.textContent).toContain("safe Markdown");
  expect(h.lastRevision()).toBe(0);
  expect(h.stateMessages().at(-1)?.state).toMatchObject({ dirty: false, canUndo: false });
  unsafe.querySelector<HTMLButtonElement>(".link-editor-cancel")!.click();

  expect(editor.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
    key: "k", metaKey: true, bubbles: true, cancelable: true,
  }))).toBe(false);
  const stale = h.linkEditor()!;
  stale.querySelector<HTMLInputElement>(".link-editor-href")!.value = "./stale";
  h.receive({
    type: "loadDocument", requestID: "load-link-b", documentID: "link-b", revision: 0,
    text: "bravo\n",
  });
  await settle();
  expect(h.linkEditor()).toBeNull();
  stale.dispatchEvent(new h.dom.window.Event("submit", { bubbles: true, cancelable: true }));
  expect(stale.querySelector(".link-editor-status")?.textContent).toContain("过期");
  h.receive({
    type: "createSnapshot", requestID: "snapshot-link-b", documentID: "link-b", revision: 0,
  });
  expect(h.sent.at(-1)).toMatchObject({
    type: "snapshotReady", requestID: "snapshot-link-b", text: "bravo\n",
  });
});

it("拒绝错误文档的保存回执且不污染 dirty 保存基线", async () => {
  const h = await bootMain();
  h.receive({
    type: "loadDocument", requestID: "load-receipt", documentID: "doc-receipt",
    revision: 0, text: "a\n",
  });
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.value = "ab\n";
  area.dispatchEvent(new h.dom.window.Event("input", { bubbles: true }));
  h.sourceApply().click();
  expect(h.stateMessages().at(-1)?.state?.dirty).toBe(true);

  h.receive({
    type: "markSaved", requestID: "wrong-receipt", documentID: "wrong-document",
    revision: h.lastRevision(), text: "ab\n",
  });
  expect(h.sent.at(-1)?.type).toBe("editorError");
  expect(h.sent.at(-1)?.code).toBe("stale_revision");

  area.focus();
  h.receive({
    type: "executeCommand", requestID: "undo-after-wrong", documentID: "doc-receipt",
    revision: h.lastRevision(), command: "undo",
  });
  h.receive({
    type: "executeCommand", requestID: "redo-after-wrong", documentID: "doc-receipt",
    revision: h.lastRevision(), command: "redo",
  });
  expect(h.stateMessages().at(-1)?.state?.dirty).toBe(true);
});

it("未知容器与正文混排时保留可视投影并阻断快照", () => {
  const hPromise = bootMain();
  return hPromise.then((h) => {
    h.receive({
      type: "loadDocument", requestID: "load-container", documentID: "doc-container",
      revision: 0, text: "正文\n\n::: note\n未知内容\n:::\n\n尾段\n",
    });
    expect(h.editorHost().querySelector(".ProseMirror")).not.toBeNull();
    expect(h.editorHost().querySelector("textarea#editor")).toBeNull();
    expect(h.editorHost().textContent).toContain("正文");
    expect(h.editorHost().textContent).toContain("尾段");
    h.receive({
      type: "createSnapshot", requestID: "snapshot-container", documentID: "doc-container",
      revision: 0,
    });
    expect(h.sent.at(-1)?.type).toBe("editorError");
    expect(h.sent.at(-1)?.code).toBe("editor_not_ready");
  });
});

it("synthetic PM composition 只发布一次 Bridge revision 且快照读取最终原文", async () => {
  const h = await bootMain();
  h.receive({
    type: "loadDocument", requestID: "load-ime", documentID: "doc-ime",
    revision: 0, text: "a\n",
  });
  const editor = h.editorHost().querySelector<HTMLElement>(".ProseMirror")!;
  const paragraph = editor.querySelector("p")!;
  const text = paragraph.firstChild as Text;
  editor.dispatchEvent(new h.dom.window.Event("compositionstart", { bubbles: true }));
  text.data = "a中文";
  editor.dispatchEvent(new h.dom.window.Event("input", { bubbles: true }));
  editor.dispatchEvent(new h.dom.window.Event("compositionend", { bubbles: true }));
  await settle(150);

  expect(h.stateMessages().filter(message => message.requestID === undefined)).toHaveLength(1);
  expect(h.lastRevision()).toBe(1);
  h.receive({
    type: "createSnapshot", requestID: "snapshot-ime", documentID: "doc-ime",
    revision: 1,
  });
  expect(h.sent.find(message => message.type === "snapshotReady" &&
    message.requestID === "snapshot-ime")).toMatchObject({
      revision: 1,
      text: "a中文\n",
    });
});

it("compositionend 后排空 PM final 再唯一发布、快照与面板", async () => {
  const h = await bootMain();
  h.receive({
    type: "loadDocument", requestID: "load-late-ime", documentID: "doc-late-ime",
    revision: 0, text: "a\n",
  });
  h.searchButton().click();
  h.typeSearchQuery("中文");
  await settle();
  expect(h.searchResultsText()).toContain("0 处匹配");

  const editor = h.editorHost().querySelector<HTMLElement>(".ProseMirror")!;
  const text = editor.querySelector("p")!.firstChild as Text;
  editor.dispatchEvent(new h.dom.window.Event("compositionstart", { bubbles: true }));
  text.data = "azh";
  editor.dispatchEvent(new h.dom.window.Event("input", { bubbles: true }));
  // 最终候选先落 DOM，但交给 prosemirror-view 在 compositionend 后的
  // observer 排空；此时发起 snapshot，不能同步读到中间拼音。
  text.data = "a中文";
  editor.dispatchEvent(new h.dom.window.Event("compositionend", { bubbles: true }));
  h.receive({
    type: "createSnapshot", requestID: "snapshot-late-ime", documentID: "doc-late-ime",
    revision: 0,
  });
  expect(h.sent.some(message => message.type === "snapshotReady" &&
    message.requestID === "snapshot-late-ime")).toBe(false);

  await settle(120);
  expect(h.stateMessages().filter(message => message.requestID === undefined)).toHaveLength(1);
  expect(h.lastRevision()).toBe(1);
  expect(h.sent.find(message => message.type === "snapshotReady" &&
    message.requestID === "snapshot-late-ime")).toMatchObject({
      revision: 1,
      text: "a中文\n",
    });
  expect(h.panelStat("字数")).toBe(expectedStats("a中文\n").writingUnits);
  expect(h.searchResultsText()).toContain("1 处匹配");

  h.receive({
    type: "markSaved", requestID: "old-ime-receipt", documentID: "doc-late-ime",
    revision: 0, text: "a\n",
  });
  expect(h.stateMessages().at(-1)?.state?.dirty).toBe(true);
  h.receive({
    type: "createSnapshot", requestID: "snapshot-after-old-receipt",
    documentID: "doc-late-ime", revision: 1,
  });
  expect(h.sent.find(message => message.type === "snapshotReady" &&
    message.requestID === "snapshot-after-old-receipt")).toMatchObject({
      revision: 1,
      text: "a中文\n",
    });
});

it("composition drain 跨 load 作废旧快照且不覆盖新文档", async () => {
  const h = await bootMain();
  h.receive({
    type: "loadDocument", requestID: "load-drain-a", documentID: "drain-a",
    revision: 0, text: "A\n",
  });
  const editor = h.editorHost().querySelector<HTMLElement>(".ProseMirror")!;
  editor.dispatchEvent(new h.dom.window.Event("compositionstart", { bubbles: true }));
  h.receive({
    type: "createSnapshot", requestID: "snapshot-drain-a", documentID: "drain-a",
    revision: 0,
  });
  h.receive({
    type: "loadDocument", requestID: "load-drain-b", documentID: "drain-b",
    revision: 0, text: "B\n",
  });
  await settle();

  expect(h.sent.some(message => message.type === "snapshotReady" &&
    message.requestID === "snapshot-drain-a")).toBe(false);
  expect(h.sent.find(message => message.type === "editorError" &&
    message.requestID === "snapshot-drain-a")).toMatchObject({
      code: "editor_not_ready",
      action: "retry",
    });
  expect(h.stateMessages().at(-1)?.state?.documentID).toBe("drain-b");
  expect(h.editorHost().textContent).toContain("B");
  expect(h.editorHost().textContent).not.toContain("A");
});

function expectedStats(raw: string): { characters: string; writingUnits: string } {
  const analysis = analyzeDocument({ raw, revision: 0 });
  return {
    characters: String(analysis.content.characters),
    writingUnits: String(analysis.content.writingUnits),
  };
}

afterEach(() => {
  for (const dom of openedDoms.splice(0)) dom.window.close();
  for (const [key, value] of savedGlobals) {
    Object.defineProperty(globalThis, key, { configurable: true, value });
  }
  Object.defineProperty(globalThis, "document", { configurable: true, value: originalDocument });
  Object.defineProperty(globalThis, "window", { configurable: true, value: originalWindow });
  vi.resetModules();
  const errors = jsdomErrors.splice(0);
  expect(errors).toEqual([]);
});

describe("main：真实 main/Bridge/runtime 面板集成", () => {
  it("草稿与含混原文拒绝快照，取消或源码修复后可恢复保存", async () => {
    const h = await bootMain();
    const original = "# 标题\n\n正文\n";
    h.receive({
      type: "loadDocument", requestID: "load-draft", documentID: "draft", revision: 0,
      text: original,
    });
    await settle();
    h.sourceMode().click();
    const draft = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
    draft.value = "# 标题\n\n未提交草稿\n";
    draft.dispatchEvent(new h.dom.window.Event("input", { bubbles: true }));
    h.receive({
      type: "createSnapshot", requestID: "snapshot-draft", documentID: "draft", revision: 0,
    });
    expect(h.sent.at(-1)).toMatchObject({
      type: "editorError", requestID: "snapshot-draft", code: "editor_not_ready",
    });
    h.sourceCancel().click();
    h.receive({
      type: "createSnapshot", requestID: "snapshot-after-cancel", documentID: "draft", revision: 0,
    });
    expect(h.sent.at(-1)).toMatchObject({
      type: "snapshotReady", requestID: "snapshot-after-cancel", text: original,
    });

    const malformed = "正文\n\n$$\n未闭合\n";
    h.receive({
      type: "loadDocument", requestID: "load-malformed", documentID: "malformed", revision: 0,
      text: malformed,
    });
    await settle();
    expect(h.editorHost().querySelector(".ProseMirror")).not.toBeNull();
    h.receive({
      type: "createSnapshot", requestID: "snapshot-malformed", documentID: "malformed", revision: 0,
    });
    expect(h.sent.at(-1)).toMatchObject({
      type: "editorError", requestID: "snapshot-malformed", code: "editor_not_ready",
    });
    h.sourceMode().click();
    const repair = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
    const repaired = `${malformed}$$\n`;
    repair.value = repaired;
    repair.dispatchEvent(new h.dom.window.Event("input", { bubbles: true }));
    h.sourceApply().click();
    expect(h.lastRevision()).toBe(1);
    h.receive({
      type: "createSnapshot", requestID: "snapshot-repaired", documentID: "malformed", revision: 1,
    });
    expect(h.sent.at(-1)).toMatchObject({
      type: "snapshotReady", requestID: "snapshot-repaired", revision: 1, text: repaired,
    });
  });

  it("源码模式只替换正文精确选中匹配，单次 revision 且 Undo/Redo 精确", async () => {
    const h = await bootMain();
    const raw = "<x>one one</x>\r\n";
    h.receive({ type: "loadDocument", requestID: "load", documentID: "doc", revision: 4, text: raw });
    await settle();
    h.sourceMode().click();
    h.searchButton().click();
    h.typeSearchQuery("one");
    await settle();
    h.searchMatches()[1]!.querySelector<HTMLButtonElement>("button")!.click();
    h.replacement().value = "$&-$1";
    h.replacement().dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
    h.replacement().focus();
    const before = h.stateMessages().length;
    h.replaceSelected().click();
    await settle();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea")!;
    expect(area.value).toBe("<x>one $&-$1</x>\n");
    expect(h.lastRevision()).toBe(5);
    expect(h.stateMessages()).toHaveLength(before + 1);
    expect(h.dom.window.document.activeElement).toBe(h.replacement());
    h.searchClose().click();
    h.receive({ type: "executeCommand", requestID: "undo", documentID: "doc", revision: 5, command: "undo" });
    await settle();
    expect(area.value).toBe(raw.replace("\r\n", "\n"));
    h.receive({ type: "executeCommand", requestID: "redo", documentID: "doc", revision: 6, command: "redo" });
    await settle();
    expect(area.value).toBe("<x>one $&-$1</x>\n");
  });

  it("全部替换为一个原子变更；PM 与 bare-CR 不开放替换", async () => {
    const h = await bootMain();
    h.receive({ type: "loadDocument", requestID: "load", documentID: "source", revision: 0, text: "<x>中 中</x>\n" });
    await settle();
    h.sourceMode().click();
    h.searchButton().click();
    h.typeSearchQuery("中");
    await settle();
    h.replacement().value = "👩‍💻";
    h.replacement().dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
    h.replaceAll().click();
    await settle();
    expect(h.editorHost().querySelector<HTMLTextAreaElement>("textarea")!.value).toBe("<x>👩‍💻 👩‍💻</x>\n");
    expect(h.lastRevision()).toBe(1);

    h.receive({ type: "loadDocument", requestID: "pm", documentID: "pm", revision: 0, text: "# Safe\n" });
    await settle();
    expect(h.dom.window.document.querySelector(".search-panel-replacement")).not.toBeNull();
    expect(h.replaceAll().disabled).toBe(true);
    h.receive({ type: "loadDocument", requestID: "cr", documentID: "cr", revision: 0, text: "a\rb" });
    await settle();
    expect(h.dom.window.document.querySelector(".search-panel-replacement")).not.toBeNull();
    expect(h.replaceAll().disabled).toBe(true);
  });
  it("点击第二个重复标题经真实 DOM/runtime 精确定位且不发 Bridge 消息", async () => {
    const h = await bootMain();
    const raw = "# 同名\n\n正文\n\n# 同名\n";
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-a", revision: 3, text: raw });
    await settle();
    const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
    const headings = editor.querySelectorAll("h1");
    expect(headings).toHaveLength(2);
    const before = h.sent.length;
    h.headingButtons()[1].click();
    expect(h.sent).toHaveLength(before);
    expect(h.dom.window.document.activeElement).toBe(editor);
    const selection = h.dom.window.getSelection();
    expect(headings[1].contains(selection?.anchorNode ?? null)).toBe(true);
    expect(h.stateMessages().at(-1)?.state).toMatchObject({
      documentID: "doc-a", revision: 3, dirty: false,
    });
  });

  it("source 模式按 BOM/混合 EOL 原文范围定位，不改变文本或消息", async () => {
    const h = await bootMain();
    const raw = "\uFEFF# 第一\r\n\n## 第二 👩‍💻\r\n";
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-src", revision: 1, text: raw });
    await settle();
    h.sourceMode().click();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
    const target = analyzeDocument({ raw, revision: 1 }).headings[1];
    const before = h.sent.length;
    h.headingButtons()[1].click();
    expect(area.selectionStart).toBe(raw.slice(0, target.start).replace(/\r\n?/g, "\n").length);
    expect(area.value).toBe(raw.replace(/\r\n?/g, "\n"));
    expect(h.sent).toHaveLength(before);
  });

  it("composition 中 pointerdown/click 拒绝导航并保留焦点选区内容与消息", async () => {
    const h = await bootMain();
    const raw = "<x>正文</x>\n\n# 标题\n";
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-src", revision: 0, text: raw });
    await settle();
    h.sourceMode().click();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
    area.focus();
    area.setSelectionRange(2, 4);
    area.dispatchEvent(new h.dom.window.Event("compositionstart"));
    const before = { value: area.value, start: area.selectionStart, end: area.selectionEnd, messages: h.sent.length };
    const button = h.headingButtons()[0];
    const pointer = new h.dom.window.MouseEvent("pointerdown", { bubbles: true, cancelable: true });
    expect(button.dispatchEvent(pointer)).toBe(false);
    button.click();
    expect(h.dom.window.document.activeElement).toBe(area);
    expect({ value: area.value, start: area.selectionStart, end: area.selectionEnd, messages: h.sent.length }).toEqual(before);
    expect(h.panel().querySelector(".analysis-panel-navigation-status")?.textContent).toContain("完成中文输入");
    const expanded = h.toggle().getAttribute("aria-expanded");
    const togglePointer = new h.dom.window.MouseEvent("pointerdown", { bubbles: true, cancelable: true });
    expect(h.toggle().dispatchEvent(togglePointer)).toBe(false);
    h.toggle().click();
    expect(h.toggle().getAttribute("aria-expanded")).toBe(expanded);
    expect(h.dom.window.document.activeElement).toBe(area);
    expect(h.sent).toHaveLength(before.messages);
    area.dispatchEvent(new h.dom.window.Event("compositionend"));
    h.toggle().click();
    expect(h.toggle().getAttribute("aria-expanded")).toBe("true");
  });

  it("跨文档旧按钮请求被拒绝，不改变新文档焦点选区或 Bridge 消息", async () => {
    const h = await bootMain();
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-a", revision: 4, text: "# A\n" });
    await settle();
    const oldButton = h.headingButtons()[0];
    h.receive({ type: "loadDocument", requestID: "r2", documentID: "doc-b", revision: 4, text: "# B\n" });
    await settle();
    const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
    editor.focus();
    const selection = h.dom.window.getSelection()?.getRangeAt(0).cloneRange();
    const before = h.sent.length;
    oldButton.click();
    expect(h.sent).toHaveLength(before);
    expect(h.dom.window.document.activeElement).toBe(editor);
    const after = h.dom.window.getSelection()?.getRangeAt(0);
    expect(after?.startContainer).toBe(selection?.startContainer);
    expect(after?.startOffset).toBe(selection?.startOffset);
  });

  it("同身份合法重复 load 后旧按钮请求被拒绝，新按钮仍可导航", async () => {
    const h = await bootMain();
    const raw = "# First\n\nBody.\n\n# Second\n";
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc", revision: 4, text: raw });
    await settle();
    const oldButton = h.headingButtons()[1];
    h.receive({ type: "loadDocument", requestID: "r2", documentID: "doc", revision: 4, text: raw });
    await settle();
    const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
    const first = editor.querySelector("h1")!;
    const before = h.dom.window.getSelection()?.getRangeAt(0).cloneRange();
    expect(first.contains(before?.startContainer ?? null)).toBe(true);
    const messages = h.sent.length;
    oldButton.click();
    const after = h.dom.window.getSelection()?.getRangeAt(0);
    expect(after?.startContainer).toBe(before?.startContainer);
    expect(after?.startOffset).toBe(before?.startOffset);
    expect(h.sent).toHaveLength(messages);
    // 新 epoch 的按钮在同一文档上仍可正常定位。
    const headings = editor.querySelectorAll("h1");
    h.headingButtons()[1].click();
    const moved = h.dom.window.getSelection();
    expect(headings[1].contains(moved?.anchorNode ?? null)).toBe(true);
    expect(h.sent).toHaveLength(messages);
  });

  it("被拒 load 不失效当前 epoch 的有效导航请求", async () => {
    const h = await bootMain();
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc", revision: 5, text: "# Original\n\n# Tail\n" });
    await settle();
    h.receive({ type: "loadDocument", requestID: "r2", documentID: "doc", revision: 4, text: "# Stale\n" });
    await settle();
    expect(h.sent.at(-1)?.code).toBe("stale_revision");
    const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
    const headings = editor.querySelectorAll("h1");
    const messages = h.sent.length;
    h.headingButtons()[1].click();
    expect(headings[1].contains(h.dom.window.getSelection()?.anchorNode ?? null)).toBe(true);
    expect(h.sent).toHaveLength(messages);
  });
  it("启动即 ready，加载文档后显示真实大纲与统计，编辑器位于稳定子宿主", async () => {
    const h = await bootMain();
    expect(h.sent[0]?.type).toBe("ready");
    const raw = "# 甲\n\n## 乙\n\nhello 世界123。\n";
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-a", revision: 5, text: raw });
    await settle();

    expect(h.stateMessages()).toHaveLength(1);
    expect(h.stateMessages()[0]?.requestID).toBe("r1");
    expect(h.panelHeadings()).toEqual(["甲", "乙"]);
    const expected = expectedStats(raw);
    expect(h.panelStat("字符数")).toBe(expected.characters);
    expect(h.panelStat("字数")).toBe(expected.writingUnits);

    const host = h.editorHost();
    expect(host.querySelector("#editor")).not.toBeNull();
    // 稳定工作区在面板之前：find-bar 与 editorHost 隔离，活编辑器不因
    // 分析/查找更新被重建/移动。
    const appChildren = Array.from(h.dom.window.document.querySelector("#app")!.children);
    expect(appChildren[0]).toBe(host.parentElement);
    expect(host.parentElement?.contains(h.findBar())).toBe(true);
    expect(appChildren[1]).toBe(h.panel());
    expect(host.querySelector("#editor")?.isConnected).toBe(true);

    // 面板刷新后焦点仍在编辑器上。
    h.receive({ type: "queryState", requestID: "q1" });
    await settle();
    expect(h.dom.window.document.activeElement?.id).toBe("editor");
  });

  it("结构化文档：真实 DOM 编辑经 runtime → stateChanged → 面板刷新", async () => {
    const h = await bootMain();
    h.receive({
      type: "loadDocument", requestID: "r1", documentID: "doc-a", revision: 0,
      text: "# 标题\n\n正文段落。\n",
    });
    await settle();
    expect(h.panelStat("字数")).toBe(expectedStats("# 标题\n\n正文段落。\n").writingUnits);

    const editor = h.editorHost().querySelector<HTMLElement>("#editor");
    if (!editor) throw new Error("Missing structured editor");
    const paragraph = editor.querySelector("p");
    if (!paragraph) throw new Error("Missing paragraph");
    // 通过真实 DOM 变更 + input 走 ProseMirror DOMObserver → session → runtime 监听 → Bridge。
    const textNode = paragraph.firstChild as Text; // PM 段落内唯一 #text 子节点
    textNode.appendData("追加的中文内容");
    editor.dispatchEvent(new h.dom.window.Event("input", { bubbles: true }));
    await settle(150);

    expect(h.stateMessages().length).toBeGreaterThan(1);
    const newText = "# 标题\n\n正文段落。追加的中文内容\n";
    expect(h.panelStat("字数")).toBe(expectedStats(newText).writingUnits);
    expect(h.lastRevision()).toBeGreaterThan(0);
  });

  it("source 模式：真实 input 编辑、Undo/Redo 命令后面板同步且无重复 Bridge 消息", async () => {
    const h = await bootMain();
    const original = "<custom-element>原文</custom-element>\r\n";
    h.receive({
      type: "loadDocument", requestID: "r1", documentID: "doc-src", revision: 2, text: original,
    });
    await settle();
    h.sourceMode().click();
    expect(h.panelStat("字符数")).toBe(expectedStats(original).characters);

    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor");
    if (!area) throw new Error("Expected source mode textarea");

    // 真实编辑：input 事件 → kernel → runtime → recordChange → stateChanged。
    area.value = "<custom-element>改后中文</custom-element>\r\n";
    area.dispatchEvent(new h.dom.window.Event("input"));
    h.sourceApply().click();
    await settle();
    const afterEdit = h.stateMessages().length;
    expect(afterEdit).toBe(2); // load + edit，各一条
    expect(h.panelStat("字数")).toBe(expectedStats("<custom-element>改后中文</custom-element>\r\n").writingUnits);

    // 原生 Undo：executingCommand 期间 runtime 回调被抑制，仅显式响应一条 stateChanged。
    const revisionBeforeUndo = h.lastRevision();
    h.receive({
      type: "executeCommand", requestID: "r2", documentID: "doc-src",
      revision: revisionBeforeUndo, command: "undo",
    });
    await settle();
    h.sourceMode().click();
    expect(h.stateMessages()).toHaveLength(afterEdit + 1);
    expect(h.panelStat("字数")).toBe(expectedStats(original).writingUnits);
    expect(h.lastRevision()).toBe(revisionBeforeUndo + 1);

    // Redo 后同样刷新。
    h.receive({
      type: "executeCommand", requestID: "r3", documentID: "doc-src",
      revision: h.lastRevision(), command: "redo",
    });
    await settle();
    expect(h.stateMessages()).toHaveLength(afterEdit + 2);
    expect(h.panelStat("字数")).toBe(expectedStats("<custom-element>改后中文</custom-element>\r\n").writingUnits);
  });

  it("markSaved 返回后面板刷新且只发一条 stateChanged；保存基线不改编辑内容", async () => {
    const h = await bootMain();
    const original = "<custom-element>原文</custom-element>\r\n";
    h.receive({
      type: "loadDocument", requestID: "r1", documentID: "doc-src", revision: 1,
      text: original,
    });
    await settle();
    h.sourceMode().click();

    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor");
    if (!area) throw new Error("Expected source mode textarea");
    // 真实编辑 → native 持久化该文本 → markSaved 回流。
    const edited = "<custom-element>已编辑中文</custom-element>\r\n";
    area.value = edited;
    area.dispatchEvent(new h.dom.window.Event("input"));
    h.sourceApply().click();
    await settle();
    expect(h.panelStat("字数")).toBe(expectedStats(edited).writingUnits);

    h.receive({
      type: "markSaved", requestID: "r2", documentID: "doc-src",
      revision: h.lastRevision(), text: edited,
    });
    await settle();
    h.sourceMode().click();
    // load + edit + markSaved 各一条：executingCommand 抑制了 runtime 回调重复上报。
    expect(h.stateMessages()).toHaveLength(3);
    expect(h.stateMessages().at(-1)?.state?.dirty).toBe(false);
    // 面板仍显示当前（已保存）文本统计。
    expect(h.panelStat("字数")).toBe(expectedStats(edited).writingUnits);
    expect(area.value.replace(/\r\n/g, "\n")).toBe(edited.replace(/\r\n/g, "\n"));
  });


  it("composition 期间保留旧稳定统计，compositionend 后按真实文本刷新", async () => {
    const h = await bootMain();
    h.receive({
      type: "loadDocument", requestID: "r1", documentID: "doc-src", revision: 0,
      text: "<x>正文</x>\n",
    });
    await settle();
    h.sourceMode().click();
    const stable = expectedStats("<x>正文</x>\n");
    expect(h.panelStat("字数")).toBe(stable.writingUnits);

    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor");
    if (!area) throw new Error("Expected source mode textarea");
    area.focus();
    area.setSelectionRange(1, 1);

    area.dispatchEvent(new h.dom.window.Event("compositionstart"));
    area.value = "<x>正文nihongo</x>\n"; // 拼音中间态
    area.setSelectionRange(4, 4); // 组合期间面板不得触碰选区
    area.dispatchEvent(new h.dom.window.Event("input"));
    await settle();
    // 组合期间：面板保持旧统计，焦点/选区不被面板触碰。
    expect(h.panelStat("字数")).toBe(stable.writingUnits);
    expect(h.dom.window.document.activeElement).toBe(area);
    expect(area.selectionStart).toBe(4);

    area.dispatchEvent(new h.dom.window.Event("compositionend"));
    h.sourceApply().click();
    await settle();
    expect(h.panelStat("字数")).toBe(expectedStats("<x>正文nihongo</x>\n").writingUnits);
    expect(h.dom.window.document.activeElement).toBe(area);
  });

  it("快速跨文档与同 revision 异 documentID：旧任务作废，旧结果不覆盖新文档", async () => {
    const h = await bootMain();
    const docA = "# 文档A\n\n苹果香蕉梨。\n";
    const docB = "# 文档B\n\napple banana。\n";
    // 同步连续 load：A 的分析计时器尚未触发即被 B 取消。
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-a", revision: 7, text: docA });
    h.receive({ type: "loadDocument", requestID: "r2", documentID: "doc-b", revision: 7, text: docB });
    await settle();

    expect(h.panelHeadings()).toEqual(["文档B"]);
    const expected = expectedStats(docB);
    expect(h.panelStat("字符数")).toBe(expected.characters);
    const bodyText = h.panel().textContent ?? "";
    expect(bodyText).not.toContain("文档A");
    expect(bodyText).not.toContain("苹果");
    expect(h.stateMessages().at(-1)?.state?.documentID).toBe("doc-b");
  });


  it("恶意标题不显示 HTML 标签，不执行 HTML", async () => {
    const h = await bootMain();
    h.receive({
      type: "loadDocument", requestID: "r1", documentID: "doc-x", revision: 0,
      text: '# <img src=x onerror="alert(1)">\n',
    });
    await settle();
    // HTML token 不执行也不显示：纯标签标题的显示文本为空。
    expect(h.panelHeadings()).toEqual([""]);
    expect(h.panel().querySelectorAll("img, script, iframe")).toHaveLength(0);
  });

  it("只读裸 CR 文档同样显示真实统计", async () => {
    const h = await bootMain();
    const raw = "# 标\r题\n";
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-cr", revision: 0, text: raw });
    await settle();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor");
    if (!area) throw new Error("Expected read-only runtime");
    expect(area.readOnly).toBe(true);
    expect(h.panelStat("字符数")).toBe(expectedStats(raw).characters);
  });


  it("收起/展开不发协议消息、不动焦点", async () => {
    const h = await bootMain();
    h.receive({
      type: "loadDocument", requestID: "r1", documentID: "doc-a", revision: 0,
      text: "# 甲\n",
    });
    await settle();
    const before = h.sent.length;
    expect(h.toggle().getAttribute("aria-expanded")).toBe("false");
    h.toggle().click();
    expect(h.toggle().getAttribute("aria-expanded")).toBe("true");
    expect(h.sent).toHaveLength(before);
    expect(h.dom.window.document.activeElement?.id).toBe("editor");
    h.toggle().click();
    expect(h.toggle().getAttribute("aria-expanded")).toBe("false");
    expect(h.sent).toHaveLength(before);
    expect(h.panelHeadings()).toEqual(["甲"]);
  });


  it("被拒的过期 revision load 保留当前有效大纲与统计", async () => {
    const h = await bootMain();
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc", revision: 5, text: "# Original\n" });
    await settle();
    expect(h.panelHeadings()).toEqual(["Original"]);
    h.receive({ type: "loadDocument", requestID: "r2", documentID: "doc", revision: 4, text: "# Stale\n" });
    await settle();
    expect(h.sent.at(-1)?.type).toBe("editorError");
    expect(h.sent.at(-1)?.code).toBe("stale_revision");
    expect(h.panelHeadings()).toEqual(["Original"]);
    expect(h.panelStat("字符数")).toBe(expectedStats("# Original\n").characters);
  });

  it("被拒的重复 requestID load 保留当前有效大纲与统计", async () => {
    const h = await bootMain();
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc", revision: 5, text: "# Original\n" });
    await settle();
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "other", revision: 0, text: "# Rejected\n" });
    await settle();
    expect(h.sent.at(-1)?.type).toBe("editorError");
    expect(h.sent.at(-1)?.code).toBe("request_conflict");
    expect(h.panelHeadings()).toEqual(["Original"]);
    expect(h.panelStat("字数")).toBe(expectedStats("# Original\n").writingUnits);
  });

  it("有效 load 的待执行分析不被紧随其后的拒绝请求取消", async () => {
    const h = await bootMain();
    // 同步连续两条：第一条已接受（分析计时器未触发），第二条被拒。
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc", revision: 5, text: "# Original\n" });
    h.receive({ type: "loadDocument", requestID: "r2", documentID: "doc", revision: 4, text: "# Stale\n" });
    await settle();
    expect(h.sent.at(-1)?.code).toBe("stale_revision");
    expect(h.panelHeadings()).toEqual(["Original"]);
    expect(h.panelStat("字符数")).toBe(expectedStats("# Original\n").characters);
    expect(h.editorHost().textContent).toContain("Original");
  });

  it("查找面板：查询/大小写/空查询/计数，零 Bridge 副作用", async () => {
    const h = await bootMain();
    const raw = "<x>foo Foo FOO bar</x>\n";
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-src", revision: 0, text: raw });
    await settle();
    h.sourceMode().click();

    expect(h.searchBody().hidden).toBe(true);
    h.searchButton().click();
    expect(h.searchBody().hidden).toBe(false);
    expect(h.dom.window.document.activeElement).toBe(h.searchQuery());

    // 空查询：清楚空态。
    expect(h.searchResultsText()).toContain("输入查询");

    h.typeSearchQuery("foo");
    await settle();
    expect(h.searchResultsText()).toContain("1 处匹配");
    expect(h.searchMatches()).toHaveLength(1);

    // 清空查询必须立即进入 idle，不能残留上次稳定结果。
    h.typeSearchQuery("");
    await settle();
    expect(h.searchMatches()).toHaveLength(0);
    expect(h.searchResultsText()).toContain("输入查询");

    h.typeSearchQuery("foo");
    await settle();

    // 大小写不敏感。
    h.searchCase().checked = false;
    h.searchCase().dispatchEvent(new h.dom.window.Event("change", { bubbles: true }));
    await settle();
    expect(h.searchResultsText()).toContain("3 处匹配");

    // 面板打开/查询/开关全程不产生任何协议消息。
    expect(h.sent.filter((m) => m.type !== "stateChanged")).toHaveLength(1); // ready
    expect(h.stateMessages()).toHaveLength(1); // 仅 load
  });

  it("查找面板：超过 100 处显式 truncated，不冒充精确总数", async () => {
    const h = await bootMain();
    const raw = `<x>${"ha ".repeat(150)}</x>\n`;
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-src", revision: 0, text: raw });
    await settle();
    h.sourceMode().click();
    h.searchButton().click();
    h.typeSearchQuery("ha");
    await settle(120);
    expect(h.searchResultsText()).toContain("匹配至少 100 处，仅显示前 100 处");
    expect(h.searchMatches()).toHaveLength(100);
    expect(h.searchResultsText()).toContain("结果基于 Markdown 原文");
    expect(h.searchResultsText()).toContain("未显示部分不参与循环");
  });

  it("源码查找支持 Enter/Shift-Enter、回绕与条目选择并保持查询焦点", async () => {
    const h = await bootMain();
    const raw = "<x>one one one</x>\r\n";
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "source", revision: 4, text: raw });
    await settle();
    h.sourceMode().click();
    h.searchButton().click();
    h.typeSearchQuery("one");
    await settle();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
    const input = h.searchQuery();
    const stateCount = h.stateMessages().length;

    const press = (shiftKey = false): void => {
      input.dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
        key: "Enter", shiftKey, bubbles: true, cancelable: true,
      }));
    };
    press();
    expect(area.value.slice(area.selectionStart, area.selectionEnd)).toBe("one");
    expect(area.selectionStart).toBe(area.value.indexOf("one"));
    expect(h.dom.window.document.activeElement).toBe(input);
    press();
    expect(area.selectionStart).toBe(area.value.indexOf("one", area.value.indexOf("one") + 1));
    press();
    press();
    expect(h.dom.window.document.querySelector(".search-panel-status")?.textContent).toContain("已回绕");
    press(true);
    expect(area.selectionStart).toBe(area.value.lastIndexOf("one"));

    const buttons = h.dom.window.document.querySelectorAll<HTMLButtonElement>(".search-panel-match-button");
    buttons[1]!.focus();
    buttons[1]!.click();
    expect(area.selectionStart).toBe(area.value.indexOf("one", area.value.indexOf("one") + 1));
    expect(h.dom.window.document.activeElement).toBe(buttons[1]);
    expect(h.stateMessages()).toHaveLength(stateCount);
    expect(h.lastRevision()).toBe(4);
  });

  it("bare-CR 保留原文定位，结构化模式提供可编辑内容定位", async () => {
    const readOnly = await bootMain();
    readOnly.receive({ type: "loadDocument", requestID: "r1", documentID: "ro", revision: 0, text: "one\rone" });
    await settle();
    readOnly.searchButton().click();
    readOnly.typeSearchQuery("one");
    await settle();
    readOnly.searchQuery().dispatchEvent(new readOnly.dom.window.KeyboardEvent("keydown", {
      key: "Enter", bubbles: true, cancelable: true,
    }));
    const area = readOnly.editorHost().querySelector<HTMLTextAreaElement>("textarea")!;
    expect(area.readOnly).toBe(true);
    expect([area.selectionStart, area.selectionEnd]).toEqual([0, 3]);

    const structured = await bootMain();
    structured.receive({ type: "loadDocument", requestID: "r2", documentID: "pm", revision: 0, text: "one one\n" });
    await settle();
    structured.searchButton().click();
    structured.typeSearchQuery("one");
    await settle();
    expect(structured.searchResultsText()).toContain("2 处匹配");
    expect(structured.searchResultsText()).toContain("可编辑内容");
    expect(structured.dom.window.document.querySelectorAll(".search-panel-match-button")).toHaveLength(2);
    expect(structured.dom.window.document.querySelector(".search-panel-navigation")).not.toBeNull();
  });

  it("旧结果按钮与 composition 导航请求均拒绝且不改变正文选区", async () => {
    const h = await bootMain();
    const raw = "<x>one one</x>\n";
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "source", revision: 0, text: raw });
    await settle();
    h.sourceMode().click();
    h.searchButton().click();
    h.typeSearchQuery("one");
    await settle();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea")!;
    const oldButton = h.dom.window.document.querySelector<HTMLButtonElement>(".search-panel-match-button")!;
    area.setSelectionRange(1, 2);
    area.value = "<x>two two</x>\n";
    const staleSelection = [area.selectionStart, area.selectionEnd];
    oldButton.click();
    expect([area.selectionStart, area.selectionEnd]).toEqual(staleSelection);

    area.value = raw;
    area.setSelectionRange(2, 3);
    area.dispatchEvent(new h.dom.window.Event("compositionstart"));
    h.searchQuery().focus();
    const event = new h.dom.window.KeyboardEvent("keydown", {
      key: "Enter", bubbles: true, cancelable: true,
    });
    Object.defineProperty(event, "isComposing", { value: true });
    h.searchQuery().dispatchEvent(event);
    expect([area.selectionStart, area.selectionEnd]).toEqual([2, 3]);
    expect(h.dom.window.document.activeElement).toBe(h.searchQuery());
  });

  it("重复 load 更新 epoch 后旧上一/下一按钮失效", async () => {
    const h = await bootMain();
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "same", revision: 2, text: "<x>one one</x>\n" });
    await settle();
    h.sourceMode().click();
    h.searchButton().click();
    h.typeSearchQuery("one");
    await settle();
    const oldNext = h.dom.window.document.querySelector<HTMLButtonElement>(".search-panel-next")!;

    h.receive({ type: "loadDocument", requestID: "r2", documentID: "same", revision: 2, text: "<x>one one</x>\n" });
    await settle();
    h.sourceMode().click();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea")!;
    area.setSelectionRange(1, 3);
    oldNext.click();
    expect([area.selectionStart, area.selectionEnd]).toEqual([1, 3]);
    expect(h.dom.window.document.querySelector(".search-panel-status")?.textContent).toContain("过期");
  });

  it("导航不清除正文 past/future，关闭查找后 Undo/Redo 仍正常", async () => {
    const h = await bootMain();
    const original = "<x>one original</x>\n";
    const edited = "<x>one edited</x>\n";
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "history", revision: 0, text: original });
    await settle();
    h.sourceMode().click();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea")!;
    area.value = edited;
    area.dispatchEvent(new h.dom.window.Event("input", { bubbles: true }));
    h.sourceApply().click();
    await settle();
    area.focus();
    h.receive({
      type: "executeCommand", requestID: "undo", documentID: "history",
      revision: h.lastRevision(), command: "undo",
    });
    await settle();
    expect(area.value).toBe(original);

    h.searchButton().click();
    h.typeSearchQuery("one");
    await settle();
    h.searchQuery().dispatchEvent(new h.dom.window.KeyboardEvent("keydown", {
      key: "Enter", bubbles: true, cancelable: true,
    }));
    const revisionAfterNavigation = h.lastRevision();
    expect(area.value.slice(area.selectionStart, area.selectionEnd)).toBe("one");
    h.searchClose().click();
    h.receive({
      type: "executeCommand", requestID: "redo", documentID: "history",
      revision: revisionAfterNavigation, command: "redo",
    });
    await settle();
    expect(area.value).toBe(edited);
  });

  it("查找面板：编辑/Undo/Redo 后按最新 stateChanged 重算", async () => {
    const h = await bootMain();
    const original = "<x>foo foo</x>\r\n";
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-src", revision: 2, text: original });
    await settle();
    h.sourceMode().click();
    h.searchButton().click();
    h.typeSearchQuery("foo");
    await settle();
    expect(h.searchResultsText()).toContain("2 处匹配");

    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
    area.value = "<x>foo bar</x>\r\n";
    area.dispatchEvent(new h.dom.window.Event("input"));
    h.sourceApply().click();
    await settle();
    expect(h.searchResultsText()).toContain("1 处匹配");

    // 原生文档命令只应在正文真实拥有焦点时操作正文历史。
    area.focus();
    h.receive({
      type: "executeCommand", requestID: "r2", documentID: "doc-src",
      revision: h.lastRevision(), command: "undo",
    });
    await settle();
    expect(h.searchResultsText()).toContain("2 处匹配");

    h.receive({
      type: "executeCommand", requestID: "r3", documentID: "doc-src",
      revision: h.lastRevision(), command: "redo",
    });
    await settle();
    expect(h.searchResultsText()).toContain("1 处匹配");
  });

  it("查找输入持焦时拒绝文档 Undo/Redo，并保留正文历史与 future", async () => {
    const h = await bootMain();
    const original = "<x>original</x>\n";
    const edited = "<x>edited</x>\n";
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-src", revision: 0, text: original });
    await settle();
    h.sourceMode().click();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
    area.value = edited;
    area.dispatchEvent(new h.dom.window.Event("input", { bubbles: true }));
    h.sourceApply().click();
    await settle();

    h.searchButton().click();
    h.typeSearchQuery("edited");
    await settle();
    area.setSelectionRange(3, 8);
    const revision = h.lastRevision();
    const stateCount = h.stateMessages().length;
    const stateBefore = h.stateMessages().at(-1)?.state;
    expect(h.dom.window.document.activeElement).toBe(h.searchQuery());

    h.receive({
      type: "executeCommand", requestID: "blocked-undo", documentID: "doc-src",
      revision, command: "undo",
    });
    expect(h.sent.at(-1)).toMatchObject({
      type: "editorError", requestID: "blocked-undo", code: "command_rejected",
      documentID: "doc-src", revision,
    });
    expect(area.value).toBe(edited);
    expect([area.selectionStart, area.selectionEnd]).toEqual([3, 8]);
    expect(h.stateMessages()).toHaveLength(stateCount);
    expect(h.stateMessages().at(-1)?.state).toEqual(stateBefore);
    expect(h.dom.window.document.activeElement).toBe(h.searchQuery());

    area.focus();
    h.receive({
      type: "executeCommand", requestID: "real-undo", documentID: "doc-src",
      revision, command: "undo",
    });
    await settle();
    expect(area.value).toBe(original);
    const undoneRevision = h.lastRevision();

    h.searchQuery().focus();
    h.receive({
      type: "executeCommand", requestID: "blocked-redo", documentID: "doc-src",
      revision: undoneRevision, command: "redo",
    });
    expect(h.sent.at(-1)).toMatchObject({
      type: "editorError", requestID: "blocked-redo", code: "command_rejected",
      documentID: "doc-src", revision: undoneRevision,
    });
    expect(area.value).toBe(original);
    expect(h.lastRevision()).toBe(undoneRevision);

    area.focus();
    h.receive({
      type: "executeCommand", requestID: "real-redo", documentID: "doc-src",
      revision: undoneRevision, command: "redo",
    });
    await settle();
    expect(area.value).toBe(edited);
  });

  it("查询 composition 中大纲导航不夺焦点，收口后仍可正常导航", async () => {
    const h = await bootMain();
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc", revision: 0, text: "# First\n\n# Second\n" });
    await settle();
    h.searchButton().click();
    const input = h.searchQuery();
    input.dispatchEvent(new h.dom.window.Event("compositionstart"));
    input.value = "pinyin";
    input.setSelectionRange(1, 4);
    input.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true, isComposing: true }));
    const messages = h.sent.length;
    const documentText = h.editorHost().textContent;

    const button = h.headingButtons()[1];
    button.dispatchEvent(new h.dom.window.MouseEvent("pointerdown", { bubbles: true, cancelable: true }));
    button.click();
    expect(h.dom.window.document.activeElement).toBe(input);
    expect(input.value).toBe("pinyin");
    expect([input.selectionStart, input.selectionEnd]).toEqual([1, 4]);
    expect(h.editorHost().textContent).toBe(documentText);
    expect(h.sent).toHaveLength(messages);
    expect(h.panel().querySelector(".analysis-panel-navigation-status")?.textContent)
      .toContain("完成查找输入");

    input.dispatchEvent(new h.dom.window.Event("compositionend"));
    button.click();
    const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
    const headings = editor.querySelectorAll("h1");
    expect(h.dom.window.document.activeElement).toBe(editor);
    expect(headings[1].contains(h.dom.window.getSelection()?.anchorNode ?? null)).toBe(true);
    expect(h.sent).toHaveLength(messages);
  });

  it("查找面板：接受 load 清旧结果与绑定，被拒 load 完全保留查找状态", async () => {
    const h = await bootMain();
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-a", revision: 5, text: "<x>needle needle</x>\n" });
    h.sourceMode().click();
    await settle();
    h.searchButton().click();
    h.typeSearchQuery("needle");
    await settle();
    expect(h.searchResultsText()).toContain("2 处匹配");

    // 被拒（过期 revision）load：查询、开关与结果原样保留。
    h.receive({ type: "loadDocument", requestID: "r2", documentID: "doc-a", revision: 4, text: "<x>other</x>\n" });
    await settle();
    expect(h.sent.at(-1)?.code).toBe("stale_revision");
    expect(h.searchQuery().value).toBe("needle");
    expect(h.searchResultsText()).toContain("2 处匹配");
    expect(h.searchBody().hidden).toBe(false);

    // 接受的新 load：结果与绑定立即清空，查询/大小写回默认，开关保留。
    h.receive({ type: "loadDocument", requestID: "r3", documentID: "doc-b", revision: 0, text: "# 文档B\n" });
    await settle();
    expect(h.searchBody().hidden).toBe(false);
    expect(h.searchQuery().value).toBe("");
    expect(h.searchCase().checked).toBe(true);
    expect(h.searchResultsText()).toContain("输入查询");
    expect(h.searchResultsText()).not.toContain("needle");
  });

  it("查找面板：查询组合中跨 load 保留候选焦点，收口后安全重置", async () => {
    const h = await bootMain();
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-a", revision: 0, text: "<x>foo</x>\n" });
    await settle();
    h.searchButton().click();
    h.typeSearchQuery("foo");
    await settle();

    const input = h.searchQuery();
    input.focus();
    input.dispatchEvent(new h.dom.window.Event("compositionstart"));
    input.value = "候选草稿";
    h.receive({ type: "loadDocument", requestID: "r2", documentID: "doc-b", revision: 0, text: "<x>bar</x>\n" });
    await settle();

    expect(h.dom.window.document.activeElement).toBe(input);
    expect(input.value).toBe("候选草稿");
    expect(h.searchResultsText()).toContain("输入查询");
    expect(h.searchResultsText()).not.toContain("foo");

    input.dispatchEvent(new h.dom.window.Event("compositionend"));
    await settle();
    expect(input.value).toBe("");
    expect(h.searchResultsText()).toContain("输入查询");
  });

  it.each([
    ["readonly", "a\rb"],
    ["ProseMirror", "# New document\n"],
  ])("查找面板：replacement 组合跨 load 到 %s 时保留活候选并在收口后清理", async (_mode, text) => {
    const h = await bootMain();
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-a", revision: 0, text: "<x>a</x>\n" });
    await settle();
    h.sourceMode().click();
    h.searchButton().click();
    h.typeSearchQuery("a");
    await settle();

    const input = h.replacement();
    input.focus();
    input.dispatchEvent(new h.dom.window.Event("compositionstart"));
    input.value = "pinyin";
    input.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true, isComposing: true }));
    h.receive({ type: "loadDocument", requestID: "r2", documentID: "doc-b", revision: 0, text });
    await settle();

    expect(input.isConnected).toBe(true);
    expect(h.dom.window.document.activeElement).toBe(input);
    expect(input.value).toBe("pinyin");

    input.dispatchEvent(new h.dom.window.Event("compositionend"));
    input.value = "late final input";
    input.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true }));
    await settle();
    expect(input.value).toBe("");
    expect(input.isConnected).toBe(true);
    expect(h.replaceAll().disabled).toBe(true);
  });

  it("查找面板：快速跨文档同 revision 旧查找任务作废，不覆盖新文档", async () => {
    const h = await bootMain();
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-a", revision: 7, text: "<x>apple apple</x>\n" });
    h.searchButton().click();
    h.typeSearchQuery("apple");
    // 同 revision 异 documentID：立即 load 新文档，旧任务计时器被取消。
    h.receive({ type: "loadDocument", requestID: "r2", documentID: "doc-b", revision: 7, text: "<x>banana</x>\n" });
    await settle();
    expect(h.searchQuery().value).toBe("");
    expect(h.searchResultsText()).toContain("输入查询");
    expect(h.searchResultsText()).not.toContain("apple");
  });

  it("查找面板：source runtime composition 期间保留旧结果，收口后重算", async () => {
    const h = await bootMain();
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-src", revision: 0, text: "<x>foo</x>\n" });
    await settle();
    h.sourceMode().click();
    h.searchButton().click();
    h.typeSearchQuery("foo");
    await settle();
    expect(h.searchResultsText()).toContain("1 处匹配");

    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
    area.focus();
    area.dispatchEvent(new h.dom.window.Event("compositionstart"));
    area.value = "<x>foo foo</x>\n"; // 组合中间态编辑
    area.dispatchEvent(new h.dom.window.Event("input"));
    await settle();
    // composition 中：保留上一份稳定结果，不用组合中间文本重搜。
    expect(h.searchResultsText()).toContain("1 处匹配");

    area.dispatchEvent(new h.dom.window.Event("compositionend"));
    h.sourceApply().click();
    await settle();
    // 源码草稿显式提交后的真实 stateChanged 才重算。
    expect(h.searchResultsText()).toContain("2 处匹配");
  });

  it("查找面板：查询框自身 composition 不用半拼音重搜", async () => {
    const h = await bootMain();
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-src", revision: 0, text: "<x>zhong 文</x>\n" });
    h.sourceMode().click();
    await settle();
    h.searchButton().click();
    h.typeSearchQuery("文");
    await settle();
    expect(h.searchResultsText()).toContain("1 处匹配");

    const input = h.searchQuery();
    input.dispatchEvent(new h.dom.window.Event("compositionstart"));
    input.value = "zhōng";
    input.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true, isComposing: true }));
    await settle();
    expect(h.searchResultsText()).toContain("1 处匹配"); // 保留旧稳定结果

    input.dispatchEvent(new h.dom.window.Event("compositionend"));
    await settle();
    expect(h.searchResultsText()).toContain("0 处匹配");
  });

  it("查找面板：已排队查询遇到 query composition 时不读取半成品", async () => {
    const h = await bootMain();
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-src", revision: 0, text: "<x>foo foo bar</x>\n" });
    h.sourceMode().click();
    await settle();
    h.searchButton().click();
    h.typeSearchQuery("foo");
    await settle();
    expect(h.searchMatches()).toHaveLength(2);

    h.typeSearchQuery("bar");
    h.searchQuery().dispatchEvent(new h.dom.window.Event("compositionstart"));
    h.searchQuery().value = "pinyin";
    h.searchQuery().dispatchEvent(
      new h.dom.window.InputEvent("input", { bubbles: true, isComposing: true }),
    );
    await settle();
    expect(h.searchMatches()).toHaveLength(2);
  });

  it("查找面板：query composition 中拒绝关闭和大小写变更", async () => {
    const h = await bootMain();
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-src", revision: 0, text: "<x>foo foo</x>\n" });
    h.sourceMode().click();
    await settle();
    h.searchButton().click();
    h.typeSearchQuery("foo");
    await settle();
    const input = h.searchQuery();
    input.focus();
    input.dispatchEvent(new h.dom.window.Event("compositionstart"));

    const pointer = new h.dom.window.MouseEvent("pointerdown", {
      bubbles: true, cancelable: true,
    });
    expect(h.searchClose().dispatchEvent(pointer)).toBe(false);
    h.searchClose().click();
    expect(h.searchBody().hidden).toBe(false);
    expect(h.dom.window.document.activeElement).toBe(input);

    h.searchCase().checked = false;
    h.searchCase().dispatchEvent(new h.dom.window.Event("change", { bubbles: true }));
    expect(h.searchCase().checked).toBe(true);
    expect(h.searchMatches()).toHaveLength(2);
  });

  it("查找面板：作者样式不覆盖 hidden 属性", async () => {
    const h = await bootMain();
    const style = h.dom.window.document.createElement("style");
    style.textContent = readFileSync(new URL("./style.css", import.meta.url), "utf8");
    h.dom.window.document.head.append(style);
    expect(h.searchBody().hidden).toBe(true);
    expect(h.dom.window.getComputedStyle(h.searchBody()).display).toBe("none");
  });

  it("查找面板：Esc 关闭并回焦点正文；面板动作不改正文/历史/revision", async () => {
    const h = await bootMain();
    const original = "<x>foo</x>\r\n";
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-src", revision: 3, text: original });
    await settle();
    h.sourceMode().click();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;

    h.searchButton().click();
    h.typeSearchQuery("foo");
    h.searchCase().checked = false;
    h.searchCase().dispatchEvent(new h.dom.window.Event("change", { bubbles: true }));
    await settle();

    // 正文、dirty/revision 基线均未被面板动作触碰。
    expect(area.value.replace(/\r\n/g, "\n")).toBe(original.replace(/\r\n/g, "\n"));
    const revisionBefore = h.lastRevision();
    const messages = h.stateMessages().length;

    const esc = new h.dom.window.KeyboardEvent("keydown", {
      key: "Escape", bubbles: true, cancelable: true,
    });
    h.searchQuery().dispatchEvent(esc);
    expect(h.searchBody().hidden).toBe(true);
    expect(h.dom.window.document.activeElement).toBe(area);
    expect(h.lastRevision()).toBe(revisionBefore);
    expect(h.stateMessages()).toHaveLength(messages);

    // 编辑历史仍可用：编辑后 undo 回到 load 基线。
    area.value = "<x>foo edited</x>\r\n";
    area.dispatchEvent(new h.dom.window.Event("input"));
    h.sourceApply().click();
    await settle();
    h.receive({
      type: "executeCommand", requestID: "r2", documentID: "doc-src",
      revision: h.lastRevision(), command: "undo",
    });
    await settle();
    expect(area.value.replace(/\r\n/g, "\n")).toBe(original.replace(/\r\n/g, "\n"));
  });

  it("查找面板：后台刷新不打断编辑器焦点与选区", async () => {
    const h = await bootMain();
    const original = "<x>foo foo</x>\r\n";
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-src", revision: 1, text: original });
    await settle();
    h.sourceMode().click();
    h.searchButton().click();
    h.typeSearchQuery("foo");
    await settle();

    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
    area.focus();
    area.setSelectionRange(6, 9);
    // markSaved 产生真实 stateChanged → 查找刷新，但不改文本。
    h.receive({
      type: "markSaved", requestID: "r2", documentID: "doc-src",
      revision: h.lastRevision(), text: original,
    });
    await settle();
    expect(h.dom.window.document.activeElement).toBe(area);
    expect(area.selectionStart).toBe(6);
    expect(area.selectionEnd).toBe(9);
    expect(h.searchResultsText()).toContain("2 处匹配");
  });

  it("查找面板：编辑器 composition 中入口被拒且不夺焦点", async () => {
    const h = await bootMain();
    h.receive({ type: "loadDocument", requestID: "r1", documentID: "doc-src", revision: 0, text: "<x>正文</x>\n" });
    await settle();
    h.sourceMode().click();
    const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
    area.focus();
    area.setSelectionRange(2, 4);
    area.dispatchEvent(new h.dom.window.Event("compositionstart"));

    const pointer = new h.dom.window.MouseEvent("pointerdown", { bubbles: true, cancelable: true });
    expect(h.searchButton().dispatchEvent(pointer)).toBe(false);
    h.searchButton().click();
    expect(h.searchBody().hidden).toBe(true);
    expect(h.dom.window.document.activeElement).toBe(area);
    expect(area.selectionStart).toBe(2);
    expect(area.selectionEnd).toBe(4);
    expect(
      h.dom.window.document.querySelector(".search-panel-status")?.textContent,
    ).toContain("完成中文输入");
  });

  it("查找面板：结构化（PM）文档同样可查，composition 中保留旧结果", async () => {
    const h = await bootMain();
    h.receive({
      type: "loadDocument", requestID: "r1", documentID: "doc-pm", revision: 0,
      text: "# 标题\n\n正文段落。\n",
    });
    await settle();
    const editor = h.editorHost().querySelector<HTMLElement>("#editor")!;
    h.searchButton().click();
    h.typeSearchQuery("正文");
    await settle();
    expect(h.searchResultsText()).toContain("1 处匹配");

    // PM composition：真实 DOM 编辑 + input，session 汇报组合前文档，
    // 查找调度在 composition 中保留旧结果。
    editor.dispatchEvent(new h.dom.window.Event("compositionstart", { bubbles: true }));
    const paragraph = editor.querySelector("p")!;
    (paragraph.firstChild as Text).appendData("追加");
    editor.dispatchEvent(new h.dom.window.Event("input", { bubbles: true }));
    await settle(150);
    expect(h.searchResultsText()).toContain("1 处匹配");
  });
});

it("标题元数据绑定当前文档，工具与文件名同行且不改变正文", async () => {
  const h = await bootMain();
  const raw = "# 正文标题\r\n\r\n内容\r\n";
  h.receive({ type: "loadDocument", requestID: "title-load", documentID: "title-doc", revision: 0, text: raw });
  h.receive({ type: "setDocumentTitle", requestID: "wrong-title", documentID: "old-doc", revision: 0, loadRequestID: "title-load", title: "迟到.md" });
  expect(h.sent.at(-1)?.type).toBe("editorError");
  h.receive({ type: "setDocumentTitle", requestID: "current-title", documentID: "title-doc", revision: 0, loadRequestID: "title-load", title: "真实文件.md" });
  expect(h.sent.at(-1)).toMatchObject({ type: "presentationApplied", requestID: "current-title", outcome: "applied" });
  h.receive({ type: "setDocumentTitle", requestID: "old-title", documentID: "title-doc", revision: 0, loadRequestID: "old-load", title: "旧文件.md" });
  expect(h.sent.at(-1)?.type).toBe("editorError");
  const title = h.dom.window.document.querySelector(".editor-document-title")!;
  expect(title.textContent).toBe("真实文件.md");
  expect(title.parentElement).toBe(h.dom.window.document.querySelector(".editor-corner-tools")!.parentElement);
  expect(h.editorHost().textContent).toContain("正文标题");
  h.receive({ type: "createSnapshot", requestID: "title-snapshot", documentID: "title-doc", revision: 0 });
  await settle();
  expect(h.sent.find(message => message.requestID === "title-snapshot")).toMatchObject({ text: raw, revision: 0 });
});

it("原始UTF16位置准确定位重复内容，旧绑定拒绝，语法位置显式选择源码", async () => {
  const h = await bootMain();
  const raw = "# 标题\r\n\r\n相同 **相同** 末尾\r\n";
  h.receive({ type: "loadDocument", requestID: "loc-load", documentID: "loc", revision: 0, text: raw });
  const from = raw.lastIndexOf("相同");
  let request = 0;
  const reveal = (documentID: string, revision: number, start: number, end: number, loadRequestID = "loc-load") => {
    h.receive({ type: "revealRange", requestID: `reveal-${++request}`, documentID, revision, loadRequestID,
      selectionAnchor: start, selectionHead: end });
    return h.sent.at(-1);
  };
  expect(reveal("old", 0, from, from + 2)?.type).toBe("editorError");
  expect(reveal("loc", 1, from, from + 2)?.type).toBe("editorError");
  expect(reveal("loc", 0, -1, 0)?.type).toBe("editorError");
  expect(reveal("loc", 0, 0, raw.length + 1)?.type).toBe("editorError");
  expect(reveal("loc", 0, from, from + 2, "old-load")?.type).toBe("editorError");
  expect(reveal("loc", 0, from, from + 2)).toMatchObject({ type: "presentationApplied", outcome: "applied" });
  expect(h.dom.window.getSelection()?.toString()).toBe("相同");
  const syntax = raw.indexOf("**");
  expect(reveal("loc", 0, syntax, syntax + 2)).toMatchObject({ type: "presentationApplied", outcome: "sourceChoice" });
  const choice = h.dom.window.document.querySelector<HTMLButtonElement>(".sidebar-source-location")!;
  expect(choice).not.toBeNull();
  choice.click();
  expect(h.editorHost().querySelector("textarea")).not.toBeNull();
  h.receive({ type: "createSnapshot", requestID: "loc-snapshot", documentID: "loc", revision: 0 });
  await settle();
  expect(h.sent.find(message => message.requestID === "loc-snapshot")).toMatchObject({ text: raw, revision: 0 });
});

it("侧栏选目录前草稿须明确选择，返回保留内容且不发Native请求", async () => {
  const h = await bootMain();
  const sidebar: Array<Record<string, unknown>> = [];
  const w = h.dom.window as unknown as Window;
  w.webkit!.messageHandlers!.darterSidebar = { postMessage: text => { sidebar.push(JSON.parse(text)); } };
  h.receive({ type: "loadDocument", requestID: "draft-side-load", documentID: "draft-side", revision: 0, text: "原文\n" });
  const ready = sidebar.at(-1)!;
  w.darterSidebar.receive(JSON.stringify({ kind: "ready", requestID: ready.requestID, documentID: "draft-side", contextID: "ctx" }));
  h.receive({ type: "executeCommand", requestID: "draft-side-source", documentID: "draft-side", revision: 0, command: "sourceMode" });
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.value = "未提交草稿\n";
  area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true, inputType: "insertText", data: "草稿" }));
  const folder = h.dom.window.document.querySelector<HTMLButtonElement>(".sidebar-folder-button")!;
  folder.click();
  const review = h.dom.window.document.querySelector(".sidebar-navigation-review")!;
  expect(review).not.toBeNull();
  expect(sidebar.filter(message => message.action === "chooseFolder")).toHaveLength(0);
  Array.from(review.querySelectorAll("button")).find(button => button.textContent === "返回编辑")!.click();
  expect(area.value).toBe("未提交草稿\n");
  expect(h.lastRevision()).toBe(0);
  folder.click();
  Array.from(h.dom.window.document.querySelectorAll<HTMLButtonElement>(".sidebar-navigation-review button"))
    .find(button => button.textContent === "提交源码并继续")!.click();
  expect(sidebar.filter(message => message.action === "chooseFolder")).toHaveLength(1);
  h.receive({ type: "createSnapshot", requestID: "draft-side-snap", documentID: "draft-side", revision: 1 });
  await settle();
  expect(h.sent.find(message => message.requestID === "draft-side-snap")).toMatchObject({ text: "未提交草稿\n", revision: 1 });
});

it("侧栏输入持焦和composition时原生Undo与模式命令不越过输入框", async () => {
  const h = await bootMain();
  h.receive({ type: "loadDocument", requestID: "side-focus-load", documentID: "side-focus", revision: 0, text: "原文\n" });
  h.sourceMode().click();
  const area = h.editorHost().querySelector<HTMLTextAreaElement>("textarea#editor")!;
  area.value = "当前原文\n";
  area.dispatchEvent(new h.dom.window.InputEvent("input", { bubbles: true, inputType: "insertText", data: "当前" }));
  h.sourceApply().click();
  const query = h.dom.window.document.querySelector<HTMLInputElement>(".sidebar-outline-query")!;
  query.hidden = false;
  query.focus();
  const revision = h.lastRevision();
  h.receive({ type: "executeCommand", requestID: "side-focus-undo", documentID: "side-focus", revision, command: "undo" });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  query.dispatchEvent(new h.dom.window.CompositionEvent("compositionstart", { bubbles: true }));
  h.receive({ type: "executeCommand", requestID: "side-focus-mode", documentID: "side-focus", revision, command: "visualMode" });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  query.dispatchEvent(new h.dom.window.CompositionEvent("compositionend", { bubbles: true }));
  h.receive({ type: "createSnapshot", requestID: "side-focus-snap", documentID: "side-focus", revision });
  await settle();
  expect(h.sent.find(message => message.requestID === "side-focus-snap")).toMatchObject({ text: "当前原文\n", revision });
});

it("代码语言查询组合输入阻断原生模式/历史命令，稳定后恢复且不写入查询", async () => {
  const h = await bootMain();
  const raw = "```js\nx\n```";
  h.receive({ type: "loadDocument", requestID: "code-query-load", documentID: "code-query", revision: 0, text: raw });
  const input = h.editorHost().querySelector<HTMLInputElement>('[role=combobox]')!;
  input.focus(); input.value = 'py'; input.dispatchEvent(new h.dom.window.CompositionEvent('compositionstart', { bubbles: true }));
  h.receive({ type: "queryState", requestID: "code-query-busy" });
  expect(h.sent.at(-1)).toMatchObject({ state: { availableCommands: [] } });
  h.receive({ type: "executeCommand", requestID: "code-query-mode", documentID: "code-query", revision: 0, command: "sourceMode" });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  expect(input.isConnected).toBe(true); expect(h.dom.window.document.activeElement).toBe(input);
  input.dispatchEvent(new h.dom.window.CompositionEvent('compositionend', { bubbles: true }));
  h.receive({ type: "executeCommand", requestID: "code-query-settling", documentID: "code-query", revision: 0, command: "sourceMode" });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  await new Promise(resolve => setTimeout(resolve, 130));
  h.receive({ type: "createSnapshot", requestID: "code-query-clean", documentID: "code-query", revision: 0 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: raw, revision: 0 });
  h.receive({ type: "executeCommand", requestID: "code-query-finished", documentID: "code-query", revision: 0, command: "sourceMode" });
  expect(h.sent.at(-1)).toMatchObject({ type: "stateChanged", state: { revision: 0 } });
});

it("语言搜索普通焦点不把原生Undo转发给正文历史", async () => {
  const h = await bootMain();
  h.receive({ type: "loadDocument", requestID: "query-focus-load", documentID: "query-focus", revision: 0, text: "```js\nx\n```" });
  const select = h.editorHost().querySelector<HTMLSelectElement>('select.inkora-code-language')!;
  select.value = 'python'; select.dispatchEvent(new h.dom.window.Event('change', { bubbles: true }));
  const input = h.editorHost().querySelector<HTMLInputElement>('[role=combobox]')!; input.focus();
  h.receive({ type: "executeCommand", requestID: "query-focus-undo", documentID: "query-focus", revision: 1, command: "undo" });
  expect(h.sent.at(-1)).toMatchObject({ type: "editorError", code: "command_rejected" });
  h.receive({ type: "createSnapshot", requestID: "query-focus-snapshot", documentID: "query-focus", revision: 1 });
  expect(h.sent.at(-1)).toMatchObject({ type: "snapshotReady", text: "```python\nx\n```", revision: 1 });
});
