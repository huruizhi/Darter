import { TextAreaEditorKernel } from "./editor-kernel";
import { eolForLine } from "./native-source-edit";
import { renderBlockMathContents } from "./technical-preview";
import type { BlockMathSource } from "./block-math-source";
import type { ManagedImageRewrite } from "./source-authority";

export function mountBlockMathEditor(
  document: Document,
  raw: string,
  range: BlockMathSource,
  actions: {
    readonly canEdit: () => boolean;
    readonly previewSaveAs: (candidate: string, rewrites: readonly ManagedImageRewrite[]) =>
      { raw: string; imageURIs: readonly string[] } | undefined;
    readonly draft: (candidate: string) => void;
    readonly apply: (candidate: string, focusEditor: boolean, rewrites: readonly ManagedImageRewrite[]) => boolean;
    readonly cancel: () => void;
    readonly remove?: () => boolean | string;
    readonly composition: (active: boolean) => void;
  },
) {
  const window = document.defaultView!;
  const { insertion } = range;
  const original = raw.slice(range.start, range.end);
  const eol = eolForLine(raw, range.start);
  const openingEnd = original.indexOf("\n") + 1;
  const opening = openingEnd ? original.slice(0, openingEnd) : "$$" + eol;
  const closingStart = openingEnd ? original.lastIndexOf("\n") + 1 : 0;
  const closing = openingEnd ? original.slice(closingStart) : "$$";
  const enclosed = original.slice(openingEnd, closingStart);
  const closingEol = enclosed.match(/\r?\n$/)?.[0];
  const body = closingEol ? enclosed.slice(0, -closingEol.length) : enclosed;

  const element = document.createElement("section");
  element.className = "block-math-editor";
  element.setAttribute("aria-label", "编辑块公式");
  const source = document.createElement("div");
  source.className = "block-math-source";
  const area = document.createElement("textarea");
  area.rows = 1;
  area.spellcheck = false;
  area.autocapitalize = "off";
  area.setAttribute("aria-label", "块公式 LaTeX");
  const kernel = new TextAreaEditorKernel(area);
  let saving = false;
  kernel.setText(body, eol);
  const opener = document.createElement("div");
  opener.textContent = "$$";
  const closer = document.createElement("div");
  closer.textContent = "$$";
  source.append(opener, area, closer);

  const done = document.createElement("button");
  done.type = "button";
  done.textContent = "完成";
  const output = document.createElement("div");
  output.className = "math-output";
  output.setAttribute("aria-label", "块公式预览");
  const status = document.createElement("p");
  status.className = "block-math-error";
  status.setAttribute("role", "status");
  element.append(source, output, status, done);
  const removeBlock = actions.remove;
  const remove = removeBlock && document.createElement("button");
  if (remove) {
    remove.type = "button";
    remove.textContent = "删除";
    element.append(remove);
    // WebKit can blur a textarea before delivering a button click without
    // focusing the button. Keep the draft open for the explicit deletion.
    remove.addEventListener("pointerdown", event => event.preventDefault());
    remove.addEventListener("click", () => {
      if (saving || compositionPending() || editingBlocked()) return;
      const result = removeBlock();
      if (result !== true) status.textContent = typeof result === "string"
        ? result : "无法确认可删除的块公式边界，草稿已保留。";
    });
  }

  const candidate = (value: string) => {
    const replacement = openingEnd && value === body ? original
      : opening + value + (closingEol ?? eol) + closing;
    return raw.slice(0, range.start) + (insertion?.prefix ?? "") + replacement +
      (insertion?.suffix ?? "") + raw.slice(range.end);
  };
  const containsFence = (value: string) => /^[ \t]*\$\$[ \t]*$/m.test(value.replace(/\r\n/g, "\n"));
  let compositionTimer: number | undefined;
  const compositionPending = () => kernel.composing || compositionTimer !== undefined;
  const editingBlocked = () => {
    if (actions.canEdit()) return false;
    status.textContent = "文档为只读，公式草稿已保留。";
    return true;
  };
  const refresh = () => {
    const value = kernel.getText();
    actions.draft(candidate(value));
    status.textContent = containsFence(value) ? "公式正文不能包含单独的 $$ 行"
      : renderBlockMathContents(output, value) ?? "";
    done.disabled = compositionPending() || containsFence(value);
    if (remove) remove.disabled = compositionPending();
  };
  const previewForSaveAs = (rewrites: readonly ManagedImageRewrite[]) => {
    if (compositionPending()) return;
    const value = kernel.getText();
    if (containsFence(value)) return;
    return actions.previewSaveAs(candidate(value), rewrites);
  };
  const apply = (focusEditor = true, saveAsRewrites?: readonly ManagedImageRewrite[]): boolean => {
    if (saving || compositionPending() || (!saveAsRewrites && editingBlocked())) return false;
    const value = kernel.getText();
    if (containsFence(value)) return false;
    if (actions.apply(candidate(value), focusEditor, saveAsRewrites ?? [])) return true;
    status.textContent = "无法确认块公式的原文边界，草稿已保留。";
    return false;
  };
  let finishAfterComposition = false;
  const settleComposition = () => {
    window.clearTimeout(compositionTimer);
    compositionTimer = window.setTimeout(() => {
      compositionTimer = undefined;
      actions.composition(false);
      refresh();
      if (finishAfterComposition) {
        finishAfterComposition = false;
        apply(false);
      }
    }, 50);
  };
  const stopChanges = kernel.onChange(() => {
    if (compositionTimer !== undefined) settleComposition();
    refresh();
  });
  const stopComposition = kernel.onCompositionChange(active => {
    if (active) {
      window.clearTimeout(compositionTimer);
      compositionTimer = undefined;
      actions.composition(true);
      done.disabled = true;
      if (remove) remove.disabled = true;
    } else {
      // WebKit can deliver the final input event after compositionend.
      settleComposition();
    }
  });
  element.addEventListener("focusout", event => {
    if (saving) return;
    if (event.relatedTarget && element.contains(event.relatedTarget as Node)) return;
    if (compositionPending()) finishAfterComposition = true;
    else apply(false);
  });
  element.addEventListener("focusin", () => { finishAfterComposition = false; });
  element.addEventListener("compositionstart", event => event.stopPropagation());
  element.addEventListener("compositionend", event => event.stopPropagation());
  element.addEventListener("keydown", event => {
    event.stopPropagation();
    if (saving) {
      event.preventDefault();
      return;
    }
    if (event.isComposing || event.keyCode === 229 || compositionPending()) return;
    if (event.key === "Escape") {
      event.preventDefault();
      actions.cancel();
    } else if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) {
      event.preventDefault();
      apply();
    }
  });
  done.addEventListener("click", () => apply());
  refresh();

  return {
    element,
    range,
    focus: () => area.focus(),
    prepareMenuCompositionCancellation: () => kernel.prepareMenuCompositionCancellation(),
    apply: () => apply(),
    previewForSaveAs,
    applyForSaveAs: (rewrites: readonly ManagedImageRewrite[]) => apply(false, rewrites),
    holdForSaveAs: () => {
      if (saving) return;
      saving = true;
      area.readOnly = true;
      return () => {
        saving = false;
        area.readOnly = false;
      };
    },
    destroy: () => {
      stopChanges();
      stopComposition();
      window.clearTimeout(compositionTimer);
      if (compositionPending()) actions.composition(false);
      element.remove();
    },
  };
}
