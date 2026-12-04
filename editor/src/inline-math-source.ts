import { Fragment, Slice } from "prosemirror-model";
import { parse } from "./source-document";
import { buildSourceLedger, sourceToVisual } from "./source-ledger";
import { isWellFormed } from "./source-replacement";
import type { DirectedSelection } from "./source-search";

export interface InlineMathTarget {
  readonly pos: number;
  readonly size: number;
  readonly start: number;
  readonly end: number;
  readonly initial?: string;
}

export function proveInlineMathReplacement(
  before: ReturnType<typeof parse>, after: ReturnType<typeof parse>, target: InlineMathTarget, source: string,
): boolean {
  const { start, end, pos, size } = target;
  const nextEnd = start + source.length;
  const delta = nextEnd - end;
  if (after.issues.length || !after.opaqueSpans.some(span =>
    span.kind === "inline_math" && span.sourceStart === start && span.sourceEnd === nextEnd)) return false;
  const formula = after.doc.nodeAt(pos);
  if (formula?.type.name !== "protected_inline" || formula.attrs.kind !== "inline_math" ||
      formula.attrs.raw !== source) return false;
  // Check the complete local semantic edit, including other paragraphs or cells
  // in a container whose top-level source range includes the selection.
  if (!before.doc.replace(pos, pos + size, new Slice(Fragment.from(formula), 0, 0)).eq(after.doc)) return false;
  const owner = before.ranges.findIndex(range => range.start <= start && end <= range.end);
  if (!before.ranges.length) {
    const range = after.ranges[0];
    return after.ranges.length === 1 && range.kind === "paragraph" && range.start <= start && nextEnd <= range.end;
  }
  if (owner < 0 || after.ranges.length !== before.ranges.length) return false;
  return before.ranges.every((range, index) => {
    const next = after.ranges[index];
    if (index === owner) {
      return next.kind === range.kind && next.start === range.start && next.end === range.end + delta;
    }
    const shift = index > owner ? delta : 0;
    return next.start === range.start + shift && next.end === range.end + shift;
  });
}

export function planDraftInlineMath(raw: string, selection: DirectedSelection) {
  if (!isWellFormed(raw) || /\r(?!\n)/.test(raw)) return;
  const from = Math.min(selection.anchor, selection.head);
  const to = Math.max(selection.anchor, selection.head);
  const collapsed = from === to;
  const text = raw.slice(from, to);
  if (!collapsed && (/[\r\n]|^\s|\s$/.test(text) || /(?:^|[^\\])(?:\\\\)*\$/.test(text))) return;
  try {
    const before = parse(raw);
    if (before.issues.length) return;
    const built = buildSourceLedger(raw, before.doc, before.ranges, before.tokenEvidence);
    if (!built.ok) return;
    const { ledger } = built;
    const touches = (start: number, end: number) => collapsed
      ? start < from && from < end : start < to && from < end;
    if (ledger.links.some(({ source }) => touches(source.from, source.to))) return;
    const allowed = collapsed
      ? ledger.spans.some(span => (span.role === "text" || span.role === "insertion-anchor") &&
          span.sourceStart <= from && to <= span.sourceEnd) &&
        !ledger.spans.some(span => span.role !== "text" && touches(span.sourceStart, span.sourceEnd))
      : !ledger.spans.some(span => span.role !== "text" && touches(span.sourceStart, span.sourceEnd));
    if (!allowed) return;
    const mapped = sourceToVisual(ledger, selection.anchor, selection.head, { collapsedAffinity: "right" });
    if (!mapped.ok) return;
    const anchor = before.doc.resolve(mapped.anchor);
    if (!anchor.sameParent(before.doc.resolve(mapped.head)) || !anchor.parent.isTextblock ||
        anchor.parent.type.spec.code) return;
    const formula = "$" + (collapsed ? "x" : text) + "$";
    const candidate = raw.slice(0, from) + formula + raw.slice(to);
    const target = {
      pos: Math.min(mapped.anchor, mapped.head), size: Math.abs(mapped.anchor - mapped.head),
      start: from, end: to, initial: formula,
    };
    if (!proveInlineMathReplacement(before, parse(candidate), target, formula)) return;
    const bodyStart = from + 1, bodyEnd = from + formula.length - 1;
    const backward = selection.anchor > selection.head;
    return {
      raw: candidate,
      selection: { anchor: backward ? bodyEnd : bodyStart, head: backward ? bodyStart : bodyEnd },
      target,
    };
  } catch {
    // A formula can only be inserted at an attributed source range.
  }
}
