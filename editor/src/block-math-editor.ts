import { TextAreaEditorKernel } from "./editor-kernel";
import { eolForLine } from "./native-source-edit";
import { renderBlockMathContents } from "./technical-preview";

export interface BlockMathSource {
  readonly start: number;
  readonly end: number;
  readonly pos: number;
  readonly size: number;
}

export function mountBlockMathEditor(
  document: Document,
  raw: string,
  range: BlockMathSource,
  actions: {
    readonly draft: (candidate: string) => void;
    readonly apply: (candidate: string, focusEditor: boolean) => boolean;
    readonly cancel: () => void;
    readonly composition: (active: boolean) => void;
  },
) {
  const window = document.defaultView!;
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

  const candidate = (value: string) => {
    const replacement = openingEnd && value === body ? original
      : opening + value + (closingEol ?? eol) + closing;
    return raw.slice(0, range.start) + replacement + raw.slice(range.end);
  };
  const containsFence = (value: string) => /^(?:[ \t]*)\$\$$/m.test(value.replace(/\r\n/g, "\n"));
  let compositionTimer: number | undefined;
  const compositionPending = () => kernel.composing || compositionTimer !== undefined;
  const refresh = () => {
    const value = kernel.getText();
    actions.draft(candidate(value));
    status.textContent = containsFence(value) ? "公式正文不能包含单独的 $$ 行"
      : renderBlockMathContents(output, value) ?? "";
    done.disabled = compositionPending() || containsFence(value);
  };
  const apply = (focusEditor = true): boolean => {
    if (compositionPending()) return false;
    const value = kernel.getText();
    if (containsFence(value)) return false;
    if (actions.apply(candidate(value), focusEditor)) return true;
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
    } else {
      // WebKit can deliver the final input event after compositionend.
      settleComposition();
    }
  });
  element.addEventListener("focusout", event => {
    if (event.relatedTarget && element.contains(event.relatedTarget as Node)) return;
    if (compositionPending()) finishAfterComposition = true;
    else apply(false);
  });
  element.addEventListener("focusin", () => { finishAfterComposition = false; });
  element.addEventListener("compositionstart", event => event.stopPropagation());
  element.addEventListener("compositionend", event => event.stopPropagation());
  element.addEventListener("keydown", event => {
    event.stopPropagation();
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
    apply,
    destroy: () => {
      stopChanges();
      stopComposition();
      window.clearTimeout(compositionTimer);
      if (compositionPending()) actions.composition(false);
      element.remove();
    },
  };
}
