import { DOMSerializer } from "prosemirror-model";
import type { EditorState } from "prosemirror-state";
import { TextAreaEditorKernel } from "./editor-kernel";
import { proveInlineMathReplacement, type InlineMathTarget } from "./inline-math-source";
import { eolForLine } from "./native-source-edit";
import { parse } from "./source-document";
import { buildSourceLedger, sourceToVisual } from "./source-ledger";
import { mapRawRangeToTextarea, readRawSelection } from "./source-navigation";
import { isWellFormed } from "./source-replacement";
import type { RawSelection } from "./source-authority";
import { renderInlineMath } from "./technical-preview";
import "./block-source-editor.css";

interface SourceBlock {
  readonly raw: string;
  readonly parsed: ReturnType<typeof parse>;
  readonly index: number;
  readonly start: number;
  readonly end: number;
  readonly formula?: InlineMathTarget;
}

export function captureSourceBlock(raw: string, state: EditorState,
  formula?: InlineMathTarget, blockPos?: number): SourceBlock | undefined {
  const parsed = parse(raw);
  if (parsed.issues.length || !parsed.doc.eq(state.doc)) return undefined;
  const position = formula?.pos ?? blockPos ?? state.selection.from;
  const index = state.doc.resolve(position).index(0);
  const range = parsed.ranges[index];
  if (!range && !parsed.ranges.length && formula?.initial !== undefined) {
    return { raw, parsed, index, start: formula.start, end: formula.end, formula };
  }
  if (!range || (formula ? formula.start < range.start || formula.end > range.end
    : blockPos !== undefined ? range.pos !== blockPos : state.selection.to > range.pos + range.size)) return undefined;
  return { raw, parsed, index, start: range.start, end: range.end, formula };
}

interface BlockSourceControls {
  readonly focus: () => void;
  readonly apply: () => boolean;
  readonly destroy: () => void;
}

interface BlockSourceActions {
  readonly draft: (raw: string, selection: RawSelection) => void;
  readonly apply: (raw: string, selection: RawSelection) => boolean;
  readonly authorize?: () => Promise<boolean>;
  readonly cancel: () => void;
  readonly composition: (active: boolean) => void;
}

function blockPreview(raw: string, block: SourceBlock, source: string) {
  if (!isWellFormed(source) || /\r(?!\n)/.test(source)) return undefined;
  const parsed = parse(raw);
  if (parsed.issues.length) return undefined;
  if (block.formula) {
    // Removing an existing formula can also remove its enclosing paragraph.
    if (source === "") return block.formula.initial === undefined ? { parsed } : undefined;
    if (!proveInlineMathReplacement(block.parsed, parsed, block.formula, source)) return undefined;
    return { parsed, range: parsed.ranges[block.index] };
  }
  const range = parsed.ranges[block.index];
  const beforeDoc = block.parsed.doc;
  const adjustedEnd = block.start + source.length;
  if (!range || range.start < block.start ||
      range.end > adjustedEnd ||
      parsed.doc.childCount !== beforeDoc.childCount) return undefined;
  for (let index = 0; index < parsed.doc.childCount; index++) {
    if (index !== block.index && !parsed.doc.child(index).eq(beforeDoc.child(index))) return undefined;
  }
  return { parsed, range, node: parsed.doc.child(block.index) };
}

export function mountBlockSourceEditor(
  parent: HTMLElement,
  block: SourceBlock,
  selection: RawSelection,
  actions: BlockSourceActions,
): BlockSourceControls {
  const document = parent.ownerDocument;
  const window = document.defaultView!;
  const { raw } = block;
  const range = block.formula ?? block;
  const original = block.formula?.initial ?? raw.slice(range.start, range.end);
  const dialog = document.createElement("dialog");
  dialog.className = "block-source-editor";
  dialog.setAttribute("aria-label", block.formula ? "编辑行内公式" : "编辑当前块的 Markdown");
  if (block.formula) {
    dialog.classList.add("block-source-editor--formula");
    const title = document.createElement("h2");
    title.textContent = "编辑行内公式";
    dialog.append(title);
  }
  const area = document.createElement("textarea");
  area.setAttribute("aria-label", block.formula ? "行内公式 Markdown" : "当前块 Markdown");
  area.spellcheck = false;
  area.autocapitalize = "off";
  const kernel = new TextAreaEditorKernel(area);
  kernel.setText(original, eolForLine(raw, range.start, "\n"));
  const localSelection = mapRawRangeToTextarea(original, area.value, {
    from: Math.min(selection.anchor, selection.head) - range.start,
    to: Math.max(selection.anchor, selection.head) - range.start,
  });
  if (block.formula) area.rows = 2;

  const preview = document.createElement("div");
  preview.className = "block-source-preview";
  preview.setAttribute("role", "region");
  preview.setAttribute("aria-label", "实时预览");
  const status = document.createElement("p");
  status.className = "block-source-status";
  status.setAttribute("role", "status");
  const applyButton = document.createElement("button");
  applyButton.type = "button";
  applyButton.textContent = "应用";
  const cancelButton = document.createElement("button");
  cancelButton.type = "button";
  cancelButton.textContent = "取消";
  const footer = document.createElement("div");
  footer.className = "block-source-actions";
  const deleteButton = block.formula && block.formula.initial === undefined
    ? document.createElement("button") : undefined;
  if (deleteButton) {
    deleteButton.type = "button";
    deleteButton.className = "block-source-delete";
    deleteButton.textContent = "删除公式";
    footer.append(deleteButton);
  }
  footer.append(status, cancelButton, applyButton);
  dialog.append(area, preview, footer);

  const draft = () => {
    const input = kernel.getText();
    const source = deleteButton && input === "$$" ? "" : input;
    const removingFormula = !!block.formula && source === "";
    const candidate = raw.slice(0, range.start) + source + raw.slice(range.end);
    const current = removingFormula ? undefined : readRawSelection(source, area.value,
      area.selectionStart, area.selectionEnd, area.selectionDirection);
    const mapped = current?.ok ? current.value : { anchor: 0, head: 0 };
    return { source, candidate, removingFormula, selection: {
      anchor: range.start + mapped.anchor, head: range.start + mapped.head, affinity: "right" as const,
    } };
  };
  let timer: number | undefined;
  let compositionTimer: number | undefined;
  let draftGeneration = 0;
  let awaitingAuthorization = false;
  const inputPending = () => block.formula ? kernel.composingOrSettling : kernel.composing;
  let lastPreview: ReturnType<typeof blockPreview>;
  let displayedSource: string | undefined;
  const refreshPreview = () => {
    window.clearTimeout(timer);
    const current = draft();
    if (displayedSource === current.source) return current;
    displayedSource = current.source;
    try { lastPreview = blockPreview(current.candidate, block, current.source); }
    catch { lastPreview = undefined; }
    preview.replaceChildren();
    if (lastPreview && block.formula && !current.removingFormula) {
      const formula = document.createElement("span");
      renderInlineMath(formula, current.source);
      preview.append(formula);
    } else if (lastPreview?.node) {
      const dom = DOMSerializer.fromSchema(block.parsed.doc.type.schema).serializeNode(lastPreview.node, { document });
      preview.append(dom);
      // The draft renderer is read-only and does not activate document links.
      preview.querySelectorAll("a[href]").forEach(anchor => anchor.removeAttribute("href"));
    }
    status.textContent = lastPreview
      ? (current.removingFormula ? "应用后删除公式" : "")
      : (block.formula ? "请用一对 $ 包住公式" : "修改需保留一个完整块，且不能改变邻近块。");
    applyButton.disabled = inputPending() || awaitingAuthorization || !lastPreview;
    return current;
  };
  const commit = (current: ReturnType<typeof draft>, proof: NonNullable<typeof lastPreview>): boolean => {
    const { parsed, range: updatedRange } = proof;
    const ledger = buildSourceLedger(current.candidate, parsed.doc, parsed.ranges, parsed.tokenEvidence);
    const mapped = ledger.ok && sourceToVisual(ledger.ledger, current.selection.anchor, current.selection.head,
      { collapsedAffinity: current.selection.affinity }).ok;
    const fallbackCaret = block.formula ? range.start + current.source.length : updatedRange?.start ?? range.start;
    const nextSelection = mapped ? current.selection : {
      anchor: fallbackCaret, head: fallbackCaret, affinity: "right" as const,
    };
    if (actions.apply(current.candidate, nextSelection)) return true;
    status.textContent = "块源码无法应用，草稿已保留。";
    return false;
  };
  const apply = (): boolean => {
    if (inputPending() || awaitingAuthorization) return false;
    const current = refreshPreview();
    const proof = lastPreview;
    if (!proof) return false;
    if (!actions.authorize) return commit(current, proof);
    const generation = draftGeneration;
    awaitingAuthorization = true;
    applyButton.disabled = true;
    const finish = (authorized: boolean) => {
      awaitingAuthorization = false;
      if (!dialog.isConnected) return;
      const latest = refreshPreview();
      applyButton.disabled = inputPending() || !lastPreview;
      if (authorized && !inputPending() && generation === draftGeneration && latest.source === current.source &&
          dialog.contains(document.activeElement)) {
        commit(latest, proof);
      } else if (!authorized) {
        status.textContent = "当前文档无法应用公式，草稿已保留。";
      }
    };
    void actions.authorize().then(finish, () => finish(false));
    return true;
  };
  const cancel = (): void => { if (!inputPending()) actions.cancel(); };
  const unsubscribe = kernel.onChange(() => {
    draftGeneration++;
    const current = draft();
    actions.draft(current.candidate, current.selection);
    window.clearTimeout(timer);
    timer = window.setTimeout(refreshPreview, 65);
  });
  const unsubscribeComposition = kernel.onCompositionChange(active => {
    window.clearTimeout(compositionTimer);
    if (active) {
      draftGeneration++;
      window.clearTimeout(timer);
      applyButton.disabled = true;
      if (deleteButton) deleteButton.disabled = true;
      actions.composition(true);
      return;
    }
    const settle = () => {
      actions.composition(false);
      if (deleteButton) deleteButton.disabled = false;
      refreshPreview();
      applyButton.disabled = awaitingAuthorization || !lastPreview;
    };
    if (block.formula) compositionTimer = window.setTimeout(settle, Math.ceil(kernel.compositionSettlingMilliseconds) + 1);
    else settle();
  });
  applyButton.addEventListener("click", apply);
  deleteButton?.addEventListener("click", () => {
    if (inputPending()) return;
    kernel.setText("");
    apply();
  });
  cancelButton.addEventListener("click", cancel);
  dialog.addEventListener("cancel", event => { event.preventDefault(); cancel(); });
  dialog.addEventListener("keydown", event => {
    event.stopPropagation();
    if (event.isComposing || event.keyCode === 229 || inputPending()) return;
    if (event.key === "Escape") {
      event.preventDefault();
      cancel();
    } else if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) {
      event.preventDefault();
      apply();
    }
  });
  parent.append(dialog);
  if (typeof dialog.showModal === "function") dialog.showModal();
  else dialog.setAttribute("open", "");
  // WebKit's modal autofocus can reset a selection set on a detached textarea.
  if (block.formula) area.setSelectionRange(1, area.value.length - 1);
  else if (localSelection.ok) area.setSelectionRange(localSelection.value.start, localSelection.value.end,
    selection.anchor > selection.head ? "backward" : "forward");
  else area.setSelectionRange(0, 0);
  refreshPreview();
  return {
    focus: () => area.focus({ preventScroll: true }),
    apply,
    destroy: () => {
      window.clearTimeout(timer);
      window.clearTimeout(compositionTimer);
      unsubscribe();
      unsubscribeComposition();
      dialog.remove();
    },
  };
}
