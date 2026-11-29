import katex from "katex";
import MarkdownIt from "markdown-it";

const footnoteMarkdown = new MarkdownIt("commonmark", { html: false }).disable("image");

export interface TechnicalPreviewActions {
  edit?: () => void;
  editMath?: () => void;
  navigate?: (element: HTMLElement, toDefinition: boolean) => void;
}

export function renderInlineMath(element: HTMLElement, raw: string): void {
  element.classList.add("inline-math");
  try {
    const expression = raw.slice(1, -1);
    if (expression.length > 16000) throw Error("公式超过预览长度限制");
    element.innerHTML = katex.renderToString(expression, {
      displayMode: false, output: "mathml", trust: false, strict: "error",
      throwOnError: true, maxExpand: 1000, maxSize: 20, macros: {},
    });
  } catch {
    element.textContent = raw;
    element.classList.add("technical-preview-error");
  }
}

export function footnoteReference(raw: string, actions: TechnicalPreviewActions = {}): HTMLElement | undefined {
  const match = /^\[\^([A-Za-z0-9_-]+)\]$/.exec(raw);
  if (!match) return undefined;
  const sup = document.createElement("sup");
  sup.className = "footnote-reference";
  sup.dataset.footnoteLabel = match[1];
  const button = document.createElement("button");
  button.type = "button";
  button.textContent = match[1];
  button.setAttribute("aria-label", `查看脚注 ${match[1]}`);
  button.addEventListener("keydown", event => event.stopPropagation());
  button.addEventListener("pointerdown", event => event.preventDefault());
  button.addEventListener("click", event => {
    event.stopPropagation();
    actions.navigate?.(sup, true);
  });
  sup.append(button);
  return sup;
}

/** Keep the last rendered result while reporting an incomplete LaTeX expression. */
export function renderBlockMathContents(output: HTMLElement, expression: string): string | undefined {
  if (!expression.trim()) {
    const placeholder = output.ownerDocument.createElement("span");
    placeholder.className = "empty-math-block";
    placeholder.textContent = "空公式";
    output.replaceChildren(placeholder);
    return;
  }
  try {
    if (expression.length > 16000) return "公式超过预览长度限制";
    output.innerHTML = katex.renderToString(expression, {
      displayMode: true, output: "mathml", trust: false, strict: "error",
      throwOnError: true, maxExpand: 1000, maxSize: 20, macros: {},
    });
    return;
  } catch (failure) {
    const message = failure instanceof Error ? failure.message : "无法预览公式";
    return /Expected group after ['"]?[\^_]/.test(message)
      ? "缺少上标或下标内容"
      : message;
  }
}

/** Only called for canonical accepted opaque kinds; never classifies source. */
export function renderTechnicalPreview(
  element: HTMLElement, raw: string, kind: string, mathContent?: string,
  actions: TechnicalPreviewActions = {},
): boolean {
  if (actions.edit) {
    const edit = document.createElement("button");
    edit.type = "button";
    edit.className = "technical-edit";
    edit.textContent = "在源码中修改";
    edit.addEventListener("pointerdown", event => event.preventDefault());
    edit.addEventListener("keydown", event => event.stopPropagation());
    edit.addEventListener("click", event => { event.stopPropagation(); actions.edit?.(); });
    element.append(edit);
  }
  const normalized = raw.replace(/\r\n?/g, "\n");
  if (kind === "math") {
    const lines = normalized.split("\n");
    if (mathContent === undefined &&
        (lines[0]?.trim() !== "$$" || lines.at(-1)?.trim() !== "$$" || lines.length < 3)) return false;
    element.classList.add("math-preview");
    element.setAttribute("aria-label", "公式；可在源码中修改");
    const output = document.createElement("div");
    output.className = "math-output";
    const message = renderBlockMathContents(output, mathContent ?? lines.slice(1, -1).join("\n"));
    if (message) {
      const error = document.createElement("p");
      error.className = "technical-preview-error block-math-error";
      error.textContent = message + "。原文已保留。";
      const source = document.createElement("pre");
      source.textContent = raw;
      element.append(error, source);
    } else {
      element.append(output);
    }
    if (actions.editMath) {
      element.classList.add("math-preview--interactive");
      const edit = document.createElement("button");
      edit.type = "button";
      edit.className = "math-block-edit";
      edit.setAttribute("aria-label", "编辑块公式");
      edit.addEventListener("click", event => { event.stopPropagation(); actions.editMath?.(); });
      element.append(edit);
    }
    return true;
  }
  if (kind !== "footnote") return false;
  const match = /^\[\^([A-Za-z0-9_-]+)\]:[\t ]*([\s\S]*)$/.exec(normalized);
  if (!match) return false;
  element.classList.add("footnote-definition");
  element.dataset.footnoteLabel = match[1];
  element.setAttribute("aria-label", `脚注 ${match[1]}；可在源码中修改`);
  const label = document.createElement("span");
  label.className = "footnote-label";
  label.textContent = `${match[1]}.`;
  const body = document.createElement("div");
  body.className = "footnote-body";
  // This is presentation of already-owned raw, never the save source or a
  // second boundary parser. HTML and images are disabled in this preview.
  body.innerHTML = footnoteMarkdown.render(match[2].replace(/^(?: {4}|\t)/gm, ""));
  const back = document.createElement("button");
  back.type = "button";
  back.className = "footnote-back";
  back.textContent = "↩";
  back.setAttribute("aria-label", `返回脚注 ${match[1]} 的引用`);
  back.addEventListener("keydown", event => event.stopPropagation());
  back.addEventListener("pointerdown", event => event.preventDefault());
  back.addEventListener("click", event => {
    event.stopPropagation();
    actions.navigate?.(element, false);
  });
  element.append(label, body, back);
  const edit = element.querySelector(".technical-edit");
  if (edit) element.append(edit);
  return true;
}
