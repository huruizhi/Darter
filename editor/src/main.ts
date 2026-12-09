import {
  BRIDGE_PROTOCOL_VERSION,
  commandBindsSelection,
  decodeNativeCommand,
  EditorProtocolSession,
  encodeEditorMessage,
  isHeadingStepCommand,
  isListFormatCommand,
  isSourceBlockFormatCommand,
  isVisualFormatCommand,
  isTableEditorCommand,
  recoveryActionFor,
  type EditorMessage,
  type EditorState,
  type SourceDraftCommandBinding,
  type EditorCommand,
  type EditorViewMode,
  type NativeCommand,
  type VisualFormatCommand,
} from "./bridge";
import {
  createEditorRuntime,
  type ClipboardLinkPrefill,
  type EditorRuntime,
  type EditorRuntimeStatus,
  type RuntimeChangeKind,
} from "./editor-runtime";
import { isSourceDraftInlineCommand, sourceDraftInlineCommands, type SourceDraftInlineCommand } from "./source-draft-inline";
import type { LinkAttrs } from "./inline-formatting";
import type { TableInsertionAuthorization } from "./table-size-dialog";
import { requiresTableAuthorization } from "./table-commands";
import { confirmedSavedImageOwners } from "./source-authority";
import { DocumentAnalysisPanel } from "./document-analysis-panel";
import { SidebarConnection } from "./sidebar-connection";
import { sameSearchResult } from "./visual-search";
import {
  SEARCH_MAX_RESULTS,
  SearchPanel,
  type SearchNavigationOutcome,
  type SearchNavigationRequest,
  type SearchPanelState,
  type SearchReplacementOutcome,
  type SearchReplacementRequest,
} from "./search-panel";
import {
  findSourceMatch,
  planSourceReplaceAll,
  planSourceReplacement,
  searchSource,
  type DirectedSelection,
  type SearchDirection,
  type SourceSearchResult,
} from "./source-search";
import "./style.css";
import "./code-highlighting.css";
import "./writing-surface.css";
import "./technical-preview.css";

declare global {
  interface Window {
    darter: {
      receive(serialized: string): void;
      prepareMenuCompositionCancellation(): boolean;
      commitTableInsertion(requestID: string): TableInsertionAuthorization;
      captureClipboardImageTarget(token: string, documentID: string, revision: number, anchor: number, head: number): boolean;
      isClipboardImageTargetCurrent(token: string): boolean;
      finishClipboardImageTarget(token: string): boolean;
      confirmedSavedImageOwners(raw: string): string[] | undefined;
      navigateLinkFragment(documentID: string, loadRequestID: string, href: string, fromPreview: boolean): void;
    };
    darterSidebar: { receive(serialized: string): void; folderOpened(documentID: string): void };
    webkit?: {
      messageHandlers?: {
        darter?: { postMessage(serialized: string): void };
        darterFormulaCopy?: { postMessage(requestID: string): Promise<boolean> };
        darterSourceLink?: { postMessage(loadRequestID: string): Promise<boolean> };
        darterInlineMath?: { postMessage(requestID: string): Promise<boolean> };
        darterClipboardLink?: { postMessage(requestID: string): Promise<string | null | false> };
        darterTableInsertion?: { postMessage(requestID: string): Promise<TableInsertionAuthorization> };
        darterTableInsertionCommit?: { postMessage(requestID: string): Promise<TableInsertionAuthorization> };
        darterTableCommand?: { postMessage(requestID: string): Promise<boolean> };
        darterFootnoteCommand?: { postMessage(requestID: string): Promise<boolean> };
        darterHeadingStep?: { postMessage(requestID: string): Promise<boolean> };
        darterClipboardImage?: { postMessage(requestID: string): Promise<boolean> };
        darterSidebar?: { postMessage(serialized: string): void };
        darterContextMenu?: { postMessage(serialized: string): void };
        darterOpenLink?: { postMessage(serialized: string): void };
      };
    };
}
}

const app = document.querySelector<HTMLElement>("#app");
if (!app) {
  throw new Error("Missing #app element");
}

// 稳定工作区：工具条/查找区与 editorHost 隔离。loadDocument 时
// createEditorRuntime 只 replaceChildren(editorHost)，工具条不受影响。
const workspace = document.createElement("div");
workspace.className = "editor-workspace";
app.append(workspace);
const topBar = document.createElement("header");
topBar.className = "editor-topbar";
workspace.append(topBar);
const cornerTools = document.createElement("div");
cornerTools.className = "editor-corner-tools";
const titlebar = document.createElement("header");
titlebar.className = "editor-titlebar";
const documentTitle = document.createElement("span");
documentTitle.className = "editor-document-title";
documentTitle.textContent = "未命名";
titlebar.append(documentTitle, cornerTools);
workspace.prepend(titlebar);
const findBar = document.createElement("div");
findBar.className = "find-bar";
topBar.append(findBar);
const modeBar = document.createElement("div");
modeBar.className = "editor-mode-bar";
modeBar.setAttribute("role", "toolbar");
modeBar.setAttribute("aria-label", "编辑模式");
const visualModeButton = document.createElement("button");
visualModeButton.type = "button";
visualModeButton.className = "editor-mode-visual";
visualModeButton.textContent = "可视";
const sourceModeButton = document.createElement("button");
sourceModeButton.type = "button";
sourceModeButton.className = "editor-mode-source";
sourceModeButton.textContent = "源码";
const splitModeButton = document.createElement("button");
splitModeButton.type = "button";
splitModeButton.className = "editor-mode-split";
splitModeButton.textContent = "分栏预览";
splitModeButton.setAttribute("aria-keyshortcuts", "Shift+F6");
const blockSourceButton = document.createElement("button");
blockSourceButton.type = "button";
blockSourceButton.className = "editor-mode-block-source";
blockSourceButton.textContent = "块源码";
blockSourceButton.title = "编辑当前块的 Markdown（F5）";
blockSourceButton.setAttribute("aria-keyshortcuts", "F5");
blockSourceButton.setAttribute("aria-haspopup", "dialog");
const sourceApplyButton = document.createElement("button");
sourceApplyButton.type = "button";
sourceApplyButton.className = "source-draft-apply";
sourceApplyButton.textContent = "提交源码";
const sourceCancelButton = document.createElement("button");
sourceCancelButton.type = "button";
sourceCancelButton.className = "source-draft-cancel";
sourceCancelButton.textContent = "取消草稿";
const insertTableButton = document.createElement("button");
insertTableButton.type = "button";
insertTableButton.className = "insert-table";
insertTableButton.textContent = "插入表格";
insertTableButton.setAttribute("aria-label", "插入表格");
const modeStatus = document.createElement("span");
modeStatus.className = "editor-mode-status";
modeStatus.setAttribute("role", "status");
const recoverySourceButton = document.createElement("button");
recoverySourceButton.type = "button";
recoverySourceButton.className = "editor-recovery-action";
recoverySourceButton.textContent = "打开源码模式";
const ignoreIntentButton = document.createElement("button");
ignoreIntentButton.type = "button";
ignoreIntentButton.className = "editor-recovery-action";
ignoreIntentButton.textContent = "忽略未生效操作";
modeBar.append(
  visualModeButton,
  sourceModeButton,
  splitModeButton,
  blockSourceButton,
  sourceApplyButton,
  sourceCancelButton,
  insertTableButton,
  modeStatus,
  recoverySourceButton,
  ignoreIntentButton,
);
topBar.append(modeBar);
const linkEditorHost = document.createElement("div");
linkEditorHost.className = "link-editor-host";
workspace.append(linkEditorHost);
const editorHost = document.createElement("div");
editorHost.className = "editor-host";
workspace.append(editorHost);
const session = new EditorProtocolSession();
let runtime: EditorRuntime | undefined;
let executingCommand = false;
let activeDocumentID: string | undefined;
let activeRevision: number | undefined;
let loadEpoch = 0;
let acceptedLoadRequestID: string | undefined;
let documentEditingAllowed = true;
let documentEditingPermissionGeneration = 0;
let pendingTableInsertion: { requestID: string; apply: () => TableInsertionAuthorization } | undefined;
let readingWidth: 760 | 900 = 900;
let observesCommands = false;
let commandStateSignature = "";
let activeLinkEditor: HTMLFormElement | undefined;
let invalidateLinkFocus: (() => void) | undefined;
const composingLinkEditors = new WeakSet<HTMLFormElement>();
let clipboardImageTarget: { token: string; position: object; documentID: string; revision: number } | undefined;
let lastClipboardImageCommit: string | undefined;
const pendingClipboardImageRequests = new Set<string>();
window.addEventListener("blur", () => invalidateLinkFocus?.());
window.addEventListener("blur", () => {
  // Native sheets can blur the editor while the position is being held. Once
  // Web asks Native to commit, any further blur invalidates that position.
  if (pendingClipboardImageRequests.size) clipboardImageTarget = undefined;
});

function closeLinkEditor(form = activeLinkEditor): boolean {
  if (!form) return true;
  if (composingLinkEditors.has(form)) return false;
  form.remove();
  if (activeLinkEditor === form) {
    activeLinkEditor = undefined;
    invalidateLinkFocus = undefined;
  }
  return true;
}

function openLinkEditor(
  owner: EditorRuntime, attrs: LinkAttrs | null,
  applyEdit: (next: LinkAttrs | null) => ReturnType<EditorRuntime["applyLinkEdit"]>,
  nativeRequestID?: string, clipboard?: ClipboardLinkPrefill,
): void {
  if (owner.composing || runtime !== owner || activeDocumentID === undefined ||
      activeRevision === undefined) return;
  if (!closeLinkEditor()) return;
  const documentID = activeDocumentID;
  const revision = activeRevision;
  const epoch = loadEpoch;
  const form = document.createElement("form");
  form.className = "link-editor";
  form.setAttribute("role", "dialog");
  form.setAttribute("aria-label", attrs ? "编辑链接" : "创建链接");

  const hrefLabel = document.createElement("label");
  hrefLabel.textContent = "链接";
  const href = document.createElement("input");
  href.className = "link-editor-href";
  href.type = "text";
  href.required = true;
  href.autocomplete = "off";
  href.value = clipboard?.href ?? attrs?.href ?? "";
  hrefLabel.append(href);

  const titleLabel = document.createElement("label");
  titleLabel.textContent = "标题";
  const title = document.createElement("input");
  title.className = "link-editor-title";
  title.type = "text";
  title.autocomplete = "off";
  const originalTitle = attrs?.title ?? null;
  title.value = (originalTitle ?? "").replace(/\r\n|\r|\n/g, " ");
  const initialTitleValue = title.value;
  titleLabel.append(title);

  const save = document.createElement("button");
  save.type = "submit";
  save.className = "link-editor-save";
  save.textContent = attrs ? "更新" : "创建";
  const cancel = document.createElement("button");
  cancel.type = "button";
  cancel.className = "link-editor-cancel";
  cancel.textContent = "取消";
  const status = document.createElement("span");
  status.className = "link-editor-status";
  status.setAttribute("role", "status");

  let focusLost = false;
  let awaitingNativeFocus = false;
  if (nativeRequestID) {
    invalidateLinkFocus = () => { focusLost = true; };
    // WebKit may blur an input to BODY when a mouse clicks a form button.
    // Keep the panel's input focused through its own mouse gesture; click and submit still run.
    form.addEventListener("mousedown", event => {
      if (event.button === 0 && form.contains(document.activeElement) &&
          !(event.target as Element | null)?.closest("input")) event.preventDefault();
    });
    form.addEventListener("focusout", event => {
      if (!form.contains(event.relatedTarget as Node | null)) focusLost = true;
    });
  }
  const isCurrent = (): boolean => runtime === owner && activeDocumentID === documentID &&
    activeRevision === revision && loadEpoch === epoch && (!clipboard || documentEditingAllowed) &&
    (!nativeRequestID || !focusLost && activeLinkEditor === form && form.contains(document.activeElement));
  const rejectStale = (): void => {
    status.textContent = clipboard ? "链接编辑请求已过期，请重新从剪贴板插入链接" :
      "链接编辑请求已过期，请重新执行 Mod-K";
  };
  const finish = (next: LinkAttrs | null): void => {
    if (!isCurrent()) return rejectStale();
    if (composingLinkEditors.has(form) || owner.composing) return;
    const result = applyEdit(next);
    if (!result.ok) {
      status.textContent = result.message;
      return;
    }
    closeLinkEditor(form);
    owner.focus();
  };
  const apply = (next: LinkAttrs | null, eventIsComposing = false): void => {
    if (eventIsComposing || composingLinkEditors.has(form) || awaitingNativeFocus) return;
    if (!isCurrent()) return rejectStale();
    const native = window.webkit?.messageHandlers?.darterSourceLink;
    if (!nativeRequestID || (!native && !clipboard)) return finish(next);
    if (!native) return rejectStale();
    awaitingNativeFocus = true;
    void native.postMessage(nativeRequestID).then(allowed => {
      awaitingNativeFocus = false;
      if (allowed) finish(next); else rejectStale();
    }, () => {
      awaitingNativeFocus = false;
      rejectStale();
    });
  };
  form.addEventListener("submit", event => {
    // This cancels form navigation, not the input method's key event.
    event.preventDefault();
    if ((event as Event & { isComposing?: boolean }).isComposing ||
        composingLinkEditors.has(form)) return;
    apply({
      href: href.value,
      title: title.value === initialTitleValue
        ? originalTitle
        : title.value.length ? title.value : null,
    });
  });
  cancel.addEventListener("click", event => {
    if ((event as PointerEvent & { isComposing?: boolean }).isComposing ||
        composingLinkEditors.has(form)) return;
    closeLinkEditor(form);
    if (runtime === owner && loadEpoch === epoch) owner.focus();
  });
  form.addEventListener("keydown", event => {
    if (event.key !== "Escape" || event.isComposing || composingLinkEditors.has(form)) return;
    event.preventDefault();
    cancel.click();
  });
  const compositionStart = (): void => {
    composingLinkEditors.add(form);
  };
  const compositionEnd = (): void => {
    composingLinkEditors.delete(form);
    if (runtime !== owner || activeDocumentID !== documentID || loadEpoch !== epoch) {
      closeLinkEditor(form);
    }
  };
  href.addEventListener("compositionstart", compositionStart);
  href.addEventListener("compositionend", compositionEnd);
  title.addEventListener("compositionstart", compositionStart);
  title.addEventListener("compositionend", compositionEnd);
  form.addEventListener("pointerdown", event => {
    if (composingLinkEditors.has(form) && event.target !== document.activeElement) {
      event.preventDefault();
    }
  });

  const actions = document.createElement("div");
  actions.className = "link-editor-actions";
  if (attrs) {
    const remove = document.createElement("button");
    remove.type = "button";
    remove.className = "link-editor-remove";
    remove.textContent = "移除链接";
    remove.addEventListener("click", event => apply(
      null,
      (event as PointerEvent & { isComposing?: boolean }).isComposing === true,
    ));
    actions.append(remove);
  }
  actions.append(save, cancel, status);
  form.append(hrefLabel, titleLabel, actions);
  linkEditorHost.append(form);
  activeLinkEditor = form;
  href.focus();
  href.select();
}

const guardLinkCompositionAction = (event: Event): void => {
  const form = activeLinkEditor;
  if (!form || !composingLinkEditors.has(form) || form.contains(event.target as Node | null)) return;
  event.preventDefault();
  event.stopImmediatePropagation();
};
app.addEventListener("pointerdown", guardLinkCompositionAction, true);
app.addEventListener("click", guardLinkCompositionAction, true);
let assetEpoch: string | undefined;

function updateModeControls(): void {
  const activeRuntime = runtime;
  const status = activeRuntime?.status;
  const mode = activeRuntime?.mode;
  const split = activeRuntime?.sourcePreviewOpen === true;
  visualModeButton.setAttribute("aria-pressed", String(mode === "visual"));
  sourceModeButton.setAttribute("aria-pressed", String(mode === "source" && !split));
  splitModeButton.setAttribute("aria-pressed", String(split));
  splitModeButton.disabled = !activeRuntime || mode === "read_only" ||
    activeRuntime.composing || activeRuntime.blockSourceOpen;
  visualModeButton.disabled = !activeRuntime || mode === "read_only" ||
    (mode === "source" && status?.draftDirty === true);
  sourceModeButton.disabled = !activeRuntime || mode === "read_only" || (mode === "source" && !split) ||
    activeRuntime.composing || activeRuntime.blockSourceOpen;
  blockSourceButton.hidden = mode !== "visual";
  blockSourceButton.disabled = !activeRuntime || activeRuntime.composing || activeRuntime.blockSourceOpen;
  sourceApplyButton.hidden = mode !== "source";
  sourceCancelButton.hidden = mode !== "source";
  const needsSourceConfirmation = status?.unresolved && !status.saveEligible;
  sourceApplyButton.disabled = (!status?.draftDirty && !needsSourceConfirmation) ||
    !activeRuntime || activeRuntime.composing;
  sourceCancelButton.disabled = !activeRuntime || activeRuntime.composing;
  insertTableButton.disabled = !activeRuntime || mode !== "visual" || activeRuntime.composing ||
    activeRuntime.blockSourceOpen || !documentEditingAllowed;
  modeStatus.textContent = status?.unresolved
    ? status.saveEligible
      ? "源码已提交；未识别的语法只读保留，可按原文保存"
      : "当前原文需要源码修复，保存已阻断"
    : status?.draftDirty
      ? "源码草稿尚未提交"
      : mode === "source" ? "源码模式" : "";
  updateRecoveryControls(status);
}

function updateRecoveryControls(status = runtime?.status): void {
  const current = runtime;
  const visualIntent = current?.mode === "visual" && status?.hasUnresolvedIntent === true;
  const hasBlockDraft = current?.blockSourceOpen === true;
  const recoveryBlocked = !visualIntent || hasBlockDraft || editorCommandsBlocked(current);
  recoverySourceButton.hidden = !visualIntent;
  recoverySourceButton.disabled = recoveryBlocked;
  ignoreIntentButton.hidden = !visualIntent || status.draftDirty || hasBlockDraft;
  ignoreIntentButton.disabled = recoveryBlocked;
}

function editorCommandsBlocked(current: EditorRuntime): boolean {
  return current.composing || searchPanel.isInputComposing || panel.isInputComposing ||
    (!!activeLinkEditor && composingLinkEditors.has(activeLinkEditor));
}

function auxiliaryFocus(current: EditorRuntime): boolean {
  return current.auxiliaryInputFocused || searchPanel.ownsFocus || panel.ownsInputFocus ||
    activeLinkEditor?.contains(document.activeElement) === true;
}

function clipboardImagePosition(verify = false): object | undefined {
  const current = runtime;
  return current && current.mode === "visual" && !editorCommandsBlocked(current) && !auxiliaryFocus(current)
    ? current.clipboardImageTarget?.(verify) : undefined;
}

function isClipboardImageTargetCurrent(token: string): boolean {
  const target = clipboardImageTarget;
  return !!target && target.token === token && target.documentID === activeDocumentID &&
    target.revision === activeRevision && target.position === clipboardImagePosition();
}

type CommandVerification = Pick<Extract<NativeCommand, { type: "queryState" }>,
  "verifyFormats" | "verifyTables" | "verifyInlineMath" | "verifyMathBlock" | "verifyHorizontalRule" |
  "verifySourceLink" | "verifySourceCodeBlock" | "verifySourceTable" | "verifyMermaid" | "verifyFootnote">;

const sidebarCommands: readonly EditorCommand[] = ["toggleOutline", "showOutlineView", "showFolderView", "findInFolder"];

function allowsVisualFormat(command: VisualFormatCommand): boolean {
  return documentEditingAllowed ||
    !(command === "formatClearInline" || isListFormatCommand(command) || isHeadingStepCommand(command));
}

function availableEditorCommands({
  verifyFormats = false, verifyTables = false, verifyMathBlock = false, verifyHorizontalRule = false, verifyMermaid = false,
  verifyFootnote = false, verifyInlineMath = false,
}: CommandVerification = {}): EditorCommand[] {
  const current = runtime;
  if (!current || editorCommandsBlocked(current)) return [];
  const status = current.status;
  if (current.blockSourceOpen) {
    const draftCommands: EditorCommand[] = status.draftDirty ? ["applySource", "cancelSource"] : ["cancelSource"];
    return [...draftCommands, ...sidebarCommands];
  }
  const commands: EditorCommand[] = ["find", "showReplace", ...sidebarCommands, "readingWidth760", "readingWidth900"];
  if (searchPanel.query.length > 0 && !current.sourceCompositionSettling) {
    commands.push("findNext", "findPrevious");
  }
  if (current.mode === "visual") commands.push("sourceMode");
  if (current.mode === "source") {
    commands.push("cancelSource");
    if (!status.draftDirty) commands.push("visualMode");
    if (status.draftDirty || (status.unresolved && !status.saveEligible)) {
      commands.push("applySource");
    }
  }
  const sourceLinkOwnsFocus = current.mode === "source" && invalidateLinkFocus &&
    activeLinkEditor?.contains(document.activeElement);
  if (auxiliaryFocus(current) && !sourceLinkOwnsFocus) return commands;
  if (current.mode !== "read_only") commands.push("splitMode");
  if (current.sourcePreviewOpen) commands.push("sourceMode");
  if (sourceLinkOwnsFocus || current.sourceTableDialogOpen) return commands;
  if (status.canUndo) commands.push("undo");
  if (status.canRedo) commands.push("redo");
  if (current.mode === "visual") {
    commands.push("blockSource", "insertImage");
    if (documentEditingAllowed) commands.push("insertTable");
  }
  if (clipboardImagePosition()) commands.push("insertClipboardImage");
  commands.push(...current.availableVisualFormats(verifyFormats).filter(allowsVisualFormat),
    ...current.availableVisualInsertions(verifyMathBlock, verifyHorizontalRule, verifyMermaid, verifyFootnote, verifyInlineMath));
  if (documentEditingAllowed && commands.includes("insertLink")) commands.push("insertClipboardLink");
  if (documentEditingAllowed) commands.push(...current.availableVisualTableCommands(verifyTables));
  return commands;
}

function visualTableBinding(): string | undefined {
  const proof = runtime?.visualTableProofVersion;
  if (documentEditingAllowed && acceptedLoadRequestID && proof !== undefined) {
    return `${acceptedLoadRequestID}:${proof}`;
  }
}

type EditorCommandRequest = Extract<NativeCommand, { type: "executeCommand" }>;
const pendingSelectionAuthorizations = new Set<string>();
const pendingClipboardLinkReads = new Set<string>();
let selectionAuthorizationGeneration = 0;

function commitEditorCommand(command: EditorCommandRequest, apply: () => boolean): void {
  executingCommand = true;
  try {
    const before = runtime?.getText();
    const response = session.executeCommand(command, apply,
      () => runtime?.status ?? { dirty: false, canUndo: false, canRedo: false },
      () => runtime?.getText() !== before);
    // 菜单跳转已经同步刷新结果，避免定时重绘清除定位提示。
    const keepSearchResults = command.command === "findNext" || command.command === "findPrevious" ||
      sidebarCommands.includes(command.command);
    postToNative(response, undefined, keepSearchResults);
  } finally {
    executingCommand = false;
    updateModeControls();
    publishCommandAvailability();
  }
}

function matchesAuthorizedTableTarget(command: EditorCommandRequest): boolean {
  if (!runtime || editorCommandsBlocked(runtime) || auxiliaryFocus(runtime)) return false;
  const selection = runtime?.directedSelection;
  return !!command.tableCommandBinding && command.tableCommandBinding === visualTableBinding() &&
    command.selectionAnchor === selection?.selectionAnchor && command.selectionHead === selection?.selectionHead;
}

function matchesAuthorizedFootnoteTarget(command: EditorCommandRequest): boolean {
  const current = runtime;
  if (!current || !documentEditingAllowed || editorCommandsBlocked(current) || auxiliaryFocus(current) ||
      command.loadRequestID !== acceptedLoadRequestID) return false;
  if (current.mode === "source" || command.sourceDraftBinding) return matchesSourceDraftCommand(command, "insertFootnote");
  if (current.mode !== "visual") return false;
  const selection = current.directedSelection;
  return command.selectionAnchor === selection.selectionAnchor && command.selectionHead === selection.selectionHead;
}

function matchesInlineMathTarget(command: EditorCommandRequest): boolean {
  const owner = runtime;
  if (!owner || !documentEditingAllowed || editorCommandsBlocked(owner) || auxiliaryFocus(owner)) return false;
  if (owner.mode === "source" || command.sourceDraftBinding) return matchesSourceDraftCommand(command, "insertInlineMath");
  const { selectionAnchor, selectionHead } = owner.directedSelection;
  return command.selectionAnchor === selectionAnchor && command.selectionHead === selectionHead;
}

function matchesHeadingStepTarget(command: EditorCommandRequest): boolean {
  const owner = runtime;
  if (!owner || !documentEditingAllowed || editorCommandsBlocked(owner) || auxiliaryFocus(owner)) return false;
  if (owner.mode === "source" || command.sourceDraftBinding) {
    return matchesSourceDraftTarget(command, sourceBlockFormatProof()?.target);
  }
  if (owner.mode !== "visual") return false;
  const selection = owner.directedSelection;
  return command.selectionAnchor === selection.selectionAnchor && command.selectionHead === selection.selectionHead;
}

function applyInlineMathCommand(owner: EditorRuntime, command: EditorCommandRequest): boolean {
  if (owner.mode === "source") return owner.applySourceDraftInsertion?.("insertInlineMath") ?? false;
  const native = window.webkit?.messageHandlers?.darterInlineMath;
  return owner.requestVisualInlineMath?.(native ? async () =>
    await native.postMessage(command.requestID) === true && runtime === owner && !editorCommandsBlocked(owner)
    : undefined) ?? false;
}

async function receiveAuthorizedSelectionCommand(command: EditorCommandRequest): Promise<void> {
  const { requestID } = command;
  if (pendingSelectionAuthorizations.has(requestID)) return;
  pendingSelectionAuthorizations.add(requestID);
  try {
    const footnote = command.command === "insertFootnote";
    const authorizationGeneration = selectionAuthorizationGeneration;
    const headingStep = isHeadingStepCommand(command.command);
    const inlineMath = command.command === "insertInlineMath";
    const handlers = window.webkit?.messageHandlers;
    const native = footnote ? handlers?.darterFootnoteCommand
      : headingStep ? handlers?.darterHeadingStep
      : inlineMath ? handlers?.darterInlineMath : handlers?.darterTableCommand;
    const current = runtime;
    let apply: (() => boolean) | undefined;
    const matches = footnote ? matchesAuthorizedFootnoteTarget
      : headingStep ? matchesHeadingStepTarget
      : inlineMath ? matchesInlineMathTarget : matchesAuthorizedTableTarget;
    const permissionGeneration = documentEditingPermissionGeneration;
    if (native && current && command.documentID === activeDocumentID && command.revision === activeRevision &&
        !session.hasUsedRequestID(requestID) && matches(command)) {
      if (footnote) apply = current.captureAuthorizedFootnoteInsertion?.();
      else if (inlineMath) apply = () => permissionGeneration === documentEditingPermissionGeneration &&
        applyInlineMathCommand(current, command);
      else if (isHeadingStepCommand(command.command)) {
        const heading = command.command;
        apply = () => current.mode === "source" ? (current.applySourceBlockFormat?.(heading) ?? false) :
          current.applyVisualFormat(heading);
      }
      else if (isTableEditorCommand(command.command)) apply = current.captureAuthorizedTableCommand?.(command.command);
    }
    let authorized = false;
    if (native && apply) {
      // A revocation enqueued after executeCommand may still be waiting in WK.
      // Check the active Native request before applying any source transaction.
      try { authorized = await native.postMessage(requestID) === true; }
      catch { authorized = false; }
    }
    commitEditorCommand(command, () => authorized && runtime === current &&
      (!(footnote || headingStep) || authorizationGeneration === selectionAuthorizationGeneration) &&
      matches(command) && !!apply?.());
  } catch (error) {
    reportBridgeError(requestID, error);
  } finally {
    pendingSelectionAuthorizations.delete(requestID);
  }
}

function clipboardHTTPLink(value: string | null): string | undefined {
  const href = value?.trim();
  if (!href || !/^https?:\/\/[^/?#]+/i.test(href) ||
      /[\s\p{Cc}<>"\\`{}|^]|%(?![\da-f]{2})/iu.test(href)) return;
  try {
    const { hostname } = new URL(href);
    if (hostname.startsWith("[") || /^[a-z\d_-]+(?:\.[a-z\d_-]+)*\.?$/i.test(hostname)) return href;
  } catch { /* Invalid clipboard text falls back to the editable field. */ }
}

async function receiveClipboardLinkCommand(command: EditorCommandRequest): Promise<void> {
  const { requestID } = command;
  if (pendingClipboardLinkReads.has(requestID)) return;
  pendingClipboardLinkReads.add(requestID);
  const owner = runtime;
  const loadRequestID = acceptedLoadRequestID;
  const matchesTarget = (): boolean => {
    if (!owner || runtime !== owner || !loadRequestID || acceptedLoadRequestID !== loadRequestID ||
        command.documentID !== activeDocumentID || command.revision !== activeRevision ||
        !documentEditingAllowed || editorCommandsBlocked(owner) || auxiliaryFocus(owner)) return false;
    if (owner.mode === "source" || command.sourceDraftBinding) return matchesSourceDraftCommand(command, "insertLink");
    const selection = owner.directedSelection;
    return selection.selectionAnchor === command.selectionAnchor && selection.selectionHead === command.selectionHead &&
      availableEditorCommands().includes("insertClipboardLink");
  };
  try {
    const native = window.webkit?.messageHandlers?.darterClipboardLink;
    let value: string | null | false = false;
    if (native && !session.hasUsedRequestID(requestID) && matchesTarget()) {
      try { value = await native.postMessage(requestID); } catch { value = false; }
    }
    commitEditorCommand(command, () => {
      if (value === false || !owner || !matchesTarget()) return false;
      const clipboard = { requestID, href: clipboardHTTPLink(value) };
      return owner.mode === "source" ? (owner.requestSourceLink?.(clipboard) ?? false) :
        owner.applyVisualInsertion("insertLink", clipboard);
    });
  } catch (error) {
    reportBridgeError(requestID, error);
  } finally {
    pendingClipboardLinkReads.delete(requestID);
  }
}

function editorCommandState(verification?: CommandVerification) {
  const mode = runtime?.mode;
  const viewMode: EditorViewMode | undefined = mode === "source"
    ? (runtime?.sourcePreviewOpen ? "split" : "source")
    : mode === "visual" ? "visual" : undefined;
  const availableCommands = availableEditorCommands(verification);
  const sourceFormat = sourceBlockFormatProof(verification?.verifyFormats);
  if (sourceFormat) availableCommands.push(...sourceFormat.plans.keys());
  const sourceRule = sourceCommandTarget("insertHorizontalRule", verification?.verifyHorizontalRule);
  const sourceLink = sourceCommandTarget("insertLink", verification?.verifySourceLink);
  const sourceCode = sourceCommandTarget("insertCodeBlock", verification?.verifySourceCodeBlock);
  const sourceTable = sourceCommandTarget("insertTable", verification?.verifySourceTable);
  const sourceInlineMath = sourceCommandTarget("insertInlineMath", verification?.verifyInlineMath);
  const sourceMath = sourceCommandTarget("insertMathBlock", verification?.verifyMathBlock);
  const sourceMermaid = sourceCommandTarget("insertMermaid", verification?.verifyMermaid);
  const sourceFootnote = sourceCommandTarget("insertFootnote", verification?.verifyFootnote);
  if (sourceRule) availableCommands.push("insertHorizontalRule");
  if (sourceLink) availableCommands.push("insertLink", "insertClipboardLink");
  if (sourceCode) availableCommands.push("insertCodeBlock");
  if (sourceTable) availableCommands.push("insertTable");
  if (sourceInlineMath) availableCommands.push("insertInlineMath");
  if (sourceMath) availableCommands.push("insertMathBlock");
  if (sourceMermaid) availableCommands.push("insertMermaid");
  if (sourceFootnote) availableCommands.push("insertFootnote");
  let target = sourceLink ?? sourceRule ?? sourceCode ?? sourceTable ?? sourceInlineMath ?? sourceMath ??
    sourceMermaid ?? sourceFootnote ?? sourceFormat?.target;
  for (const command of sourceDraftInlineCommands) {
    const inlineTarget = sourceCommandTarget(command, command === "removeLink"
      ? verification?.verifySourceLink : verification?.verifyFormats);
    if (!inlineTarget) continue;
    availableCommands.push(command);
    target ??= inlineTarget;
  }
  const draftVersion = runtime && !auxiliaryFocus(runtime) && !editorCommandsBlocked(runtime)
    ? runtime.sourceShortcutBindingVersion?.() : undefined;
  const sourceShortcutBinding = draftVersion !== undefined && acceptedLoadRequestID &&
    (viewMode === "source" || viewMode === "split") ? { loadRequestID: acceptedLoadRequestID, draftVersion, viewMode } : undefined;
  const sourceSelection = target && acceptedLoadRequestID ? {
    sourceDraftBinding: {
      loadRequestID: acceptedLoadRequestID, draftVersion: target.draftVersion, viewMode: target.viewMode,
    },
    selectionAnchor: target.selection.anchor, selectionHead: target.selection.head,
    sourceLinkBinding: sourceShortcutBinding,
  } : sourceShortcutBinding ? { sourceLinkBinding: sourceShortcutBinding }
    : availableCommands.includes("insertClipboardImage") || availableCommands.includes("insertClipboardLink") ||
      availableCommands.includes("removeLink")
      ? runtime?.directedSelection : undefined;
  const taskListActive = documentEditingAllowed && runtime && !editorCommandsBlocked(runtime) &&
    !auxiliaryFocus(runtime) && (mode === "source" ? sourceFormat?.taskListActive : runtime.taskListActive) ? true : undefined;
  const sidebar = { expanded: !panel.isCollapsed, view: panel.activeView };
  return { commands: { availableCommands, readingWidth, viewMode, sidebar }, sourceSelection, taskListActive,
    sourceHeadingLevel: sourceFormat?.headingLevel };
}

let contextPress: HTMLElement | null = null;
function linkOpenGesture(current: EditorRuntime, event: MouseEvent): string | undefined {
  if (!event.metaKey || event.ctrlKey || event.altKey || event.shiftKey || event.button !== 0 ||
      !(event.target instanceof Element)) return;
  return event.target.closest("#editor a[href]")?.getAttribute("href") ??
    event.target.closest(".source-split-preview a[data-inkora-href]")?.getAttribute("data-inkora-href") ??
    current.expandedLinkAtPoint?.(event.target) ??
    current.sourceLinkAtPoint?.(event, event.target);
}

let composingLinkPress: EditorRuntime | undefined;
editorHost.addEventListener("mousedown", event => {
  const current = runtime;
  composingLinkPress = undefined;
  if (!current || linkOpenGesture(current, event) === undefined) return;
  event.preventDefault();
  event.stopImmediatePropagation();
  if (editorCommandsBlocked(current) || current.sourceCompositionSettling) composingLinkPress = current;
}, true);
editorHost.addEventListener("click", event => {
  const current = runtime;
  const href = current && linkOpenGesture(current, event);
  const blockedPress = composingLinkPress === current;
  composingLinkPress = undefined;
  if (!current || href === undefined) return;
  event.preventDefault();
  event.stopImmediatePropagation();
  if (!href || blockedPress || event.detail > 1 || editorCommandsBlocked(current) ||
      current.sourceCompositionSettling || !activeDocumentID || !acceptedLoadRequestID) return;
  if (href.startsWith("#")) {
    current.navigateLinkFragment(href, (event.target as Element).closest(".source-split-preview") !== null);
    return;
  }
  window.webkit?.messageHandlers?.darterOpenLink?.postMessage(JSON.stringify({
    documentID: activeDocumentID, loadRequestID: acceptedLoadRequestID, href,
  }));
}, true);

document.addEventListener("mousedown", event => {
  const { target, button, ctrlKey } = event;
  contextPress = (button === 2 || (button === 0 && ctrlKey)) && target instanceof Element ?
    target.closest<HTMLElement>(".editor-host #editor") : null;
}, { capture: true });
document.addEventListener("selectstart", event => {
  // WebKit can select a whole contextual word before dispatching contextmenu.
  // The editor chooses the caret, while the contextmenu default still opens AppKit.
  if (event.target instanceof Node && contextPress?.contains(event.target)) event.preventDefault();
}, { capture: true });
document.addEventListener("mouseup", () => { contextPress = null; }, { capture: true });

document.addEventListener("contextmenu", event => {
  contextPress = null;
  const handler = window.webkit?.messageHandlers?.darterContextMenu;
  const target = event.target;
  const current = runtime;
  const details = target instanceof Element && current && activeDocumentID && activeRevision !== undefined &&
    acceptedLoadRequestID ? current.contextMenu?.(event, target, editorCommandsBlocked(current)) : undefined;
  if (!details || !current || auxiliaryFocus(current)) {
    handler?.postMessage("null");
    // The sidebar owns file-tree menus. The native editor rejects any default
    // WebKit menu if the sidebar leaves this event unhandled.
    if (!(target instanceof Element && target.closest(".sidebar-panel, .analysis-panel"))) event.preventDefault();
    return;
  }
  if (!handler) return;
  const { composing, inTable } = details;
  const { commands, sourceSelection, taskListActive, sourceHeadingLevel } = editorCommandState(composing || details.previewLink ? undefined : {
    verifyFormats: true, verifySourceLink: true, verifySourceCodeBlock: true, verifyTables: inTable,
  });
  const liveSelection = current.queryDirectedSelection?.() ?? current.directedSelection;
  const selection = composing && liveSelection.selectionAnchor === undefined ? current.directedSelection : liveSelection;
  const sourceDraftBinding = sourceSelection && "sourceDraftBinding" in sourceSelection ? sourceSelection.sourceDraftBinding : undefined;
  const tableCommandBinding = inTable && !composing && commands.availableCommands.some(isTableEditorCommand)
    ? visualTableBinding() : undefined;
  handler.postMessage(JSON.stringify({
    ...details, ...selection, documentID: activeDocumentID, revision: activeRevision, loadRequestID: acceptedLoadRequestID,
    viewMode: commands.viewMode, sourceDraftBinding, tableCommandBinding, headingLevel: sourceHeadingLevel ?? details.headingLevel,
    availableCommands: composing || details.previewLink ? [] : commands.availableCommands,
    taskListActive: taskListActive ?? details.taskListActive, composing,
    x: event.clientX, y: event.clientY,
  }));
}, { capture: true });

type SourceDraftInsertion = "insertLink" | "insertHorizontalRule" | "insertCodeBlock" | "insertTable" |
  "insertInlineMath" | "insertMathBlock" | "insertMermaid" | "insertFootnote";

function isDirectSourceDraftInsertion(
  command: EditorCommand,
): command is Exclude<SourceDraftInsertion, "insertTable" | "insertFootnote"> {
  return command === "insertLink" || command === "insertHorizontalRule" ||
    command === "insertCodeBlock" || command === "insertInlineMath" ||
    command === "insertMathBlock" || command === "insertMermaid";
}

function sourceCommandTarget(command: SourceDraftInsertion | SourceDraftInlineCommand, verify = false) {
  if (!runtime || auxiliaryFocus(runtime) || editorCommandsBlocked(runtime)) return;
  if (isSourceDraftInlineCommand(command)) return runtime.sourceDraftInlineTarget?.(command, verify);
  return command === "insertLink" ? runtime.sourceLinkTarget?.(verify) : runtime.sourceDraftInsertionTarget?.(command, verify);
}

function matchesSourceDraftCommand(
  command: EditorCommandRequest, action: SourceDraftInsertion | SourceDraftInlineCommand,
): boolean {
  return matchesSourceDraftTarget(command, sourceCommandTarget(action));
}

function sourceBlockFormatProof(verify = false) {
  if (runtime && documentEditingAllowed && !editorCommandsBlocked(runtime) && !auxiliaryFocus(runtime)) {
    return runtime.sourceBlockFormats?.(verify);
  }
}

function matchesSourceDraftTarget(command: EditorCommandRequest, target: ReturnType<typeof sourceCommandTarget>): boolean {
  const binding: SourceDraftCommandBinding | undefined = command.sourceDraftBinding;
  return !!binding && !!target && binding.loadRequestID === acceptedLoadRequestID &&
    binding.draftVersion === target.draftVersion && binding.viewMode === target.viewMode &&
    command.selectionAnchor === target.selection.anchor && command.selectionHead === target.selection.head;
}

function openNativeTableInsertion(command: EditorCommandRequest): boolean {
  const owner = runtime;
  const handlers = window.webkit?.messageHandlers;
  const prepare = handlers?.darterTableInsertion;
  const commit = handlers?.darterTableInsertionCommit;
  const loadRequestID = acceptedLoadRequestID;
  if (!owner || !prepare || !commit || !loadRequestID) return false;
  const isCurrent = () => runtime === owner && acceptedLoadRequestID === loadRequestID &&
    command.documentID === activeDocumentID && command.revision === activeRevision &&
    !editorCommandsBlocked(owner) && !auxiliaryFocus(owner);
  const permissionGeneration = documentEditingPermissionGeneration;
  const permissionIsCurrent = () => documentEditingAllowed &&
    documentEditingPermissionGeneration === permissionGeneration;
  const confirmInsertion = async (apply: () => boolean): Promise<TableInsertionAuthorization> => {
    if (!isCurrent()) return false;
    if (!permissionIsCurrent()) return "permissionDenied";
    const reply = await prepare.postMessage(command.requestID);
    if (!isCurrent()) return false;
    if (reply !== true) return reply;
    if (!permissionIsCurrent()) return "permissionDenied";
    const pending = {
      requestID: command.requestID,
      apply: (): TableInsertionAuthorization => {
        if (!isCurrent()) return false;
        return permissionIsCurrent() ? apply() : "permissionDenied";
      },
    };
    pendingTableInsertion = pending;
    try {
      return await commit.postMessage(command.requestID);
    } finally {
      if (pendingTableInsertion === pending) pendingTableInsertion = undefined;
    }
  };
  if (owner.mode === "source" || command.sourceDraftBinding) {
    return matchesSourceDraftCommand(command, "insertTable") &&
      (owner.requestSourceTable?.(confirmInsertion) ?? false);
  }
  return availableEditorCommands().includes("insertTable") &&
    command.selectionAnchor === owner.directedSelection.selectionAnchor &&
    command.selectionHead === owner.directedSelection.selectionHead && owner.requestTableInsertion(confirmInsertion);
}

function publishCommandAvailability(): void {
  if (!app?.isConnected || !observesCommands || executingCommand || !activeDocumentID || activeRevision === undefined) return;
  const { commands, sourceSelection, taskListActive, sourceHeadingLevel } = editorCommandState();
  const signature = JSON.stringify([activeDocumentID, activeRevision, commands, sourceSelection, taskListActive, sourceHeadingLevel]);
  if (signature === commandStateSignature) return;
  commandStateSignature = signature;
  const status = runtime?.status;
  const state: EditorState | undefined = sourceSelection && status ? {
    documentID: activeDocumentID, revision: activeRevision,
    dirty: status.dirty, canUndo: status.canUndo, canRedo: status.canRedo,
    ...commands, ...sourceSelection, taskListActive, sourceHeadingLevel,
  } : undefined;
  postToNative({ protocolVersion: BRIDGE_PROTOCOL_VERSION, type: "commandsChanged",
    documentID: activeDocumentID, revision: activeRevision, ...commands, state });
}

// Focus/composition events settle their own handlers first; publishing observes
// current state and never writes content or advances a document revision.
for (const event of ["focusin", "focusout", "select"]) {
  app.addEventListener(event, () => queueMicrotask(publishCommandAvailability));
}
for (const event of ["compositionstart", "compositionend"]) {
  app.addEventListener(event, () => queueMicrotask(() => {
    updateRecoveryControls();
    publishCommandAvailability();
  }), true);
}
app.addEventListener("compositionstart", () => { clipboardImageTarget = undefined; }, true);
document.addEventListener("focusin", () => {
  if (clipboardImageTarget && !isClipboardImageTargetCurrent(clipboardImageTarget.token)) {
    clipboardImageTarget = undefined;
  }
}, true);
// Some WebKit textarea selection changes target the control without bubbling.
document.addEventListener("selectionchange", () => queueMicrotask(publishCommandAvailability), true);

function performEditorAction(command: EditorCommand): boolean {
  if (isTableEditorCommand(command)) {
    const current = runtime;
    return !!current && documentEditingAllowed && !editorCommandsBlocked(current) && !auxiliaryFocus(current) &&
      current.applyVisualTableCommand(command);
  }
  if (isVisualFormatCommand(command)) {
    const current = runtime;
    return !!current && allowsVisualFormat(command) &&
      !editorCommandsBlocked(current) && !auxiliaryFocus(current) &&
      current.applyVisualFormat(command);
  }
  if (command === "insertMathBlock" || command === "insertHorizontalRule" || command === "insertMermaid") {
    const current = runtime;
    return !!current && !editorCommandsBlocked(current) && !auxiliaryFocus(current) &&
      current.applyVisualInsertion(command);
  }
  if (!availableEditorCommands().includes(command)) return false;
  let applied: boolean;
  switch (command) {
    case "sourceMode":
      closeLinkEditor();
      applied = runtime!.sourcePreviewOpen ? runtime!.toggleSourcePreview() : runtime!.enterSourceMode();
      break;
    case "splitMode": closeLinkEditor(); applied = runtime!.toggleSourcePreview(); break;
    case "blockSource": return runtime!.openBlockSource();
    case "visualMode":
    case "cancelSource":
      if (invalidateLinkFocus) closeLinkEditor();
      applied = runtime!.cancelSourceDraft();
      break;
    case "applySource":
      if (invalidateLinkFocus) closeLinkEditor();
      applied = runtime!.applySourceDraft();
      break;
    case "insertTable":
      // In the native app, only a bound menu/shortcut request may open this panel.
      return !window.webkit?.messageHandlers?.darterTableInsertion && runtime!.requestTableInsertion();
    case "insertLink":
    case "removeLink":
    case "insertCodeBlock": return runtime!.applyVisualInsertion(command);
    case "find": searchPanel.open(); return true;
    case "showReplace": searchPanel.open("replace"); return true;
    case "findNext": return navigateSearchFromMenu("forward");
    case "findPrevious": return navigateSearchFromMenu("backward");
    case "toggleOutline": panel.setCollapsed(!panel.isCollapsed); return true;
    case "showOutlineView": panel.showView("outline"); return true;
    case "showFolderView": panel.showView("files"); return true;
    case "findInFolder": panel.findInFolder(sidebarConnection.hasFolder); return true;
    case "readingWidth760":
    case "readingWidth900":
      readingWidth = command === "readingWidth760" ? 760 : 900;
      workspace.style.setProperty("--writing-width", `${readingWidth}px`);
      return true;
    // Image insertion is owned by the Native file picker, never a DOM click.
    default: return false;
  }
  if (applied) runtime!.focus();
  return applied;
}

sourceModeButton.addEventListener("click", () => { performEditorAction("sourceMode"); updateModeControls(); });
for (const button of [recoverySourceButton, ignoreIntentButton]) {
  // Preserve the editor's focus and directed selection through mouse activation.
  button.addEventListener("pointerdown", event => {
    if (event.button === 0) event.preventDefault();
  });
}
recoverySourceButton.addEventListener("click", () => {
  if (runtime?.mode === "visual" && runtime.status.hasUnresolvedIntent) performEditorAction("sourceMode");
});
ignoreIntentButton.addEventListener("click", () => {
  const owner = runtime;
  if (!owner || editorCommandsBlocked(owner)) return;
  const restoreEditorFocus = document.activeElement === ignoreIntentButton;
  if (owner.ignoreUnresolvedIntent() && restoreEditorFocus) owner.focus();
});
splitModeButton.addEventListener("click", () => { performEditorAction("splitMode"); updateModeControls(); });
app.addEventListener("keydown", event => {
  if (event.key !== "F6" || !event.shiftKey || event.metaKey || event.ctrlKey || event.altKey ||
      event.isComposing || event.keyCode === 229) return;
  if (performEditorAction("splitMode")) event.preventDefault();
});
blockSourceButton.addEventListener("pointerdown", event => event.preventDefault());
blockSourceButton.addEventListener("click", () => { performEditorAction("blockSource"); updateModeControls(); });
visualModeButton.addEventListener("click", () => { performEditorAction("visualMode"); updateModeControls(); });
sourceApplyButton.addEventListener("click", () => { performEditorAction("applySource"); updateModeControls(); });
sourceCancelButton.addEventListener("click", () => { performEditorAction("cancelSource"); updateModeControls(); });
insertTableButton.addEventListener("pointerdown", (event) => event.preventDefault());
insertTableButton.addEventListener("click", () => { performEditorAction("insertTable"); updateModeControls(); });
updateModeControls();

const panel = new DocumentAnalysisPanel(app, (snapshot, target) => {
  const activeRuntime = runtime;
  if (!activeRuntime) return { ok: false, message: "尚未打开文档" };
  if (activeRuntime.composing) return { ok: false, message: "请先完成中文输入，再定位标题" };
  if (searchPanel.isInputComposing || panel.isInputComposing) {
    return { ok: false, message: "请先完成查找输入，再定位标题" };
  }
  if (snapshot.epoch !== loadEpoch) {
    return { ok: false, message: "文档已重新载入，请等待大纲刷新" };
  }
  if (snapshot.documentID !== activeDocumentID || snapshot.revision !== activeRevision) {
    return { ok: false, message: "大纲快照已过期，请等待刷新" };
  }
  if (activeRuntime.outlineText !== snapshot.raw) {
    return { ok: false, message: "文档已变化，请等待大纲刷新" };
  }
  return activeRuntime.navigateToHeading(snapshot.raw, target);
}, () => !runtime?.composing && !searchPanel.isInputComposing && !panel.isInputComposing &&
  !(activeLinkEditor && composingLinkEditors.has(activeLinkEditor)), cornerTools,
  action => {
    if (runtime?.composing || searchPanel.isInputComposing || panel.isInputComposing ||
        (activeLinkEditor && composingLinkEditors.has(activeLinkEditor))) {
      panel.showWorkspaceError("请先完成输入。");
      return;
    }
    if ((action.type === "open" || action.type === "chooseFolder") &&
        (runtime?.status.draftDirty || runtime?.status.unresolved)) {
      const epoch = loadEpoch;
      const revision = activeRevision;
      const review = document.createElement("div");
      review.className = "sidebar-navigation-review";
      review.setAttribute("role", "dialog");
      review.setAttribute("aria-label", "处理未提交的编辑");
      const message = document.createElement("p");
      message.textContent = "请先处理未提交的编辑，再切换文档。";
      review.append(message);
      const choices = runtime.status.draftDirty
        ? [["提交源码并继续", "applySource"], ["放弃源码草稿并继续", "cancelSource"], ["返回编辑", "return"]]
        : [["在源码中处理", "sourceMode"], ["返回编辑", "return"]];
      for (const [label, command] of choices) {
        const button = document.createElement("button");
        button.type = "button";
        button.textContent = label!;
        button.addEventListener("click", () => {
          if (epoch !== loadEpoch || revision !== activeRevision || runtime?.composing ||
              searchPanel.isInputComposing || panel.isInputComposing) return;
          if (command === "return") { review.remove(); runtime?.focus(); return; }
          if (!performEditorAction(command as EditorCommand)) return;
          updateModeControls();
          review.remove();
          if (command !== "sourceMode" && !runtime?.status.draftDirty && !runtime?.status.unresolved) {
            sidebarConnection.perform(action);
          }
        });
        review.append(button);
      }
      linkEditorHost.querySelector(".sidebar-navigation-review")?.remove();
      linkEditorHost.append(review);
      return;
    }
    sidebarConnection.perform(action);
  }, () => queueMicrotask(publishCommandAvailability));

const sidebarConnection = new SidebarConnection({
  binding: () => activeDocumentID !== undefined && activeRevision !== undefined
    ? { documentID: activeDocumentID, revision: activeRevision } : undefined,
  send: serialized => {
    const handler = window.webkit?.messageHandlers?.darterSidebar;
    if (!handler) return false;
    handler.postMessage(serialized);
    return true;
  },
  reset: () => panel.resetWorkspace(),
  catalog: value => panel.updateWorkspace(value),
  result: (query, result) => panel.updateFileSearch(query, result),
  error: message => panel.showWorkspaceError(message),
});
window.darterSidebar = {
  receive: serialized => sidebarConnection.receive(serialized),
  folderOpened: documentID => {
    if (documentID !== activeDocumentID) return;
    sidebarConnection.connect(true);
    panel.showView("files");
  },
};
function revealRange(command: Extract<NativeCommand, { type: "setDocumentTitle" | "revealRange" }>): "applied" | "sourceChoice" | undefined {
  const { documentID, revision } = command;
  const raw = runtime?.getText() ?? "";
  const from = command.selectionAnchor!;
  const to = command.selectionHead!;
  if (!runtime || documentID !== activeDocumentID || revision !== activeRevision ||
      runtime.getText() !== raw || runtime.composing || searchPanel.isInputComposing ||
      panel.isInputComposing || runtime.status.draftDirty || runtime.status.unresolved ||
      (activeLinkEditor && composingLinkEditors.has(activeLinkEditor))) return undefined;
  if (!Number.isSafeInteger(from) || !Number.isSafeInteger(to) || from < 0 || to < from || to > raw.length) {
    panel.showWorkspaceError("搜索位置不属于当前可编辑原文（可能是文件编码标记）。请刷新搜索。");
    return undefined;
  }
  const outcome = runtime.navigateRawRange(raw, { anchor: from, head: to });
  if (outcome.ok) return "applied";
  // A protected or syntax-only range needs an explicit source-mode choice.
  const epoch = loadEpoch;
  const choice = document.createElement("button");
  choice.type = "button";
  choice.className = "sidebar-source-location";
  choice.textContent = "在源码中定位搜索结果";
  choice.addEventListener("click", () => {
    if (epoch !== loadEpoch || documentID !== activeDocumentID || revision !== activeRevision ||
        runtime?.getText() !== raw || runtime.composing || panel.isInputComposing ||
        searchPanel.isInputComposing || runtime.status.draftDirty || runtime.status.unresolved ||
        (activeLinkEditor && composingLinkEditors.has(activeLinkEditor))) return;
    if (runtime.enterSourceMode() && runtime.selectSourceRange(raw, { anchor: from, head: to }).ok) {
      runtime.focus();
      choice.remove();
      updateModeControls();
    }
  });
  linkEditorHost.querySelector(".sidebar-source-location")?.remove();
  linkEditorHost.append(choice);
  panel.showWorkspaceError(outcome.message);
  return "sourceChoice";
}

// 原生菜单和面板内的模式切换共用同一个查找替换面板。
// 查询、展示与导航不产生 Bridge 正文消息；只有有效替换会进入既有正文事务。
const searchPanel = new SearchPanel(findBar, {
  onSearchRequest: () => {
    publishCommandAvailability();
    if (activeDocumentID !== undefined && activeRevision !== undefined) {
      scheduleSearch(activeDocumentID, activeRevision);
    }
  },
  isEditorComposing: () => runtime?.composing ?? false,
  onFocusEditor: () => runtime?.focus(),
  onNavigate: (request) => performSearchNavigation(request),
  onReplace: (request) => performSearchReplacement(request),
});

function navigateSearchFromMenu(direction: SearchDirection): boolean {
  if (!runtime || activeDocumentID === undefined || activeRevision === undefined) return false;
  if (!searchPanel.isOpen) searchPanel.open("find", { focusQuery: false });
  cancelPendingSearch();
  searchPanel.update(readSearchSnapshot(runtime, activeDocumentID, activeRevision, loadEpoch));
  searchPanel.navigateRelative(direction);
  return true;
}

function performSearchNavigation(request: SearchNavigationRequest): SearchNavigationOutcome {
  const activeRuntime = runtime;
  if (!activeRuntime) {
    return { ok: false, message: "尚未打开文档" };
  }
  if (editorCommandsBlocked(activeRuntime) || activeRuntime.sourceCompositionSettling) {
    return { ok: false, message: "请先完成中文输入，再定位查找结果" };
  }
  if (request.binding.documentID !== activeDocumentID ||
      request.binding.revision !== activeRevision || request.binding.epoch !== loadEpoch) {
    return { ok: false, message: "查找结果已过期，请等待刷新" };
  }
  if (!searchPanel.isOpen || searchPanel.query !== request.result.query ||
      searchPanel.caseSensitive !== request.result.caseSensitive) {
    return { ok: false, message: "查询已变化，请等待查找刷新" };
  }
  const raw = activeRuntime.searchText;
  if (raw !== request.binding.raw ||
      (activeRuntime.mode !== "visual" && raw !== request.result.source.raw) ||
      request.result.source.revision !== activeRevision) {
    return { ok: false, message: "文档已变化，请等待查找刷新" };
  }

  let current: SourceSearchResult;
  try {
    current = activeRuntime.search(searchPanel.query, activeRevision,
      { caseSensitive: searchPanel.caseSensitive, maxResults: SEARCH_MAX_RESULTS });
  } catch {
    return { ok: false, message: "无法重新校验当前查找结果" };
  }
  if (!sameSearchResult(current, request.result)) {
    return { ok: false, message: "查找结果已过期，请等待刷新" };
  }

  if (activeRuntime.mode === "visual") {
    const located = activeRuntime.navigateVisualSearch(raw, current, request);
    return located.ok
      ? { ok: true, matchIndex: located.value.matchIndex, wrapped: located.value.wrapped }
      : located;
  }

  const selection = activeRuntime.getSourceSelection(raw);
  if (!selection.ok) return selection;
  let matchIndex: number;
  let wrapped = false;
  let targetSelection: DirectedSelection;
  if (request.kind === "relative") {
    try {
      const located = findSourceMatch(current, selection.value, request.direction, true);
      if (!located) return { ok: false, message: "当前查询没有可定位的匹配" };
      matchIndex = located.matchIndex;
      wrapped = located.wrapped;
      targetSelection = located.selection;
    } catch {
      return { ok: false, message: "当前选区不在安全的原文边界上" };
    }
  } else {
    const match = current.matches[request.matchIndex];
    if (!match) return { ok: false, message: "所选查找结果已过期" };
    matchIndex = request.matchIndex;
    targetSelection = selection.value.anchor > selection.value.head
      ? { anchor: match.to, head: match.from }
      : { anchor: match.from, head: match.to };
  }
  const applied = activeRuntime.selectSourceRange(raw, targetSelection);
  if (!applied.ok) return applied;
  return { ok: true, matchIndex, wrapped };
}

function performSearchReplacement(request: SearchReplacementRequest): SearchReplacementOutcome {
  const activeRuntime = runtime;
  if (!activeRuntime || (activeRuntime.mode !== "visual" && !activeRuntime.sourceReplacement)) {
    return { ok: false, message: "当前编辑模式不支持原文替换" };
  }
  if (activeRuntime.composing || searchPanel.isInputComposing || panel.isInputComposing) {
    return { ok: false, message: "请先完成中文输入，再执行替换" };
  }
  if (activeRuntime.mode === "source" && activeRuntime.status.draftDirty) {
    return { ok: false, message: "请先提交或取消源码草稿" };
  }
  if (request.binding.documentID !== activeDocumentID ||
      request.binding.revision !== activeRevision || request.binding.epoch !== loadEpoch) {
    return { ok: false, message: "替换请求已过期，请等待刷新" };
  }
  if (!searchPanel.isOpen || searchPanel.query !== request.result.query ||
      searchPanel.caseSensitive !== request.result.caseSensitive ||
      searchPanel.replacement !== request.replacement) {
    return { ok: false, message: "查询或替换文本已变化，请重新执行" };
  }
  const raw = activeRuntime.getText();
  if (raw !== request.binding.raw || (activeRuntime.mode !== "visual" && raw !== request.result.source.raw) ||
      request.result.source.revision !== activeRevision) {
    return { ok: false, message: "文档已变化，请等待查找刷新" };
  }

  let current: SourceSearchResult;
  try {
    current = activeRuntime.search(searchPanel.query, activeRevision, {
      caseSensitive: searchPanel.caseSensitive, maxResults: SEARCH_MAX_RESULTS,
    });
  } catch {
    return { ok: false, message: "无法重新校验当前查找结果" };
  }
  if (!sameSearchResult(current, request.result)) {
    return { ok: false, message: "查找结果已过期，请等待刷新" };
  }
  if (activeRuntime.mode === "visual") {
    const applied = activeRuntime.replaceVisualSearch(raw, current, request.kind, request.replacement);
    return applied.ok ? { ok: true, ...applied.value } : applied;
  }
  const selection = activeRuntime.getSourceSelection(raw);
  if (!selection.ok) return selection;
  let planned;
  if (request.kind === "replace-one") {
    const from = Math.min(selection.value.anchor, selection.value.head);
    const to = Math.max(selection.value.anchor, selection.value.head);
    const matchIndex = current.matches.findIndex((match) => match.from === from && match.to === to);
    if (matchIndex < 0) return { ok: false, message: "请先选择一个完整的查找结果" };
    planned = planSourceReplacement(current, { raw, revision: activeRevision }, matchIndex,
      request.replacement, selection.value);
  } else {
    let complete = current;
    if (current.truncated) {
      try {
        complete = activeRuntime.search(searchPanel.query, activeRevision, {
          caseSensitive: searchPanel.caseSensitive,
        });
      } catch {
        return { ok: false, message: "无法重新校验完整查找结果" };
      }
      if (complete.truncated) {
        return { ok: false, message: "完整匹配达到安全上限，整批未应用" };
      }
    }
    planned = planSourceReplaceAll(complete, { raw, revision: activeRevision },
      request.replacement, selection.value);
  }
  if (!planned.ok) return { ok: false, message: planned.failure.message };
  const applied = activeRuntime.applySourceReplacement(planned.plan);
  if (!applied.ok) return applied;
  return { ok: true, changed: applied.value.changed, replacedCount: applied.value.replacedCount };
}

// ---------------------------------------------------------------------------
// 统计使用当前原文，分栏大纲跟随预览草稿。更新面板不产生文档修订。
// ---------------------------------------------------------------------------

let analysisGeneration = 0;
let analysisTimer: number | undefined;
let lastOutlineText: string | undefined;

function cancelPendingAnalysis(): void {
  analysisGeneration += 1;
  if (analysisTimer !== undefined) {
    window.clearTimeout(analysisTimer);
    analysisTimer = undefined;
  }
}

function scheduleAnalysis(documentID: string, revision: number): void {
  cancelPendingAnalysis();
  // composition 进行中保留上一份稳定统计，不显示半拼音文本。
  if (runtime?.composing) return;
  const generation = analysisGeneration;
  analysisTimer = window.setTimeout(() => {
    analysisTimer = undefined;
    // 跨文档/重复 load 已 bump generation，旧任务到此作废。
    if (generation !== analysisGeneration) return;
    const activeRuntime = runtime;
    if (!activeRuntime || activeRuntime.composing) return;
    try {
      const raw = activeRuntime.getText();
      const outline = activeRuntime.outlineText;
      const analysis = activeRuntime.analyzeDocument(revision);
      const draftOutline = outline === raw ? undefined : {
        raw: outline, analysis: activeRuntime.analyzeDocument(revision, outline),
      };
      if (generation !== analysisGeneration) return;
      lastOutlineText = outline;
      panel.update({ kind: "document", documentID, revision, epoch: loadEpoch, raw, analysis, draftOutline });
    } catch (error) {
      // 分析异常只落在面板错误态，绝不冒充 Bridge 错误或打断编辑。
      panel.update({
        kind: "error",
        message: error instanceof Error ? error.message : "无法分析当前文档",
      });
    }
  }, 0);
}

// 查找调度：与面板分析同一范式 —— 真实 stateChanged / 查询输入驱动，
// generation 防竞态，composition 期间保留上一份稳定结果，异常只落面板
// 局部错误态，不发 editorError、不触发 stop_saving。

let searchGeneration = 0;
let searchTimer: number | undefined;

function cancelPendingSearch(): void {
  searchGeneration += 1;
  if (searchTimer !== undefined) {
    window.clearTimeout(searchTimer);
    searchTimer = undefined;
  }
}

function readSearchSnapshot(
  current: EditorRuntime, documentID: string, revision: number, epoch: number,
): SearchPanelState {
  try {
    const raw = current.searchText;
    const result = current.search(searchPanel.query, revision, {
      caseSensitive: searchPanel.caseSensitive, maxResults: SEARCH_MAX_RESULTS,
    });
    return {
      kind: "document",
      binding: { documentID, revision, epoch, raw },
      result,
      scope: current.mode === "visual" ? "content" : "source",
      navigation: current.mode === "visual" || current.sourceNavigation
        ? { available: true }
        : { available: false, reason: "结构化编辑模式暂不支持原文范围定位" },
      replacement: current.mode === "visual" || current.sourceReplacement
        ? { available: true, completeOnReplaceAll: true }
        : { available: false, reason: current.sourceNavigation
            ? "当前文档只读，不能替换"
            : "结构化编辑模式不支持原文替换" },
    };
  } catch (error) {
    return { kind: "error", message: error instanceof Error ? error.message : "无法查找当前文档" };
  }
}

function scheduleSearch(documentID: string, revision: number): void {
  cancelPendingSearch();
  if (!searchPanel.shouldSearch) {
    searchPanel.update({ kind: "idle" });
    return;
  }
  if (runtime?.composing || searchPanel.isQueryComposing) return;
  const generation = searchGeneration;
  const epoch = loadEpoch;
  const query = searchPanel.query;
  const caseSensitive = searchPanel.caseSensitive;
  searchTimer = window.setTimeout(() => {
    searchTimer = undefined;
    // 跨文档/重复 load 已 bump generation，旧任务到此作废。
    if (generation !== searchGeneration) return;
    const activeRuntime = runtime;
    if (!activeRuntime || activeRuntime.composing || searchPanel.isQueryComposing) return;
    if (!searchPanel.isOpen || searchPanel.query !== query) return;
    if (searchPanel.caseSensitive !== caseSensitive) return;
    if (activeDocumentID !== documentID || activeRevision !== revision) return;
    if (loadEpoch !== epoch) return;
    searchPanel.update(readSearchSnapshot(activeRuntime, documentID, revision, epoch));
  }, 0);
}

function postToNative(
  message: Parameters<typeof encodeEditorMessage>[0], verification?: CommandVerification,
  keepSearchResults = false,
): void {
  if (message.type === "stateChanged") {
    // 普通读状态与广播只发布当前状态已有的格式证明。
    const { commands, sourceSelection, taskListActive, sourceHeadingLevel } = editorCommandState(verification);
    const tableCommandBinding = commands.availableCommands.some(requiresTableAuthorization) ? visualTableBinding() : undefined;
    message = { ...message, state: { ...message.state, ...commands, ...sourceSelection, tableCommandBinding,
      taskListActive, sourceHeadingLevel } };
    commandStateSignature = JSON.stringify([message.state.documentID, message.state.revision, commands, sourceSelection,
      taskListActive, sourceHeadingLevel]);
  }
  const serialized = encodeEditorMessage(message);
  const handler = window.webkit?.messageHandlers?.darter;
  if (handler) {
    handler.postMessage(serialized);
  }
  // stateChanged 携带当前文档身份与修订。分栏草稿也可按该身份刷新面板。
  if (message.type === "stateChanged") {
    // 插入菜单确认同一修订的能力时，正文和面板分析输入均未变化。
    if ((verification?.verifyTables || verification?.verifyInlineMath || verification?.verifyMathBlock || verification?.verifyHorizontalRule ||
        verification?.verifySourceLink || verification?.verifySourceCodeBlock ||
        verification?.verifySourceTable || verification?.verifyMermaid || verification?.verifyFootnote) &&
        activeDocumentID === message.state.documentID &&
        activeRevision === message.state.revision) return;
    activeDocumentID = message.state.documentID;
    activeRevision = message.state.revision;
    scheduleAnalysis(message.state.documentID, message.state.revision);
    if (!keepSearchResults && searchPanel.shouldSearch) {
      scheduleSearch(message.state.documentID, message.state.revision);
    }
  }
}

function recordRuntimeChange(
  status: EditorRuntimeStatus,
  kind: RuntimeChangeKind = "document",
): void {
  updateModeControls();
  if (kind === "status") {
    publishCommandAvailability();
    if (activeDocumentID !== undefined && activeRevision !== undefined &&
        runtime?.outlineText !== lastOutlineText) {
      scheduleAnalysis(activeDocumentID, activeRevision);
    }
    // Mode/projection changes can change the searchable surface without
    // changing document bytes or the Bridge revision.
    if (activeDocumentID !== undefined && activeRevision !== undefined && searchPanel.shouldSearch) {
      scheduleSearch(activeDocumentID, activeRevision);
    }
    return;
  }
  if (executingCommand) return;
  const message = session.recordChange(status);
  if (message) postToNative(message);
}

window.darter = {
  navigateLinkFragment(documentID, loadRequestID, href, fromPreview) {
    if (!runtime || !href.startsWith("#") || documentID !== activeDocumentID ||
        loadRequestID !== acceptedLoadRequestID || editorCommandsBlocked(runtime)) return;
    runtime.navigateLinkFragment(href, fromPreview);
  },
  confirmedSavedImageOwners,
  prepareMenuCompositionCancellation: () => runtime?.prepareMenuCompositionCancellation() ?? false,
  commitTableInsertion(requestID) {
    const pending = pendingTableInsertion;
    if (!pending || pending.requestID !== requestID) return false;
    pendingTableInsertion = undefined;
    return pending.apply();
  },
  captureClipboardImageTarget(token, documentID, revision, anchor, head) {
    const position = clipboardImagePosition(true);
    const selection = runtime?.directedSelection;
    if (!position || documentID !== activeDocumentID || revision !== activeRevision ||
        anchor !== selection?.selectionAnchor || head !== selection.selectionHead) return false;
    clipboardImageTarget = { token, position, documentID, revision };
    return true;
  },
  isClipboardImageTargetCurrent,
  finishClipboardImageTarget(token) {
    if (clipboardImageTarget?.token === token) clipboardImageTarget = undefined;
    return lastClipboardImageCommit === token;
  },
  receive(serialized: string): void {
    let requestID: string | undefined;
    try {
      const command = decodeNativeCommand(serialized);
      requestID = command.requestID;
      switch (command.type) {
        case "setDocumentTitle":
        case "revealRange":
          postToNative(session.present(command, acceptedLoadRequestID, () => {
            if (command.type === "setDocumentTitle") {
              documentTitle.textContent = command.title!;
              titlebar.dataset.native = "true";
              return "applied";
            }
            return revealRange(command);
          }));
          break;
        case "setBlockMathEditingAllowed":
          if (session.acceptsBlockMathPermission(command, acceptedLoadRequestID)) {
            // Native also sends this notification on key-window loss with unchanged writability.
            selectionAuthorizationGeneration += 1;
            if (documentEditingAllowed !== command.blockMathEditingAllowed) documentEditingPermissionGeneration += 1;
            if (!runtime?.sourceTableDialogOpen) runtime?.invalidateSourceCommandTarget?.();
            documentEditingAllowed = command.blockMathEditingAllowed;
            runtime?.invalidateVisualTableProof?.();
            updateModeControls();
            publishCommandAvailability();
          }
          break;
        case "loadDocument":
          {
            // 先验证再重置：被拒绝的 load（stale_revision/request_conflict）
            // 保留当前有效面板与待执行分析，只有真正接受的新 load 才
            // 取消旧任务并进入"正在打开文档"过渡态。
            const response = session.loadDocument(command);
            if (response.type === "stateChanged") {
              const queryWasComposing = searchPanel.isInputComposing || panel.isInputComposing;
              const linkWasComposing = !!activeLinkEditor &&
                composingLinkEditors.has(activeLinkEditor);
              cancelPendingSearch();
              // 接受新 load：立即清旧查找结果与绑定（查询/大小写回到默认，
              // 面板开关保留）。被拒 load 不走这里，查找状态原样保留。
              searchPanel.resetForNewDocument();
              loadEpoch += 1;
              acceptedLoadRequestID = command.requestID;
              documentEditingAllowed = command.blockMathEditingAllowed !== false;
              linkEditorHost.querySelector(".sidebar-source-location")?.remove();
              linkEditorHost.querySelector(".sidebar-navigation-review")?.remove();
              closeLinkEditor();
              assetEpoch = undefined;
              clipboardImageTarget = undefined;
              runtime?.destroy();
              const runtimeEpoch = loadEpoch;
              runtime = createEditorRuntime(editorHost, command.text, recordRuntimeChange, {
                searchIdentity: { documentID: command.documentID, epoch: loadEpoch },
                allowsBlockMathEditing: () => documentEditingAllowed,
                documentEditingPermissionGeneration: () => documentEditingPermissionGeneration,
                allowsInlineEditing: () => !!runtime && documentEditingAllowed &&
                  !editorCommandsBlocked(runtime) && !auxiliaryFocus(runtime),
                onLinkRequest: (binding, clipboard) => {
                  const owner = runtime;
                  if (owner) openLinkEditor(owner, binding.attrs,
                    attrs => owner.applyLinkEdit(binding, attrs, !!clipboard), clipboard?.requestID, clipboard);
                },
                onSourceLinkRequest: (confirm, clipboard, attrs) => {
                  const owner = runtime;
                  if (owner && acceptedLoadRequestID) {
                    openLinkEditor(owner, attrs ?? null, attrs => attrs ? confirm(attrs) :
                      { ok: false, message: "缺少链接地址" }, clipboard?.requestID ?? acceptedLoadRequestID, clipboard);
                  }
                },
                onImageAccessRequest: href => {
                  if (loadEpoch !== runtimeEpoch) return;
                  if (activeDocumentID === undefined || activeRevision === undefined) return;
                  const ownership = runtime?.captureImageOwnership();
                  if (!ownership || !ownership.imageURIs.includes(href)) return;
                  postToNative({
                    protocolVersion: BRIDGE_PROTOCOL_VERSION,
                    type: "imageAccessRequested",
                    documentID: activeDocumentID,
                    revision: activeRevision,
                    href,
                    imageOwnership: {
                      documentID: activeDocumentID,
                      revision: activeRevision,
                      raw: ownership.raw,
                      imageURIs: ownership.imageURIs,
                    },
                  });
                },
              });
              updateModeControls();
              // 跨 load 不夺走查询框正在进行的 IME composition；面板会在
              // compositionend 安全收口后执行已声明的新文档查询重置。
              if (!queryWasComposing && !linkWasComposing) runtime.focus();
            }
            postToNative(response);
            if (response.type === "stateChanged") sidebarConnection.connect();
          }
          break;
        case "createSnapshot":
          // Native has resigned first responder. Drain compositionend (including
          // ProseMirror's final DOM transaction) before sampling text and revision.
          {
            const captureRuntime = runtime;
            const capture = (): void => {
              if (runtime !== captureRuntime) {
                postToNative({
                  protocolVersion: BRIDGE_PROTOCOL_VERSION, type: "editorError",
                  requestID: command.requestID, code: "editor_not_ready", action: "retry",
                  message: "Document changed while draining text composition",
                });
                return;
              }
              if (captureRuntime?.composing) {
                postToNative({
                  protocolVersion: BRIDGE_PROTOCOL_VERSION, type: "editorError",
                  requestID: command.requestID, code: "editor_not_ready", action: "retry",
                  message: "Finish text composition before saving or closing",
                });
                return;
              }
              const response = session.createSnapshot(command, () => {
                const { saveAsLoadRequestID, rewrites, imageOwnership } = command;
                const ownership = captureRuntime?.captureImageOwnership();
                if (command.imageDescriptorsOnly) return ownership ?? { error: "No document is loaded" };
                if (rewrites) {
                  if (!saveAsLoadRequestID || !imageOwnership ||
                      validateCurrentImageOwnership({ ...command, imageOwnership })) {
                    return { error: "Image ownership proof no longer matches the accepted source", code: "stale_revision" };
                  }
                }
                const draft = saveAsLoadRequestID && captureRuntime?.prepareBlockMathSaveAs?.(rewrites);
                if (draft) {
                  if (!draft.ok) return { error: draft.message };
                  if (!ownership) return { error: "Formula draft image ownership is unavailable" };
                  return { raw: draft.value.raw, imageURIs: draft.value.imageURIs,
                    acceptedImageOwnership: { documentID: command.documentID, revision: activeRevision!, ...ownership },
                    blockMathSaveAsReceipt: { loadRequestID: saveAsLoadRequestID!, draftVersion: draft.value.draftVersion } };
                }
                if (rewrites) return { error: "Formula draft no longer owns this save", code: "stale_revision" };
                const snapshot = captureRuntime?.snapshotText();
                if (!snapshot?.ok) return { error: snapshot?.message ?? "No document is loaded" };
                if (!ownership || ownership.raw !== snapshot.value) {
                  return { error: "Image ownership changed while capturing the snapshot" };
                }
                return ownership;
              }, acceptedLoadRequestID);
              if (response.type === "snapshotReady" && !command.imageDescriptorsOnly) {
                postToNative(session.queryState({
                  protocolVersion: BRIDGE_PROTOCOL_VERSION, type: "queryState",
                  requestID: `${command.requestID}-state`,
                }));
              }
              postToNative(response);
            };
            if (captureRuntime?.composing) {
              void captureRuntime.whenCompositionStable().then(stable => {
                if (!stable) {
                  postToNative({
                    protocolVersion: BRIDGE_PROTOCOL_VERSION, type: "editorError",
                    requestID: command.requestID, code: "editor_not_ready", action: "retry",
                    message: "Text composition did not reach a stable boundary",
                  });
                  return;
                }
                capture();
              });
            } else capture();
          }
          break;
        case "markSaved":
          receiveSavedCopy(command);
          break;
        case "executeCommand":
          if (command.command === "insertClipboardLink") {
            void receiveClipboardLinkCommand(command);
            break;
          }
          if (command.command === "insertFootnote" || requiresTableAuthorization(command.command) ||
              (isHeadingStepCommand(command.command) && window.webkit?.messageHandlers?.darterHeadingStep) ||
              (command.command === "insertInlineMath" && window.webkit?.messageHandlers?.darterInlineMath)) {
            void receiveAuthorizedSelectionCommand(command);
            break;
          }
          commitEditorCommand(command, () => {
            const historyCommand = command.command === "undo" || command.command === "redo";
            if (historyCommand) {
              const blocked = runtime && (
                runtime.sourceTableDialogOpen || editorCommandsBlocked(runtime) || auxiliaryFocus(runtime)
              );
              return !blocked && (command.command === "undo"
                ? (runtime?.undo() ?? false) : (runtime?.redo() ?? false));
            }
            if (command.command === "insertTable") return openNativeTableInsertion(command);
            if (command.command === "insertInlineMath") {
              return !!runtime && matchesInlineMathTarget(command) && applyInlineMathCommand(runtime, command);
            }
            if (isSourceDraftInlineCommand(command.command) &&
                (runtime?.mode === "source" || command.sourceDraftBinding)) {
              return matchesSourceDraftCommand(command, command.command) &&
                (runtime?.applySourceDraftInline?.(command.command) ?? false);
            }
            if (isSourceBlockFormatCommand(command.command) &&
                (runtime?.mode === "source" || command.sourceDraftBinding)) {
              const proof = sourceBlockFormatProof();
              return matchesSourceDraftTarget(command, proof?.target) &&
                (runtime?.applySourceBlockFormat?.(command.command) ?? false);
            }
            if (isDirectSourceDraftInsertion(command.command) &&
                (runtime?.mode === "source" || command.sourceDraftBinding)) {
              if (!matchesSourceDraftCommand(command, command.command)) return false;
              if (command.command === "insertLink") return runtime?.requestSourceLink?.() ?? false;
              return runtime?.applySourceDraftInsertion?.(command.command) ?? false;
            }
            if ((commandBindsSelection(command.command) ||
                (command.command === "blockSource" && command.selectionAnchor !== undefined)) && (
              command.selectionAnchor !== runtime?.directedSelection.selectionAnchor ||
              command.selectionHead !== runtime?.directedSelection.selectionHead
            )) return false;
            return performEditorAction(command.command);
          });
          break;
        case "queryState":
          if (command.observeCommands) {
            observesCommands = true;
            document.documentElement.classList.add("native-chrome");
          }
          postToNative(session.queryState(
            command,
            runtime ? { ...runtime.status, ...(runtime.queryDirectedSelection?.() ?? runtime.directedSelection) } : undefined,
          ), command);
          break;
        case "applyImageImport":
          receiveImageImport(command);
          break;
        case "prepareImageSave":
          executingCommand = true;
          try {
            const proofError = validateCurrentImageOwnership(command);
            if (proofError) {
              postToNative(proofError);
              break;
            }
            const epochMatches = assetEpoch === undefined || assetEpoch === command.documentEpoch;
            const rawBefore = runtime?.getText();
            const response = session.executeMutation(
              command,
              () => epochMatches && !searchPanel.isInputComposing && !panel.isInputComposing &&
                !(activeLinkEditor && composingLinkEditors.has(activeLinkEditor)) &&
                (runtime?.rewriteManagedImages(command.rewrites) ?? false),
              () => runtime?.status ?? { dirty: false, canUndo: false, canRedo: false },
              () => runtime?.getText() !== rawBefore,
            );
            if (response.type === "stateChanged") assetEpoch = command.documentEpoch;
            postToNative(response);
          } finally {
            executingCommand = false;
            updateModeControls();
          }
          break;
        case "setImageDescriptors":
          {
            const proofError = validateCurrentImageOwnership(command);
            if (proofError) {
              postToNative(proofError);
              break;
            }
            const epochMatches = assetEpoch === undefined || assetEpoch === command.documentEpoch;
            const response = epochMatches
              ? session.acknowledge(
                command,
                runtime?.status ?? { dirty: false, canUndo: false, canRedo: false },
              )
              : session.executeMutation(
                command, () => false,
                () => runtime?.status ?? { dirty: false, canUndo: false, canRedo: false },
              );
            // The acknowledgement is enqueued before a capability reaches a NodeView.
            // Native commits provisional broker entries only from this response.
            postToNative(response);
            if (response.type === "stateChanged") {
              runtime?.applyImageDescriptors(command.descriptors);
              assetEpoch = command.documentEpoch;
            }
          }
          break;
      }
    } catch (error) {
      reportBridgeError(requestID, error);
    }
  },
};

function reportBridgeError(requestID: string | undefined, error: unknown): void {
  const code = error instanceof Error && error.message.includes("protocol version")
    ? "unsupported_version" : "invalid_message";
  postToNative({
    protocolVersion: BRIDGE_PROTOCOL_VERSION, type: "editorError", requestID, code,
    action: recoveryActionFor(code),
    message: error instanceof Error ? error.message : "Unknown error",
  });
}

function receiveImageImport(command: Extract<NativeCommand, { type: "applyImageImport" }>): void {
  const token = command.clipboardImageToken;
  const finish = (approved: boolean) => {
    pendingClipboardImageRequests.delete(command.requestID);
    executingCommand = true;
    try {
      const epochMatches = assetEpoch === undefined || assetEpoch === command.documentEpoch;
      const selectionMatches = runtime?.directedSelection.selectionAnchor === command.selectionAnchor &&
        runtime?.directedSelection.selectionHead === command.selectionHead;
      const targetMatches = !token || (approved && isClipboardImageTargetCurrent(token));
      if (token && clipboardImageTarget?.token === token) clipboardImageTarget = undefined;
      const response = session.executeMutation(
        command,
        () => targetMatches && epochMatches && selectionMatches && !searchPanel.isInputComposing &&
          !panel.isInputComposing && !(activeLinkEditor && composingLinkEditors.has(activeLinkEditor)) &&
          (runtime?.insertImage({
            assetID: command.assetID, uri: command.uri, alt: command.alt, title: command.title,
          }, !!token) ?? false),
        () => runtime?.status ?? { dirty: false, canUndo: false, canRedo: false },
      );
      if (response.type === "stateChanged") {
        if (token) lastClipboardImageCommit = token;
        assetEpoch = command.documentEpoch;
        runtime?.applyImageDescriptors([{
          href: command.uri, status: "ready", displayURL: command.displayURL,
        }]);
      }
      postToNative(response);
    } finally {
      executingCommand = false;
      updateModeControls();
    }
  };
  if (!token) {
    finish(true);
    return;
  }
  if (pendingClipboardImageRequests.has(command.requestID) || session.hasUsedRequestID(command.requestID)) return;
  const handler = window.webkit?.messageHandlers?.darterClipboardImage;
  if (!handler || !isClipboardImageTargetCurrent(token)) {
    finish(false);
    return;
  }
  pendingClipboardImageRequests.add(command.requestID);
  void handler.postMessage(command.requestID).then(finish, () => finish(false));
}

const pendingCopyAuthorizations = new Set<string>();

function receiveSavedCopy(command: Extract<NativeCommand, { type: "markSaved" }>): void {
  if (pendingCopyAuthorizations.has(command.requestID)) return;
  const draft = command.blockMathSaveAsReceipt;
  const staged = draft && !command.verifyBlockMathSaveAs && draft.loadRequestID === acceptedLoadRequestID &&
    command.documentID === activeDocumentID && command.revision === activeRevision &&
    !session.hasUsedRequestID(command.requestID)
    ? runtime?.stageBlockMathSaveAs?.(command.text, draft.draftVersion, command.rewrites)
    : undefined;
  const finish = (authorized: boolean) => {
    executingCommand = true;
    try {
      postToNative(session.markSaved(
        command,
        () => runtime?.status ?? { dirty: false, canUndo: false, canRedo: false },
        () => {
          if (command.verifyBlockMathSaveAs && draft) {
            const preview = runtime?.prepareBlockMathSaveAs?.(command.rewrites);
            return preview?.ok === true && preview.value.raw === command.text &&
              preview.value.draftVersion === draft.draftVersion;
          }
          if (draft && !staged?.(authorized)) return false;
          runtime?.markSaved(command.text);
        },
        acceptedLoadRequestID,
      ));
    } finally {
      // A different load may have made the protocol reject before invoking apply.
      staged?.(false);
      pendingCopyAuthorizations.delete(command.requestID);
      executingCommand = false;
      updateModeControls();
    }
  };

  if (!command.authorizeBlockMathSaveAs) {
    finish(true);
    return;
  }
  const handler = window.webkit?.messageHandlers?.darterFormulaCopy;
  if (!handler || !staged) {
    finish(false);
    return;
  }
  pendingCopyAuthorizations.add(command.requestID);
  // Swift adopts the copy while the exact draft is staged. Replaying a late
  // native command cannot mutate either editor until this live check answers.
  try {
    void handler.postMessage(command.requestID).then(
      approved => finish(approved === true),
      () => finish(false),
    ).catch(error => postToNative({
      protocolVersion: BRIDGE_PROTOCOL_VERSION, type: "editorError", requestID: command.requestID,
      code: "internal_error", action: recoveryActionFor("internal_error"),
      message: error instanceof Error ? error.message : "Formula copy confirmation failed",
    }));
  } catch {
    finish(false);
  }
}

function validateCurrentImageOwnership(
  command: Pick<Extract<NativeCommand, { type: "setImageDescriptors" }>,
    "documentID" | "revision" | "requestID" | "imageOwnership">,
): EditorMessage | undefined {
  const proof = command.imageOwnership;
  const composing = runtime?.composing || searchPanel.isInputComposing || panel.isInputComposing ||
    !!activeLinkEditor && composingLinkEditors.has(activeLinkEditor);
  if (composing) {
    return {
      protocolVersion: BRIDGE_PROTOCOL_VERSION, type: "editorError",
      requestID: command.requestID, documentID: command.documentID, revision: command.revision,
      code: "editor_not_ready", action: "retry",
      message: "Finish text composition before changing image resources",
    };
  }
  const current = runtime?.captureImageOwnership();
  const ownersMatch = current !== undefined &&
    current.imageURIs.length === proof.imageURIs.length &&
    current.imageURIs.every((uri, index) => uri === proof.imageURIs[index]);
  if (
    proof.documentID !== command.documentID || proof.revision !== command.revision ||
    current?.raw !== proof.raw || !ownersMatch
  ) {
    return {
      protocolVersion: BRIDGE_PROTOCOL_VERSION, type: "editorError",
      requestID: command.requestID, documentID: command.documentID, revision: command.revision,
      code: "stale_revision", action: "retry",
      message: "Image ownership proof no longer matches the current document",
    };
  }
  return undefined;
}

postToNative({ protocolVersion: BRIDGE_PROTOCOL_VERSION, type: "ready" });
