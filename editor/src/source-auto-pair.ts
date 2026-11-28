import { autoPairAction, eligiblePairKey } from "./auto-pair";
import type { TextAreaEditorKernel } from "./editor-kernel";
import { parse } from "./source-document";
import { buildSourceLedger } from "./source-ledger";
import { textareaOffsetToRawOffset } from "./source-navigation";

function intersectsCode(raw: string, from: number, to: number, leavingInlineCode: boolean): boolean {
  const parsed = parse(raw);
  if (parsed.ranges.some(range => range.kind === "code_block" && from <= range.end && to >= range.start)) return true;
  const result = buildSourceLedger(raw, parsed.doc, parsed.ranges, parsed.tokenEvidence);
  if (result.ok && leavingInlineCode && result.ledger.spans.some(span =>
    (span.syntax === "code-close" && span.sourceStart === from) ||
    (span.syntax === "code-open" && span.sourceEnd === from))) return false;
  return !result.ok || result.ledger.spans.some(span =>
    (span.role === "code-text" || span.syntax === "empty-code-block") &&
    from <= span.sourceEnd && to >= span.sourceStart);
}

export function installSourceAutoPair(area: HTMLTextAreaElement, kernel: TextAreaEditorKernel,
  syncSelection: () => void): void {
  area.addEventListener("keydown", event => {
    if (kernel.composingOrSettling || !eligiblePairKey(event)) return;
    const { selectionStart: from, selectionEnd: to, selectionDirection: direction, value } = area;
    const selected = value.slice(from, to);
    if (selected.includes("\n")) return;
    const before = value.slice(value.lastIndexOf("\n", from - 1) + 1, from);
    const lineEnd = value.indexOf("\n", to);
    const after = value.slice(to, lineEnd === -1 ? undefined : lineEnd);
    const key = event.shiftKey && event.key === "Tab" ? "Shift+Tab" : event.key;
    const action = autoPairAction(key, before, after, from !== to, true);
    if (!action) return;
    const raw = kernel.getText();
    const rawFrom = textareaOffsetToRawOffset(raw, from);
    const rawTo = textareaOffsetToRawOffset(raw, to);
    const leavingInlineCode = action.kind === "skip" &&
      (action.direction === 1 ? after.startsWith("`") : before.endsWith("`"));
    try {
      if (rawFrom === undefined || rawTo === undefined || intersectsCode(raw, rawFrom, rawTo, leavingInlineCode)) return;
    } catch { return; }
    if (action.kind === "skip") {
      area.setSelectionRange(to + action.direction, to + action.direction);
    } else {
      const doc = area.ownerDocument;
      if (typeof doc.execCommand !== "function") return;
      const deleting = action.kind === "delete";
      if (deleting) area.setSelectionRange(from - 1, to + 1);
      const handled = deleting ? doc.execCommand("delete")
        : doc.execCommand("insertText", false, action.open + selected + action.close);
      if (!handled) {
        area.setSelectionRange(from, to, direction);
        return;
      }
      const delta = deleting ? -1 : 1;
      area.setSelectionRange(from + delta, to + delta, direction);
    }
    syncSelection();
    event.preventDefault();
  });
}
